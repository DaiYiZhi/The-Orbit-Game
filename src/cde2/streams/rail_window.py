"""Fixed ephemeris grid for negotiated Rail display streams.

The producer tracks the last *published* range, never a speculative job.
Only the receiver needs to retain positions. A moving craft gets a fresh
prediction on every update, even when the ephemeris tail is empty.
"""
from __future__ import annotations

from dataclasses import dataclass
import math
from uuid import uuid4

import numpy as np

from cde2.runtime.future_wire import encode_future_trails_hermite_arrays

# A forecast can arrive a wall second late even while live states keep arriving.
# This is paid on the first snapshot, not again on every tail.
DELIVERY_RESERVE_SECONDS = 2.


@dataclass(frozen=True)
class RailWindow:
    key: tuple
    generation: str
    first: int
    stop: int
    append: int
    capacity: int
    step: float
    limit: float
    start: float
    horizon: float

    @property
    def end(self):
        return min(self.limit, (self.stop - 1) * self.step)

    @property
    def count(self):
        return self.stop - self.first

    @classmethod
    def plan(cls, previous, *, start, limit, horizon, samples, budget, indices,
             cadence, time_scale, output_dt, descriptor, scale, context):
        # Charge the whole resident window, including space for a partial
        # interval at either end. Never evict a required object for headroom.
        capacity = min(8192, budget // max(1, len(indices)))
        if capacity < samples + 2 or horizon <= 0 or limit <= start:
            return None
        step = horizon / (samples - 1)
        native = descriptor["sample_dt_s"]
        if 0 < native <= step and native * samples >= horizon:
            step = native  # e.g. 720 intervals in a 24 h, 120 s Rail.
        if not math.isfinite(step) or step <= 0 or limit / step >= 2**52:
            return None
        first = math.floor(start / step)
        if first * step > start:
            first -= 1
        guard = max(2 * output_dt, DELIVERY_RESERVE_SECONDS * time_scale)
        goal = min(limit, start + horizon + cadence + guard)
        stop = min(first + capacity, math.ceil(goal / step) + 1)
        if stop - first < 2 or min(limit, (stop-1)*step) < min(limit, start+horizon):
            return None
        key = (descriptor["sha256"], tuple(indices.items()), scale, context, step, limit, capacity)
        if (previous is not None and previous.key == key and start > previous.start
                and previous.first <= first < previous.stop <= stop):
            generation, append = previous.generation, previous.stop
        else:
            generation, append = uuid4().hex, first
        return cls(key, generation, first, stop, append, capacity, step, limit,
                   start, min(horizon, limit-start))

    def encode(self, table, indices, scale, *, dynamic=None, factor=1.):
        """Sample each new epoch once for all immutable bodies in the prediction process."""
        fixed = [(bid, idx) for bid, idx in indices.items() if idx < table.body_count]
        columns = [index for _, index in fixed]
        times = np.minimum(self.limit, np.arange(self.append, self.stop, dtype=np.float64) * self.step)
        tail = np.empty((len(fixed), len(times), 7), dtype="<f8")
        tail[:, :, 0] = times
        for i, at in enumerate(times):
            rows = table.sample_selected(at, columns)
            np.multiply(rows, scale, out=tail[:, i, 1:])
        window = {"generation": self.generation, "first": self.first, "stop": self.stop,
                  "append": self.append, "capacity": self.capacity, "limit": self.limit}
        meta = {"sampling_kind": "rail-hermite-v2", "rail_window": window}
        if dynamic is not None:
            if dynamic["trajectory_events"]:
                raise ValueError("An eventful trajectory requires a full prediction")
            meta.update({k: dynamic[k] for k in ("trajectory_id", "sampling_kind", "sample_kinds")})

        def arrays():
            for (bid, idx), values in zip(fixed, tail):
                yield {"id": bid, "idx": idx, "kind": "rail", "values": values}
            if dynamic is not None:
                ids, _, states = dynamic["_trajectory"]
                for j, bid in enumerate(ids):
                    if indices[bid] < table.body_count:
                        continue
                    values = np.empty((len(states), 7), dtype="<f8")
                    values[:, 0] = dynamic["times_s"]
                    np.multiply(states[:, j], factor, out=values[:, 1:])
                    yield {"id": bid, "idx": indices[bid], "kind": "native", "values": values}

        return encode_future_trails_hermite_arrays(schema="rebound.jolt.kinematic.v1", source="rail",
            time_value=self.start, t0=self.start, horizon=self.horizon, dt=self.step,
            trail_arrays=arrays(), metadata=meta)
