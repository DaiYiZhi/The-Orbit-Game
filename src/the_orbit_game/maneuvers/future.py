"""Maneuver-aware predictions in the existing streamed future-trail format."""

from __future__ import annotations

import sys
import time
from typing import Any

from the_orbit_game.runtime.future_wire import should_write_binary_future
from .dynamics import PAIR_DELTA
from .preview import PredictionJob, PredictionWorker


def prediction_revisions(snapshot: dict) -> dict:
    """Use the producing snapshot's frame even if the live session has moved."""
    keys = ("origin_revision", "context_revision", "motion_revision")
    revisions = {key: snapshot[key] for key in keys if key in snapshot}
    origin = (snapshot.get("rail") or {}).get("inertial_origin")
    if isinstance(origin, dict) and "revision" in origin:
        revisions.setdefault("origin_revision", origin["revision"])
    return revisions


def prediction_pair(snapshot: dict) -> dict | None:
    if pair := snapshot.get("relative_pair"):
        return {"ids": list(pair), "column": PAIR_DELTA}
    if pair := snapshot.get("rigid_pair"):
        # Docked members share a non-rotating centre-of-mass particle.
        a, b = (snapshot["rigid_offsets_m"][key] for key in pair)
        return {"ids": list(pair), "state": [*(x-y for x, y in zip(a, b, strict=True)), 0., 0., 0.]}
    return None


