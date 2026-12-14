"""H1 dependency nodes: immutable physical windows, caller-owned sampled views.

Only exact physical identities are reusable. These objects contain no writable
integrator and confer no execution authority; the service still issues tokens.
"""
from __future__ import annotations

import hashlib
import json
import pickle
import sys
import time
from bisect import bisect_left, bisect_right
from dataclasses import dataclass

from .delivery import MAX_BYTES, MAX_POINTS
from .model import ManeuverError

SCHEMA = "the_orbit_game.prediction-dependencies.v1"
METADATA = ("time_s", "purpose", "coverage_start_s", "coverage_end_s", "requested_end_s", "complete",
            "snapshot_id", "sampling_kind", "trajectory_id", "authoritative_time_s", "trajectory_events",
            "nodes", "final_states", "crafts")


def physical_key(snapshot_id, request, plan, policy, start, local_start, end, *, backend="native", samples=None):
    """Bounded request metadata only; the caller already sealed the large snapshot.

    Purpose fixes the physical window policy. Required bodies fix node/event
    metadata. Revision/replacement and selected boundary remain dependencies.
    Camera, edit/request id and ordinary display density have no physical edge.
    """
    return hashlib.sha256(json.dumps((SCHEMA, snapshot_id, policy, backend, plan, start, local_start, end, samples,
        request.get("purpose", "confirm"), bool(request.get("replace_active")),
        request.get("required_body_ids", []), request.get("review_ids")),
        sort_keys=True, separators=(",", ":")).encode()).hexdigest()


@dataclass(frozen=True)
class Branch:
    metadata: bytes
    ids: tuple
    required: tuple
    first: bytes
    begin: float
    end: float
    windows: tuple
    ends: tuple
    nbytes: int

    def close(self):
        for window in self.windows:
            window.close()

    def replay(self, request, *, array_output, incremental, began, timings, prefix_hit, cache_bytes):
        import numpy as np
        from .preview import trajectory_lists
        result = pickle.loads(self.metadata)
        interactive = result["purpose"] == "interactive"
        samples = max(2, min(64 if interactive else 8192, int(request.get("samples", 256))))
        times = [self.begin+(self.end-self.begin)*i/(samples-1) for i in range(samples)]
        if interactive:
            times = list(dict.fromkeys(times))
        events = result["trajectory_events"]
        event_points = sum(2*len(event["left"]) for event in events)
        event_bytes = sum(len(pickle.dumps(event, protocol=5)) for event in events)
        if samples*max(1, len(self.ids))+event_points > min(MAX_POINTS, int(request.get("_max_points", MAX_POINTS))) or (
                event_bytes+(samples+2)*len(self.ids)*48+len(times)*8 > MAX_BYTES):
            raise ManeuverError("preview_too_large", "Required event states exceed prediction budget")
        rows = np.empty((len(times), len(self.ids), 6), dtype=np.float64)
        kinds = np.zeros(len(times), dtype=np.uint8)
        first = np.frombuffer(self.first, dtype=np.float64).reshape(len(self.ids), 6)
        sampling = time.perf_counter()
        # The generated display grid is ordered. Walk sealed windows once,
        # using contiguous slices rather than a Python lookup/list per point.
        first_stop = bisect_right(times, self.begin)
        rows[:first_stop] = first
        cursor, calls = first_stop, 0
        for window in self.windows:
            stop = bisect_right(times, window.end, lo=cursor)
            if stop > cursor:
                _, kinds[cursor:stop] = window.sample(times[cursor:stop], workspace=rows[cursor:stop])
                cursor = stop
                calls += 1
            if cursor == len(times):
                break
        if cursor != len(times):
            raise RuntimeError("Incomplete sealed trajectory coverage")
        for event in events:
            left = bisect_left(times, event["time_s"])
            right = bisect_right(times, event["time_s"], lo=left)
            kinds[left:right] = 2
        timings["sampling"] = (time.perf_counter()-sampling)*1000
        if array_output:
            rows = np.frombuffer(rows.tobytes(), dtype=np.float64).reshape(rows.shape)
        result.update(times_s=times, sample_kinds=kinds.tolist(), _trajectory=(self.ids, self.required, rows),
                      prefix_cache_hit=prefix_hit, trajectory_cache_hit=True,
                      timings_ms={**timings, "total": (time.perf_counter()-began)*1000})
        if incremental:
            result["start_index"] = 0
        if not array_output:
            result = trajectory_lists(result)
        if request.get("_diagnostics"):
            from .native import METRIC_NAMES
            metrics = dict.fromkeys(METRIC_NAMES, 0)
            metrics.update(samples=calls, sampled_rows=(len(times)-first_stop)*len(self.ids))
            result["diagnostics"] = {"schema": "the_orbit_game.prediction-diagnostics.v1",
                "restores": 0, "refinement_rounds": 0, "session_calls": 0, "metadata_bytes": len(self.metadata),
                "native": metrics, "output_points": len(times)*len(self.ids),
                "accepted_intervals": [], "sampling_kind": result["sampling_kind"], "trajectory": None,
                "integration_timing_includes_batch_sampling": False,
                "reuse": {"windows": len(self.windows), "cache_bytes": cache_bytes, "recomputed_intervals": [],
                          "counters": "read-only replay; no integration or checkpoint calls"}}
        result["timings_ms"]["total"] = (time.perf_counter()-began)*1000
        return result


