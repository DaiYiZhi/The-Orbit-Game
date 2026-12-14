"""Point budgets and runtime controls for REBOUND and Rail predictions."""
from __future__ import annotations

import argparse
import math
import sys
from typing import Any

from the_orbit_game.maneuvers.future import refresh_future_worker
from the_orbit_game.streams.options import command_number


MIN_FUTURE_EVERY = 60.0


def capped_future_samples(requested: int, body_count: int, max_points: int) -> int:
    samples = max(2, int(requested or 2))
    if max_points > 0 and body_count > 0:
        samples = min(samples, max(2, max_points // body_count))
    return samples


def priority_indices(value: Any) -> set[int]:
    if value is None:
        return set()
    if isinstance(value, str):
        items = [item.strip() for item in value.split(",")]
    elif isinstance(value, (list, tuple, set)):
        items = list(value)
    else:
        items = [value]
    out: set[int] = set()
    for item in items:
        if item in (None, ""):
            continue
        try:
            out.add(int(float(item)))
        except (TypeError, ValueError, OverflowError):
            continue
    return out


def prioritized_future_sample_counts(requested: int, total_count: int, priority_count: int, max_points: int) -> tuple[int, int]:
    requested_samples = max(2, int(requested or 2))
    priority_count = max(0, min(total_count, priority_count))
    if max_points <= 0 or priority_count <= 0:
        samples = capped_future_samples(requested_samples, total_count, max_points)
        return samples, samples
    priority_samples = min(requested_samples, max(2, max_points // priority_count))
    background_count = max(0, total_count - priority_count)
    remaining = max_points - priority_samples * priority_count
    if background_count <= 0 or remaining < background_count * 2:
        background_samples = 0
    else:
        background_samples = min(requested_samples, max(2, remaining // background_count))
    return background_samples, priority_samples


def default_future_every(args: argparse.Namespace) -> float:
    horizon = max(0.0, float(getattr(args, "future_horizon", 0.0) or 0.0))
    if horizon > 0.0:
        return max(MIN_FUTURE_EVERY, min(horizon / 24.0, 3600.0))
    return MIN_FUTURE_EVERY


def apply_future_settings(args: argparse.Namespace, command: dict[str, Any]) -> bool:
    if command.get("type") != "command" or command.get("command") != "future_settings":
        return False
    before = (args.future_horizon, args.future_samples, args.future_every, args.future_max_points,
              priority_indices(getattr(args, "future_priority_indices", None)))
    if "future_horizon" in command:
        args.future_horizon = max(0.0, command_number(command, "future_horizon", args.future_horizon))
    if "future_samples" in command:
        args.future_samples = max(2, min(8192, int(command_number(command, "future_samples", args.future_samples))))
    if "future_every" in command:
        requested = command_number(command, "future_every", args.future_every)
        args.future_every = default_future_every(args) if requested <= 0 else max(MIN_FUTURE_EVERY, requested)
    if "future_max_points" in command:
        args.future_max_points = max(0, min(500000, int(command_number(command, "future_max_points", args.future_max_points))))
    if "future_priority_indices" in command:
        args.future_priority_indices = sorted(priority_indices(command["future_priority_indices"]))

    after = (args.future_horizon, args.future_samples, args.future_every, args.future_max_points,
             priority_indices(getattr(args, "future_priority_indices", None)))
    if before == after:
        return False
    print(f"[stream] future settings: horizon={args.future_horizon:g}, samples={args.future_samples}, "
          f"every={args.future_every:g}, max_points={args.future_max_points}", file=sys.stderr)
    return True


def effective_future_every(args: argparse.Namespace, dt_out: float) -> float:
    requested = float(args.future_every or 0.0)
    cadence = default_future_every(args) if requested <= 0.0 else requested
    return max(MIN_FUTURE_EVERY, cadence, float(dt_out or 0.0))


class FutureSchedule:
    """Coalesce prediction resets and retire workers at accepted boundaries."""

    def __init__(self, args, sink, factory, request):
        self.args = args
        self.sink = sink
        self.factory = factory
        self.request = request
        self.worker = None
        self.next_time = math.inf

    @property
    def cadence(self) -> float:
        return effective_future_every(self.args, self.args.dt_out)

    def retime(self, now: float) -> None:
        self.next_time = min(self.next_time, now + self.cadence)

    def reset(self, now: float) -> None:
        self.worker = refresh_future_worker(self.worker, self.args.future_horizon, self.factory)
        self.next_time = now
        self._request_if_due(now)

    def _request_if_due(self, now: float) -> None:
        if self.worker and now + 1.0e-9 >= self.next_time and self.request(self.worker, now):
            self.next_time = now + self.cadence

    def publish(self, now: float | None = None, *, wait: bool = False) -> None:
        if self.worker is None:
            return
        packet = self.worker.pop_ready(wait=wait)
        if packet is not None:
            self.sink.write_future(packet, self.args)
        if now is not None:
            self._request_if_due(now)

    def close(self) -> None:
        if self.worker is not None:
            self.worker.close(wait=True)
            self.worker = None