class ManeuverFuture:
    def __init__(self) -> None:
        self.job: PredictionJob | None = None
        self.worker: PredictionWorker | None = None
        self.service: Any = None
        self.context = -1
        self.indices: dict[str, int] = {}
        self.factor = 1.0
        self.window = self.pending_window = None

    def request(self, service: Any, args: Any) -> bool:
        if self.job is not None:
            return False
        snapshot = service.snapshot()
        self.service = service
        self.context = service.context_revision
        indices = snapshot.get("render_indices", snapshot["body_indices"])
        self.factor = float(args.position_scale)/snapshot["units"].meters_per_unit
        requested = max(2, min(8192, int(args.future_samples)))
        configured = int(getattr(args, "future_max_points", 24000))
        budget = min(262144, configured) if configured > 0 else 262144
        if budget < 2 or not indices:
            return False
        # Keep the requested grid for each admitted entity. Restrict only the
        # rendered set; all gravitational bodies remain in the simulation.
        configured_priority = getattr(args, "future_priority_indices", "")
        if isinstance(configured_priority, str):
            configured_priority = [int(value) for value in configured_priority.split(",") if value.strip()]
        priority_indices = set(configured_priority or ())
        crafts = snapshot.get("crafts", {})
        selected = getattr(args, "future_body_ids", None)
        if selected is None and snapshot.get("fleet"):
            selected = ()
        limited = selected is not None
        if limited:
            # Keep all physical particles and schedules in the snapshot. Only
            # the display table is narrowed to the selection and Rail bodies.
            if isinstance(selected, str):
                selected = [key.strip() for key in selected.split(",") if key.strip()]
            required = list(selected)
            if any(not isinstance(key, str) or key not in indices for key in required):
                return False
            required.extend(key for key in indices if key not in crafts)
        else:
            required = list(crafts)
        binary = getattr(args, "mode", "stdout") == "tcp" and should_write_binary_future(
            "tcp", getattr(args, "future_wire_format", "auto"))
        pair = prediction_pair(snapshot) if binary else None
        if pair:
            required.extend(pair["ids"])
        frames = snapshot.get("rail_future_frames", {}) if binary else {}
        # In a translated world an omitted primary must not be reconstructed
        # from raw SSB samples. Send its rebased knots with its ships.
        local = (snapshot.get("rail") or {}).get("inertial_origin") is not None
        if local:
            required.extend(frames.values())
        plans = [(execution.start_time_s, execution.plan) for execution in snapshot.get("executions", {}).values()
                 if execution.status in {"scheduled", "running"}]
        plans.extend(snapshot.get("replacements", {}).values())
        start = snapshot["time_s"]
        end = min(service.end_time, start+float(args.future_horizon))
        event_times = set()
        for epoch, plan in plans:
            if not limited:
                required.extend(segment.direction.reference_body_id for segment in plan.segments
                                if segment.direction.reference_body_id)
            for segment in plan.segments:
                offsets = (segment.start_s, segment.end_s,
                           *(segment.start_s+t for t, _ in segment.thrust_curve),
                           *(segment.start_s+t for t, _ in segment.direction.keys))
                event_times.update(epoch+t for t in offsets if start <= epoch+t <= end)
            if start <= epoch <= end:
                event_times.add(epoch)
        required.extend(body for body, index in indices.items() if index in priority_indices)
        required = list(dict.fromkeys(required))
        cost_per_body = requested+2*len(event_times)
        slots = budget//cost_per_body - int(bool(pair))
        if any(body not in indices for body in required) or max(1, len(required)) > slots:
            print("[prediction] required future entities exceed point budget", file=sys.stderr)
            return False
        ordered = required if limited else list(dict.fromkeys(
            [*required, *(ref for ref in frames.values() if ref in indices), *indices]))
        self.indices = {body: indices[body] for body in ordered[:slots]}
        snapshot["render_indices"] = self.indices
        if limited:
            snapshot["rail_future_frames"] = {key: ref for key, ref in frames.items() if key in self.indices}
        samples = requested
        self.pending_window = None
        cadence = getattr(args, "_rail_window_cadence", 0.)
        if binary and cadence and snapshot.get("rail") and not plans and not local and not pair:
            from the_orbit_game.streams.rail_window import RailWindow
            descriptor = snapshot["rail"]["descriptor"]
            if any(i < descriptor["body_count"] for i in self.indices.values()):
                self.pending_window = RailWindow.plan(self.window, start=start, limit=service.end_time,
                    horizon=float(args.future_horizon), samples=samples, budget=budget, indices=self.indices,
                    cadence=cadence, time_scale=args.time_scale, output_dt=args.dt_out,
                    descriptor=descriptor, scale=args.position_scale, context=self.context)
        if self.worker is None or self.worker.closed:
            self.worker = PredictionWorker(name="the-orbit-game-future", activity=getattr(service, "activity", None))
        packet = {"indices": self.indices, "factor": self.factor, "binary": binary}
        revisions = prediction_revisions(snapshot)
        if revisions:
            packet["revisions"] = revisions
        if pair:
            # Include the raw relative column in the sealed prediction and its
            # point budget. It has no public body index or renderable trail.
            if "column" in pair:
                required.append(PAIR_DELTA)
            else:
                # Reserve room for the constant column during adaptive sampling.
                budget = budget//(len(self.indices)+1)*len(self.indices)
            packet["pair_delta"] = pair
        self.job = self.worker.submit(snapshot, {"horizon_s": float(args.future_horizon), "samples": samples,
            "required_body_ids": required,
            "_max_points": budget,
            "_rail_window": self.pending_window,
            "_rail_scale": args.position_scale,
            "end_time_s": service.end_time,
            "_future_packet": packet})
        return True

    def pop_ready(self, wait: bool = False) -> dict | bytes | None:
        if self.job is None:
            return None
        completed = self.job.poll()
        if completed is not None and completed.get("progress"):
            completed = None
        while wait and completed is None:
            time.sleep(.01)
            completed = self.job.poll()
            if completed is not None and completed.get("progress"):
                completed = None
        if completed is None:
            return None
        self.job = None
        if self.context != self.service.context_revision:
            return None
        if not completed["ok"]:
            print(f"[prediction] {completed.get('code')}: {completed.get('error')}", file=sys.stderr)
            return None
        self.window = self.pending_window
        return completed["future"]

    def invalidate(self) -> None:
        self.window = self.pending_window = None
        if self.job is not None:
            self.job.close()
            self.job = None

    def close(self) -> None:
        self.invalidate()
        if self.worker is not None:
            self.worker.close(wait=True)
            self.worker = None


def refresh_future_worker(worker, horizon, factory, *args):
    if horizon <= 0:
        if worker is not None:
            worker.close()
        return None
    if worker is None:
        return factory(*args)
    worker.invalidate()
    return worker