class BranchBuilder:
    """A failed, cancelled, partial or oversized computation publishes nothing."""
    def __init__(self, budget):
        self.budget = budget
        self.windows = []
        self.nbytes = 0
        self.enabled = True

    def close(self):
        for window in self.windows:
            window.close()
        self.windows.clear()
        self.enabled = False

    def append(self, sampler):
        if not self.enabled:
            return
        from .native import SealedTrajectory
        window = SealedTrajectory(sampler)
        self.nbytes += window.nbytes+256  # Python owner and index overhead.
        if self.nbytes > self.budget:
            window.close()
            self.close()
        else:
            self.windows.append(window)

    def finish(self, result, ids, required, first, begin, end):
        if not self.enabled:
            return None
        metadata = pickle.dumps({key: result[key] for key in METADATA}, protocol=5)
        first = first.tobytes()
        # Account for retained Python identities and the native selector array,
        # even when names are unusually long or the output contains many bodies.
        identities = sum(sys.getsizeof(body) for body in (*ids, *required))
        size = self.nbytes+len(metadata)+len(first)+identities+20*len(ids)+8*len(required)+1024
        if size > self.budget:
            self.close()
            return None
        windows = tuple(self.windows)
        self.windows.clear()  # Transfer ownership atomically to the completed node.
        return Branch(metadata, tuple(ids), tuple(required), first, begin, end, windows,
                      tuple(window.end for window in windows), size)


class Refinement:
    """Request-local sealed prefix. One full restart point bounds overflow replay."""

    def __init__(self, budget):
        self.budget = budget
        self.windows = []
        self.size = 0
        self.restart = None
        self.full = False

    def close(self):
        for window in self.windows:
            window.close()
        self.windows.clear()
        self.restart = None

    def append(self, sampler, window_end):
        if self.full:
            return
        from .native import SealedTrajectory
        window = SealedTrajectory(sampler)
        cost = window.nbytes+256
        if self.size+cost > self.budget:
            window.close()
            self.full = True
            return
        self.windows.append(window)
        self.size += cost
        # Do not checkpoint each accepted window. Keep a recent exact restart
        # only when the retained working set approaches its limit.
        if self.size > self.budget*.6 and self.restart is None:
            data = pickle.dumps(sampler.flight.snapshot(), protocol=5)
            if self.size+len(data)+256 <= self.budget:
                self.restart = (data, window_end)
                self.size += len(data)+256

    def refine(self, value, grid, initial, cache, check_active):
        import numpy as np
        from .preview import restore
        from .native import NativeSampler
        began = time.perf_counter()
        ids, required, old = value["_trajectory"]
        times = value["times_s"]
        events = value["trajectory_events"]
        if (len(grid)*len(ids)+sum(2*len(e["left"]) for e in events) > MAX_POINTS or
                (len(grid)+2)*len(ids)*48+8*len(grid)+len(pickle.dumps(events, protocol=5)) > MAX_BYTES):
            raise ManeuverError("preview_too_large", "Refined trajectory exceeds prediction budget")
        occupied = np.searchsorted(grid, times)
        fresh = np.ones(len(grid), dtype=bool)
        fresh[occupied] = False
        indices = np.flatnonzero(fresh)
        query = np.asarray(grid)[indices]
        rows = np.empty((len(grid), len(ids), 6))
        kinds = np.empty(len(grid), dtype=np.uint8)
        rows[occupied], kinds[occupied] = old, value["sample_kinds"]
        cursor = 0
        diagnostic = value.get("diagnostics")
        for window in self.windows:
            stop = bisect_right(query, window.end, lo=cursor)
            if stop > cursor:
                check_active()
                slots = indices[cursor:stop]
                rows[slots], kinds[slots] = window.sample(query[cursor:stop])
                cursor = stop
            if cursor == len(query):
                break
        if cursor < len(query):
            # No integrator state is inferred from display points. Reproduce
            # the original 300 s window boundaries, including resource stops.
            end = value["requested_end_s"]
            snapshot = initial
            limit = min(end, initial["time_s"]+300.)
            if self.restart:
                data, limit = self.restart
                snapshot = {**initial, **pickle.loads(data)}
            flight, _ = restore(snapshot, cache)
            sampler = NativeSampler(flight, ids)
            if diagnostic:
                diagnostic["restores"] += 1
                flight.native.diagnostics()
            while cursor < len(query):
                check_active()
                before = float(flight.sim.t)
                if before >= limit:
                    limit = min(end, limit+300.)
                flight.advance_to_boundary(limit, event_body_ids=())
                reached = float(flight.sim.t)
                if reached <= before:
                    raise RuntimeError("No accepted trajectory progress")
                if diagnostic:
                    diagnostic["reuse"]["recomputed_intervals"].append([before, reached])
                stop = bisect_right(query, reached, lo=cursor)
                if stop > cursor:
                    slots = indices[cursor:stop]
                    rows[slots], kinds[slots] = sampler.sample_trajectory(query[cursor:stop], with_kinds=True)
                    cursor = stop
            if diagnostic:
                diagnostic["session_calls"] += flight.native.session_calls
                for name, count in flight.native.metrics().items():
                    diagnostic["native"][name] += count
        for event in events:
            t = event["time_s"]
            i = bisect_left(grid, t)
            if i < len(grid) and grid[i] == t:
                kinds[i] = 2
        rows = np.frombuffer(rows.tobytes(), dtype=np.float64).reshape(rows.shape)
        value.update(times_s=grid, sample_kinds=kinds.tolist(), _trajectory=(ids, required, rows))
        elapsed = (time.perf_counter()-began)*1000
        timings = value["timings_ms"]
        timings["refinement"] = timings.get("refinement", 0.)+elapsed
        timings["total"] += elapsed
        if diagnostic:
            diagnostic["output_points"] = len(grid)*len(ids)
            diagnostic["reuse"].update(windows=len(self.windows), cache_bytes=self.size,
                                       new_samples=diagnostic["reuse"].get("new_samples", 0)+len(query))
