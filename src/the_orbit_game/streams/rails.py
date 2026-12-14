#!/usr/bin/env python3
"""Stream an ephemeris rail cache and dynamic spacecraft as kinematic frames."""

from __future__ import annotations

import argparse
import os
import sys
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from typing import Any, Sequence

from the_orbit_game.maneuvers.future import ManeuverFuture
from the_orbit_game.maneuvers.service import ManeuverService
from the_orbit_game.runtime.future_wire import encode_future_trails_hermite_arrays, should_write_binary_future
from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.runtime.time_basis import time_basis_from_metadata
from the_orbit_game.runtime.timing import RuntimeSeek
from the_orbit_game.runtime.trajectory import TrajectorySchedule, endpoint_thrust, publish_trajectory, sample_header
from the_orbit_game.streams.control import StreamControl
from the_orbit_game.streams.identity import BodyCatalog, normalize_id
from the_orbit_game.streams.native_maneuvers import rail_snapshot
from the_orbit_game.streams.options import add_output_options, add_telemetry_options
from the_orbit_game.streams.output import SCHEMA, Sink, make_sink
from the_orbit_game.streams.prediction import FutureSchedule, prioritized_future_sample_counts, priority_indices
from the_orbit_game.streams.rail_contacts import RailFlightContacts
from the_orbit_game.streams.rail_dynamics import RailDrivenReboundRuntime, dynamic_state_at
from the_orbit_game.streams.rail_future_sampling import forecast_rows, reference_indices, refine_columns
from the_orbit_game.streams.rail_gravity import dynamic_acceleration, gravity_sources, source_gravity_constant
from the_orbit_game.streams.rail_table import RailTable
from the_orbit_game.streams.rail_window import RailWindow
from the_orbit_game.streams.visual import normalize_visual, stream_visual, visual_result


PATHS = runtime_paths()
DEFAULT_INPUT = PATHS.data_root / "rails" / "solar_system_de440.trk"
DEFAULT_OUTPUT = PATHS.temp_root / "streams" / "rails_jolt_stream.jsonl"
MAX_FUTURE_WORKERS = 128


def dynamic_backend(args: argparse.Namespace) -> str:
    backend = str(getattr(args, "dynamic_backend", "rebound") or "rebound").strip().lower()
    if backend not in {"rebound", "rk4", "constant"}:
        return "rebound"
    return backend


def scaled_gravity_constant(table: RailTable, args: argparse.Namespace) -> float | None:
    source_g = source_gravity_constant(table)
    if source_g is None:
        return None
    return source_g * float(args.position_scale or 1.0) ** 3


def rk4_dynamic_step(
    state: tuple[float, float, float, float, float, float],
    dt: float,
    rail_start: list[tuple[float, float, float, float, float, float]],
    rail_mid: list[tuple[float, float, float, float, float, float]],
    rail_end: list[tuple[float, float, float, float, float, float]],
    sources: list[tuple[int, float]],
    G: float,
    softening: float,
) -> tuple[float, float, float, float, float, float]:
    def deriv(
        rail_states: list[tuple[float, float, float, float, float, float]],
        x: float,
        y: float,
        z: float,
        vx: float,
        vy: float,
        vz: float,
    ) -> tuple[float, float, float, float, float, float]:
        ax, ay, az = dynamic_acceleration((x, y, z), rail_states, sources, G, softening)
        return vx, vy, vz, ax, ay, az

    x, y, z, vx, vy, vz = state
    k1 = deriv(rail_start, x, y, z, vx, vy, vz)
    k2 = deriv(
        rail_mid,
        x + k1[0] * dt * 0.5,
        y + k1[1] * dt * 0.5,
        z + k1[2] * dt * 0.5,
        vx + k1[3] * dt * 0.5,
        vy + k1[4] * dt * 0.5,
        vz + k1[5] * dt * 0.5,
    )
    k3 = deriv(
        rail_mid,
        x + k2[0] * dt * 0.5,
        y + k2[1] * dt * 0.5,
        z + k2[2] * dt * 0.5,
        vx + k2[3] * dt * 0.5,
        vy + k2[4] * dt * 0.5,
        vz + k2[5] * dt * 0.5,
    )
    k4 = deriv(
        rail_end,
        x + k3[0] * dt,
        y + k3[1] * dt,
        z + k3[2] * dt,
        vx + k3[3] * dt,
        vy + k3[4] * dt,
        vz + k3[5] * dt,
    )
    values = []
    for i, value in enumerate(state):
        values.append(value + dt * (k1[i] + 2.0 * k2[i] + 2.0 * k3[i] + k4[i]) / 6.0)
    return tuple(values)  # type: ignore[return-value]


def advance_dynamic_bodies_constant(
    dynamic_bodies: list[dict[str, Any]],
    t1: float,
) -> None:
    for body in dynamic_bodies:
        body["state"] = dynamic_state_at(body, t1)
        body["t0"] = float(t1)


def advance_dynamic_bodies_rk4(
    table: RailTable,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]],
    t0: float,
    t1: float,
) -> None:
    if not dynamic_bodies or t1 == t0:
        return
    G = source_gravity_constant(table)
    sources = gravity_sources(table)
    if G is None or G <= 0.0 or not sources:
        advance_dynamic_bodies_constant(dynamic_bodies, t1)
        return

    max_step = max(1.0e-9, float(getattr(args, "dynamic_max_step", 60.0) or 60.0))
    total_dt = float(t1) - float(t0)
    steps = max(1, int(abs(total_dt) / max_step) + (1 if abs(total_dt) % max_step > 1.0e-9 else 0))
    dt = total_dt / steps
    softening = float(getattr(args, "dynamic_softening", 0.0) or 0.0)

    body_states = [dynamic_state_at(body, t0) for body in dynamic_bodies]
    t = float(t0)
    for _ in range(steps):
        rail_start = table.sample(t)
        rail_mid = table.sample(t + dt * 0.5)
        rail_end = table.sample(t + dt)
        body_states = [
            rk4_dynamic_step(state, dt, rail_start, rail_mid, rail_end, sources, G, softening)
            for state in body_states
        ]
        t += dt

    for body, state in zip(dynamic_bodies, body_states):
        body["state"] = state
        body["t0"] = float(t1)


def advance_dynamic_bodies(
    table: RailTable,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]],
    t0: float,
    t1: float,
    runtime: RailDrivenReboundRuntime | None = None,
) -> RailDrivenReboundRuntime | None:
    if not dynamic_bodies:
        if runtime is not None:
            runtime.integrate(t1)
        return runtime
    backend = dynamic_backend(args)
    if backend == "constant":
        advance_dynamic_bodies_constant(dynamic_bodies, t1)
        return None
    if backend == "rk4":
        advance_dynamic_bodies_rk4(table, args, dynamic_bodies, t0, t1)
        return None

    if runtime is None or not runtime.matches(dynamic_bodies):
        runtime = RailDrivenReboundRuntime(table, args, dynamic_bodies, t0)
    runtime.advance(dynamic_bodies, t1)
    return runtime


def create_packet(table: RailTable, args: argparse.Namespace, dynamic_bodies: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    args._metadata_revision = getattr(args, "_metadata_revision", 0)+1
    bodies = []
    for i, body in enumerate(table.bodies):
        radius = float(body.get("radius", args.default_radius)) * args.radius_scale
        visual = normalize_visual(body.get("visual"), radius)
        bodies.append(
            {
                "body_id": body.get("body_id", f"rail_{i}"),
                "source_index": i,
                "motion_type": "kinematic",
                "object_layer": args.object_layer,
                "shape": {"type": "sphere", "radius": radius},
                "visual": visual,
                "mass": float(body.get("mass_kg", 0.0)),
                "display_name": body.get("display_name"),
                "tags": {
                    "group": body.get("group", "unknown"),
                    "source": "rail",
                    "barycenter": bool(body.get("barycenter", False)),
                    "requires_kernel": body.get("requires_kernel"),
                    "parent_body_id": body.get("parent_body_id"),
                },
                "user_data": i,
            }
        )
    for body in dynamic_bodies or []:
        idx = int(body["source_index"])
        radius = float(body.get("radius", args.default_radius)) * args.radius_scale
        visual = normalize_visual(body.get("visual"), radius)
        bodies.append(
            {
                "body_id": body.get("body_id", f"dynamic_{idx}"),
                "source_index": idx,
                "motion_type": "kinematic",
                "object_layer": args.object_layer,
                "shape": {"type": "sphere", "radius": radius},
                "visual": visual,
                "mass": 0.0,
                "display_name": body.get("display_name"),
                "tags": body.get("tags", {}),
                "user_data": idx,
            }
        )
    packet = {
        "type": "create_bodies",
        "metadata_revision": args._metadata_revision,
        "schema": SCHEMA,
        "G": scaled_gravity_constant(table, args),
        "units": table.header.get("units", {}),
        "position_scale": args.position_scale,
        "radius_scale": args.radius_scale,
        "bodies": bodies,
    }
    time_basis = getattr(args, "_time_basis", None)
    if isinstance(time_basis, dict):
        packet["time_basis"] = time_basis
    return packet


def snapshot_packet(
    table: RailTable,
    states: list[tuple[float, float, float, float, float, float]],
    t: float,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    scale = args.position_scale
    bodies = []
    for i, state in enumerate(states):
        meta = table.bodies[i]
        if getattr(args, "tcp_delivery", "reliable") == "display":
            bodies.append({"body_id": meta.get("body_id", f"rail_{i}"), "source_index": i,
                "position": [v*scale for v in state[:3]], "linear_velocity": [v*scale for v in state[3:]],
                "mass": float(meta.get("mass_kg", 0.0))})
            continue
        radius = float(meta.get("radius", args.default_radius)) * args.radius_scale
        tags = {
            "group": meta.get("group", "unknown"),
            "source": "rail",
            "barycenter": bool(meta.get("barycenter", False)),
            "requires_kernel": meta.get("requires_kernel"),
            "parent_body_id": meta.get("parent_body_id"),
        }
        bodies.append(
            {
                "body_id": meta.get("body_id", f"rail_{i}"),
                "source_index": i,
                "position": [state[0] * scale, state[1] * scale, state[2] * scale],
                "rotation_xyzw": [0.0, 0.0, 0.0, 1.0],
                "linear_velocity": [state[3] * scale, state[4] * scale, state[5] * scale],
                "angular_velocity": [0.0, 0.0, 0.0],
                "mass": float(meta.get("mass_kg", 0.0)),
                "radius": radius,
                "visual": stream_visual(args, i, meta.get("visual"), radius),
                "display_name": meta.get("display_name"),
                "tags": tags,
            }
        )
    for body in dynamic_bodies or []:
        state = dynamic_state_at(body, t)
        if getattr(args, "tcp_delivery", "reliable") == "display":
            bodies.append({"body_id": body.get("body_id", f"dynamic_{body['source_index']}"),
                "source_index": int(body["source_index"]), "position": [v*scale for v in state[:3]],
                "linear_velocity": [v*scale for v in state[3:]], "mass": 0.0})
            continue
        bodies.append(
            {
                "body_id": body.get("body_id", f"dynamic_{body['source_index']}"),
                "source_index": int(body["source_index"]),
                "position": [state[0] * scale, state[1] * scale, state[2] * scale],
                "rotation_xyzw": [0.0, 0.0, 0.0, 1.0],
                "linear_velocity": [state[3] * scale, state[4] * scale, state[5] * scale],
                "angular_velocity": [0.0, 0.0, 0.0],
                "mass": 0.0,
                "radius": float(body.get("radius", args.default_radius)) * args.radius_scale,
                "visual": stream_visual(
                    args, body["source_index"], body.get("visual"),
                    float(body.get("radius", args.default_radius)) * args.radius_scale,
                ),
                "display_name": body.get("display_name"),
                "tags": body.get("tags", {}),
            }
        )
    return {"type": "snapshot", "schema": SCHEMA, "time": t, "bodies": bodies,
            **endpoint_thrust(getattr(args, "_maneuver_flight", None), t, args.position_scale),
            "authoritative_time_s": t, "sampling_kind": "exact-output-stops",
            "metadata_revision": getattr(args, "_metadata_revision", 0)}


def priority_rail_indices(args: argparse.Namespace, table: RailTable) -> set[int]:
    wanted = priority_indices(getattr(args, "future_priority_indices", None))
    return {idx for idx in wanted if 0 <= idx < table.body_count}


def future_sample_counts(
    requested: int,
    rail_count: int,
    dynamic_count: int,
    max_points: int,
    protected_rail_count: int = 0,
) -> tuple[int, int]:
    protected = max(0, min(rail_count, protected_rail_count))
    return prioritized_future_sample_counts(
        requested, rail_count + dynamic_count, dynamic_count + protected, max_points,
    )


def dynamic_reference_rail_indices(table: RailTable, dynamic_bodies: list[dict[str, Any]]) -> set[int]:
    indices: set[int] = set()
    for body in dynamic_bodies:
        tags = body.get("tags") if isinstance(body.get("tags"), dict) else {}
        for value in (tags.get("frame_idx"), body.get("frame_idx")):
            try:
                idx = int(value)
            except (TypeError, ValueError):
                continue
            if 0 <= idx < table.body_count:
                indices.add(idx)
        wanted = normalize_id(tags.get("frame_body_id") or body.get("frame_body_id"))
        if wanted:
            for idx, rail_body in enumerate(table.bodies):
                candidates = {
                    normalize_id(rail_body.get("body_id")),
                    normalize_id(rail_body.get("display_name")),
                }
                if wanted in candidates:
                    indices.add(idx)
                    break
    return indices


def rail_future_trails_for_indices(
    table: RailTable,
    indices: list[int],
    t: float,
    horizon: float,
    samples: int,
    scale: float,
) -> list[dict[str, Any]]:
    if samples < 2 or not indices:
        return []
    dt = horizon / (samples - 1)
    trails = [
        {
            "body_id": table.bodies[i].get("body_id", f"rail_{i}"),
            "idx": i,
            "source_index": i,
            "kind": "rail",
            "points": [],
        }
        for i in indices
    ]
    for step in range(samples):
        sample_t = t + step * dt
        states = table.sample_selected(sample_t, indices)
        for trail, state in zip(trails, states):
            trail["points"].append(
                [sample_t, state[0] * scale, state[1] * scale, state[2] * scale]
            )
    return trails


def rail_future_arrays_for_indices(
    table: RailTable,
    indices: list[int],
    t: float,
    horizon: float,
    samples: int,
    scale: float,
) -> list[dict[str, Any]]:
    if samples < 2 or not indices:
        return []
    dt = horizon / (samples - 1)
    import numpy as np
    grid = t + np.arange(samples, dtype=np.float64)*dt
    values = forecast_rows(table, grid, indices, scale, tracks=True)
    return [
        {
            "idx": i,
            "id": table.bodies[i].get("body_id", f"rail_{i}"),
            "kind": "rail",
            "values": values[j],
        }
        for j, i in enumerate(indices)
    ]


def clone_dynamic_bodies(dynamic_bodies: list[dict[str, Any]] | None) -> list[dict[str, Any]]:
    clones: list[dict[str, Any]] = []
    for body in dynamic_bodies or []:
        clone = dict(body)
        clone["state"] = tuple(body["state"])
        tags = body.get("tags")
        if isinstance(tags, dict):
            clone["tags"] = dict(tags)
        clones.append(clone)
    return clones


def future_worker_count(args: argparse.Namespace, task_count: int) -> int:
    try:
        requested = int(float(getattr(args, "future_workers", 1) or 1))
    except (TypeError, ValueError):
        requested = 1
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else os.cpu_count() or 1
    requested = max(1, min(MAX_FUTURE_WORKERS, cpus, requested))
    if task_count <= 0:
        return 1
    return min(requested, task_count)


def split_evenly(items: list[dict[str, Any]], chunk_count: int) -> list[list[dict[str, Any]]]:
    if not items:
        return []
    chunk_count = max(1, min(chunk_count, len(items)))
    base, extra = divmod(len(items), chunk_count)
    chunks = []
    start = 0
    for i in range(chunk_count):
        size = base + (1 if i < extra else 0)
        chunks.append(items[start:start + size])
        start += size
    return chunks


def dynamic_future_trails_for_bodies(
    table: RailTable,
    t: float,
    dt: float,
    samples: int,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]],
    hermite_limit: int = 0,
) -> list[dict[str, Any]]:
    import numpy as np
    times = [t + step*dt for step in range(samples)]
    refs = reference_indices(table, dynamic_bodies, t) if hermite_limit else {}
    # Refine independent predictions on their own time grid. Every inserted state
    # comes from the same force model and epoch as its endpoints.
    for depth in range(7):
        dynamic_prediction = clone_dynamic_bodies(dynamic_bodies)
        rows = np.empty((len(times), len(dynamic_prediction), 6))
        runtime = None
        previous = t
        for step, sample_t in enumerate(times):
            runtime = advance_dynamic_bodies(table, args, dynamic_prediction, previous, sample_t, runtime)
            rows[step] = [dynamic_state_at(body, sample_t) for body in dynamic_prediction]
            previous = sample_t
        if depth == 6 or not refs or len(times) >= hermite_limit:
            break
        indices = list(dict.fromkeys(refs.values()))
        centers = forecast_rows(table, times, indices)
        slots = {key: i for i, key in enumerate(indices)}
        pairs = [(i, slots[refs[b["body_id"]]]) for i, b in enumerate(dynamic_prediction) if b["body_id"] in refs]
        new_times = refine_columns(times, rows, centers, pairs, hermite_limit)
        if new_times is None:
            break
        times = new_times
    trails = []
    for i, body in enumerate(dynamic_prediction):
        idx = int(body["source_index"])
        trails.append(
            {
                "body_id": body.get("body_id", f"dynamic_{idx}"),
                "idx": idx,
                "source_index": idx,
                "kind": "dynamic",
                "points": np.column_stack((times, rows[:, i, :6 if hermite_limit else 3]*args.position_scale)).tolist(),
            }
        )
    return trails


def dynamic_future_trails_parallel(
    table: RailTable,
    t: float,
    dt: float,
    samples: int,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]],
    hermite_limit: int = 0,
) -> list[dict[str, Any]]:
    workers = future_worker_count(args, len(dynamic_bodies))
    if workers <= 1:
        return dynamic_future_trails_for_bodies(table, t, dt, samples, args, dynamic_bodies, hermite_limit)

    chunks = split_evenly(dynamic_bodies, workers)
    trails: list[dict[str, Any]] = []
    with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="future-body") as executor:
        futures = [
            (chunk, executor.submit(dynamic_future_trails_for_bodies, table, t, dt, samples, args, chunk, hermite_limit))
            for chunk in chunks
        ]
        for chunk, future in futures:
            try:
                trails.extend(future.result())
            except Exception as exc:
                print(
                    f"[rails_to_jolt] future worker failed for {len(chunk)} bodies; "
                    f"falling back to serial chunk: {exc}",
                    file=sys.stderr,
                )
                trails.extend(dynamic_future_trails_for_bodies(table, t, dt, samples, args, chunk, hermite_limit))
    return trails


def future_trails_packet(
    table: RailTable,
    t: float,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]] | None = None,
) -> dict[str, Any] | None:
    horizon = max(0.0, float(args.future_horizon or 0.0))
    dynamic_prediction = clone_dynamic_bodies(dynamic_bodies)
    if horizon <= 0.0:
        return None

    duration = float(table.header.get("duration_seconds", 0.0))
    if duration > 0.0:
        horizon = max(0.0, min(horizon, duration - t))
    if horizon <= 0.0:
        return None

    protected_indices = dynamic_reference_rail_indices(table, dynamic_prediction) if dynamic_prediction else set()
    protected_indices.update(priority_rail_indices(args, table))
    rail_samples, dynamic_samples = future_sample_counts(
        args.future_samples,
        table.body_count,
        len(dynamic_prediction),
        getattr(args, "future_max_points", 6000),
        len(protected_indices),
    )
    rail_dt = horizon / (rail_samples - 1) if rail_samples >= 2 else 0.0
    dynamic_dt = horizon / (dynamic_samples - 1)
    scale = args.position_scale
    protected = sorted(protected_indices)
    background = [i for i in range(table.body_count) if i not in protected_indices]
    trails = []
    trails.extend(rail_future_trails_for_indices(table, protected, t, horizon, dynamic_samples, scale))
    trails.extend(rail_future_trails_for_indices(table, background, t, horizon, rail_samples, scale))
    if dynamic_prediction:
        trails.extend(dynamic_future_trails_parallel(table, t, dynamic_dt, dynamic_samples, args, dynamic_prediction))

    return {
        "type": "future_trails",
        "schema": SCHEMA,
        "source": "rail",
        "time": t,
        "t0": t,
        "horizon": horizon,
        "dt": min(value for value in (rail_dt, dynamic_dt) if value > 0.0),
        "rail_dt": rail_dt,
        "dynamic_dt": dynamic_dt if dynamic_prediction else None,
        "rail_samples": rail_samples,
        "dynamic_samples": dynamic_samples if dynamic_prediction else 0,
        "trails": trails,
    }


def future_trails_binary_packet(
    table: RailTable,
    t: float,
    args: argparse.Namespace,
    dynamic_bodies: list[dict[str, Any]] | None = None,
) -> bytes | None:
    horizon = max(0.0, float(args.future_horizon or 0.0))
    dynamic_prediction = clone_dynamic_bodies(dynamic_bodies)
    if horizon <= 0.0:
        return None

    if table.end > table.start:
        horizon = min(horizon, table.end - t)
    if horizon <= 0.0:
        return None

    protected_indices = dynamic_reference_rail_indices(table, dynamic_prediction) if dynamic_prediction else set()
    protected_indices.update(reference_indices(table, dynamic_prediction, t).values())
    protected_indices.update(priority_rail_indices(args, table))
    configured = int(getattr(args, "future_max_points", 6000))
    budget = min(262144, configured) if configured > 0 else 262144
    if 2*max(1, len(protected_indices) + len(dynamic_prediction)) > budget:
        return None
    rail_samples, dynamic_samples = future_sample_counts(
        args.future_samples,
        table.body_count,
        len(dynamic_prediction),
        budget,
        len(protected_indices),
    )
    dynamic_dt = horizon / (dynamic_samples - 1)
    scale = args.position_scale
    protected = sorted(protected_indices)
    background = [i for i in range(table.body_count) if i not in protected_indices]
    trails = []
    trails.extend(rail_future_arrays_for_indices(table, protected, t, horizon, dynamic_samples, scale))
    if dynamic_prediction:
        available = budget - dynamic_samples*len(protected)
        limit = max(dynamic_samples, min(8192, (available - 2*len(background)) // len(dynamic_prediction)))
        dynamic = dynamic_future_trails_parallel(table, t, dynamic_dt, dynamic_samples, args, dynamic_prediction, limit)
        if background:
            rail_samples = min(rail_samples, (available - sum(len(d["points"]) for d in dynamic)) // len(background))
        trails.extend({"idx": d["idx"], "id": d["body_id"], "kind": d["kind"], "values": d["points"]} for d in dynamic)
    elif background and rail_samples >= 2:
        background = background[:(budget-dynamic_samples*len(protected)) // rail_samples]
    trails.extend(rail_future_arrays_for_indices(table, background, t, horizon, rail_samples, scale))
    rail_dt = horizon/(rail_samples-1) if rail_samples >= 2 else 0.
    return encode_future_trails_hermite_arrays(
        schema=SCHEMA,
        source="rail",
        time_value=t,
        t0=t,
        horizon=horizon,
        dt=min(value for value in (rail_dt, dynamic_dt) if value > 0.0),
        trail_arrays=trails,
        metadata={"sampling_kind": "rail-hermite-v2"},
    )


class FutureTrailWorker:
    def __init__(self, rail_path: str) -> None:
        self._native = ManeuverFuture()
        self._rail_path = rail_path
        self._table = None
        self._window = None
        self._executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="future-rails")
        self._pending: Future[tuple[RailWindow | None, dict[str, Any] | bytes | None]] | None = None

    def request(self, t: float, args: argparse.Namespace, dynamic_bodies: list[dict[str, Any]] | None = None) -> bool:
        if getattr(args, "_maneuver_flight", None) is not None:
            return self._native.request(args._maneuver_service, args)
        args = argparse.Namespace(**{key: value for key, value in vars(args).items() if not key.startswith("_maneuver")})
        if self._pending is not None and not self._pending.done():
            return False
        self._pending = self._executor.submit(
            self._predict,
            t,
            args,
            clone_dynamic_bodies(dynamic_bodies),
            self._window,
        )
        return True

    def _predict(self, t, args, bodies, previous):
        path = Path(self._rail_path)
        if self._table is None or self._table.file_stat != RailTable._stat_key(path.stat()):
            self._close_table()
            self._table = RailTable(path)
        if should_write_binary_future(getattr(args, "mode", "stdout"), getattr(args, "future_wire_format", "auto")):
            cadence = getattr(args, "_rail_window_cadence", 0.)
            if cadence and not bodies:
                table = self._table
                indices = {b.get("body_id", f"rail_{i}"): i for i, b in enumerate(table.bodies)}
                window = RailWindow.plan(previous, start=t, limit=min(table.end, args.t_end or table.end),
                    horizon=args.future_horizon, samples=max(2, min(8192, args.future_samples)),
                    budget=min(args.future_max_points or 262144, 262144), indices=indices,
                    cadence=cadence, time_scale=args.time_scale, output_dt=args.dt_out,
                    descriptor=table.descriptor.to_dict(), scale=args.position_scale, context=None)
                if window:
                    return window, window.encode(table, indices, args.position_scale)
            return None, future_trails_binary_packet(self._table, t, args, bodies)
        return None, future_trails_packet(self._table, t, args, bodies)

    def _close_table(self):
        if self._table is not None:
            self._table.close()
            self._table = None

    def pop_ready(self, wait: bool = False) -> dict[str, Any] | bytes | None:
        if self._native.job is not None:
            return self._native.pop_ready(wait)
        if self._pending is None:
            return None
        if not wait and not self._pending.done():
            return None
        try:
            self._window, packet = self._pending.result()
            return packet
        except Exception as exc:
            print(f"[rails_to_jolt] future worker failed: {exc}", file=sys.stderr)
            return None
        finally:
            self._pending = None

    def close(self, wait: bool = False) -> None:
        if self._pending is not None:
            self._pending.cancel()
        self._native.close()
        self._executor.submit(self._close_table)
        self._executor.shutdown(wait=wait)
        self._pending = None

    def invalidate(self):
        self._window = None
        self._native.invalidate()
        if self._pending is not None:
            self._pending.cancel()
            self._pending = None


def _catalog(table, dynamic_bodies) -> BodyCatalog:
    def entries():
        for i, body in enumerate(table.bodies):
            yield i, body.get("body_id", f"rail_{i}"), body.get("display_name")
        for body in dynamic_bodies:
            i = int(body["source_index"])
            yield i, body.get("body_id", f"dynamic_{i}"), body.get("display_name")
    return BodyCatalog(entries())


def apply_add_body_command(
    table: RailTable,
    args: argparse.Namespace,
    command: dict[str, Any],
    t: float,
    states: list[tuple[float, float, float, float, float, float]],
    dynamic_bodies: list[dict[str, Any]],
) -> bool:
    if command.get("type") != "command" or command.get("command") != "add_body":
        return False

    def frame_state(i):
        if i < table.body_count:
            return states[i]
        return dynamic_state_at(next(b for b in dynamic_bodies if int(b["source_index"]) == i), t)

    index = table.body_count + len(dynamic_bodies)
    created = _catalog(table, dynamic_bodies).spawn(args, command, index, frame_state)
    if created is None:
        return False
    body, state = created
    body["tags"].update(rail_overlay=True, maneuver_generation=0)
    dynamic_bodies.append({**body, "source_index": index, "t0": float(t), "state": state})
    print(f"[rails_to_jolt] added dynamic overlay body {body['body_id']!r} at index {index}", file=sys.stderr)
    return True


def apply_set_visual_command(
    table: RailTable,
    args: argparse.Namespace,
    command: dict[str, Any],
    dynamic_bodies: list[dict[str, Any]],
) -> dict | None:
    if command.get("type") != "command" or command.get("command") != "set_visual":
        return None
    catalog = _catalog(table, dynamic_bodies)
    idx = catalog.visual_index(command)
    if idx < 0:
        return visual_result(command)
    body = (table.bodies[idx] if idx < table.body_count else
            next(b for b in dynamic_bodies if int(b["source_index"]) == idx))
    radius = float(body.get("radius", args.default_radius)) * args.radius_scale
    body["visual"] = normalize_visual(command.get("visual"), radius)
    return visual_result(command, idx, catalog.ids[idx], body["visual"])


def run(args: argparse.Namespace) -> None:
    with ExitStack() as resources:
        table = RailTable(Path(args.input))
        resources.callback(table.close)
        args._time_basis = time_basis_from_metadata(table.header, override_epoch=args.epoch_utcgregorian, source="rail")
        t_end = args.t_end if args.t_end is not None else float(table.header["duration_seconds"])
        table.require_coverage(0.0, float(t_end))
        if args.dt_out is None:
            args.dt_out = table.sample_dt
        t = last_dynamic_t = 0.0
        trajectory_schedule = TrajectorySchedule(t)
        dynamic_bodies: list[dict[str, Any]] = []
        args._maneuver_flight = None
        maneuver_service = ManeuverService(
            lambda: args._maneuver_flight, end_time=min(float(t_end), float(table.header["duration_seconds"])),
            snapshot=lambda: rail_snapshot(args, table, dynamic_bodies),
        )
        args._maneuver_service = maneuver_service
        resources.callback(maneuver_service.close)
        dynamic_runtime = RailDrivenReboundRuntime(table, args, dynamic_bodies, t) if dynamic_backend(args) == "rebound" else None
        sink = resources.enter_context(make_sink(args))
        contacts = resources.enter_context(RailFlightContacts(table))
        control = StreamControl(args, maneuver_service, sink, name="rails_to_jolt", start=t, end=t_end)
        resources.callback(control.server.close)
        timing, pacer = control.timing, control.pacer

        def authority_snapshot():
            flight = args._maneuver_flight
            at = float(flight.sim.t) if flight is not None else t
            bodies = dynamic_bodies
            if flight is not None:
                bodies = [{**body, "t0": at, "state": (p.x, p.y, p.z, p.vx, p.vy, p.vz)}
                          for body, p in zip(dynamic_bodies, flight.sim.particles)]
            return snapshot_packet(table, table.sample(at), at, args, bodies)

        def seek_to(seek: RuntimeSeek) -> dict:
            nonlocal dynamic_runtime, last_dynamic_t, t, states, trajectory_schedule
            contacts.topology(dynamic_bodies, t, table.sample(t))
            states = table.sample(seek.target_time)
            dynamic_runtime = advance_dynamic_bodies(
                table, args, dynamic_bodies, last_dynamic_t, seek.target_time, dynamic_runtime,
            )
            t = last_dynamic_t = seek.target_time
            contacts.reset(t, states, dynamic_bodies)
            trajectory_schedule = TrajectorySchedule(t)
            return snapshot_packet(table, states, t, args, dynamic_bodies)

        control.start(lambda: create_packet(table, args, dynamic_bodies), authority_snapshot)
        control.status.write_topology(create_packet(table, args, dynamic_bodies))
        contacts.topology(dynamic_bodies, t, table.sample(t))
        future = FutureSchedule(args, sink, lambda: FutureTrailWorker(args.input),
                                lambda worker, now: worker.request(now, args, dynamic_bodies))
        resources.callback(future.close)
        future.reset(t)
        lag_warning_count = 0

        def process_commands() -> bool:
            nonlocal dynamic_runtime
            changes = control.drain(
                t, seek_to=seek_to,
                add_body=lambda command: apply_add_body_command(table, args, command, t, states, dynamic_bodies),
                set_visual=lambda command: apply_set_visual_command(table, args, command, dynamic_bodies),
            )
            # Reconnects, including while paused, require a fresh baseline.
            # Only a peer that negotiated rolling updates gets incremental tails.
            epoch = getattr(sink, "rail_window_epoch", None)
            if epoch != getattr(args, "_rail_window_epoch", None):
                args._rail_window_epoch = epoch
                changes.prediction = True
            args._rail_window_cadence = future.cadence if epoch is not None else 0.0

            if changes.topology:
                contacts.topology(dynamic_bodies, t, states)
            if changes.topology or changes.maneuver:
                dynamic_runtime = advance_dynamic_bodies(
                    table, args, dynamic_bodies, t, t, None if changes.topology else dynamic_runtime,
                )
                if changes.topology:
                    control.status.write_topology(create_packet(table, args, dynamic_bodies))
                sink.write(snapshot_packet(table, states, t, args, dynamic_bodies))
                if timing.snapshot().paused:
                    control.status.publish()
            if changes.seek or changes.topology or changes.prediction or changes.maneuver:
                if ((changes.maneuver or args.future_horizon <= 0) and args._rail_window_cadence
                        and should_write_binary_future(args.mode, args.future_wire_format)):
                    sink.write_future(encode_future_trails_hermite_arrays(
                        schema=SCHEMA, source="rail", time_value=t, t0=t, horizon=0., dt=0., trail_arrays=(),
                    ), args)
                future.reset(t)
            elif changes.timing:
                future.retime(t)
            return changes.seek

        sampler = None
        sampler_revision = None
        while t <= t_end + 1.0e-12:
            states = table.sample_array(t)
            flight = args._maneuver_flight
            dense_display = (flight is not None
                             and flight.native is not None and dynamic_runtime is not None)
            if dense_display:
                from the_orbit_game.maneuvers.native import NativeSampler
                if sampler is None or sampler.flight is not flight or sampler_revision != args._metadata_revision:
                    sampler = NativeSampler(flight, [str(body["body_id"]) for body in dynamic_bodies])
                    sampler.meters = 1.0
                    sampler_revision = args._metadata_revision

                def emit(sample_t, rows, authority, *, sample_kind, step_hash, event=None):
                    import numpy as np
                    header = sample_header(maneuver_service, sampler, rows, sample_t, authority,
                                           sample_kind, step_hash, event, args.position_scale)
                    rail_rows = table.sample_array(sample_t)
                    if args.realtime:
                        pacer.wait(sample_t, timing)
                    if getattr(sink, "kinematics", False) and event is None:
                        visible = np.concatenate((rail_rows, rows))
                        sink.write_kinematics(visible, args.position_scale, args._metadata_revision, header)
                        return
                    sampled = [{**body, "state": tuple(row), "t0": sample_t}
                               for body, row in zip(dynamic_bodies, rows)]
                    packet = snapshot_packet(table, rail_rows, sample_t, args, sampled)
                    packet.update(header, type="snapshot", time=sample_t)
                    sink.write(packet)

                reached = publish_trajectory(flight, t, trajectory_schedule, sampler, emit, single_window=args.realtime,
                    on_window=contacts.accepted_window if dynamic_bodies and contacts.process is not None else None,
                    event_body_ids=[body.get("body_id", f"rail_{i}") for i, body in enumerate(table.bodies)])
                if reached != t:
                    t = reached
                    states = table.sample_array(t)
                dynamic_runtime.write_back(dynamic_bodies, t)
            else:
                dynamic_runtime = advance_dynamic_bodies(table, args, dynamic_bodies, last_dynamic_t, t, dynamic_runtime)
            contacts.endpoint(t, states, dynamic_bodies)
            last_dynamic_t = t
            if not dense_display or t == 0:
                if getattr(sink, "kinematics", False):
                    rows = states
                    if dynamic_bodies:
                        import numpy as np
                        rows = np.concatenate((np.asarray(states).reshape(-1, 6),
                                               [dynamic_state_at(body, t) for body in dynamic_bodies]))
                    sink.write_kinematics(rows, args.position_scale, args._metadata_revision,
                        {"type": "state", "t": t, "authoritative_time_s": t, "sampling_kind": "exact-output-stops",
                         **endpoint_thrust(flight, t, args.position_scale)})
                else:
                    sink.write(snapshot_packet(table, states, t, args, dynamic_bodies))
            control.status.publish()
            if process_commands():
                continue
            future.publish(t)
            if args.realtime:
                lag = pacer.wait(t, timing)
                if lag_warning_count < 5 and lag > 1:
                    print(f"[rails_to_jolt] realtime lag {lag:.2f}s", file=sys.stderr)
                    lag_warning_count += 1
            if t >= t_end:
                break
            while True:
                timing.activity.clear()
                if process_commands():
                    continue
                timing_snapshot = timing.snapshot()
                if not timing_snapshot.paused or t >= t_end:
                    break
                future.publish()
                pacer.reset(t, timing_snapshot)
                maneuver_service.wait_paused()
            if t >= t_end:
                break
            current_timing = timing.snapshot()
            if dense_display:
                trajectory_schedule.configure_output(t, current_timing)
                t = trajectory_schedule.boundary(t, current_timing, t_end, realtime=args.realtime)
            else:
                t = min(t + current_timing.dt_out, t_end)
        control.flush_statuses()
        future.publish(wait=True)
        sink.write({"type": "end", "schema": SCHEMA, "time": t_end})


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Stream The Orbit Game trajectory rail cache and dynamic bodies.")
    parser.add_argument("--input", default=str(DEFAULT_INPUT), help="Rail cache.")
    parser.add_argument("--t-end", type=float, help="End time in rail seconds; defaults to rail duration.")
    parser.add_argument("--dt-out", type=float, help="Output interval in rail seconds; defaults to rail sample dt.")
    add_output_options(parser, DEFAULT_OUTPUT, default_radius=1.0)
    add_telemetry_options(parser, future_every=3600.0)
    parser.add_argument("--future-workers", type=int, default=1, help="Worker limit for dynamic trajectory prediction.")
    parser.add_argument("--dynamic-backend", choices=("rebound", "rk4", "constant"), default="rebound", help="Backend for dynamic bodies in rail mode.")
    parser.add_argument("--dynamic-max-step", type=float, default=60.0, help="Maximum integration step for dynamic bodies, in seconds.")
    parser.add_argument("--dynamic-softening", type=float, default=0.0, help="Gravity softening length for dynamic bodies, in rail distance units.")
    parser.add_argument("--rail-grouping", choices=("single-v1", "rail-dependencies-v1", "rail-packed-v2"), default=None,
                        help="Explicit numerical policy; default THE_ORBIT_GAME_RAIL_GROUPING or single-v1.")
    parser.add_argument("--rail-group-workers", type=int, choices=range(1, 5), default=None,
                        help="Live numerical lanes, 1..4; preview/future each reserve one separate lane.")
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    run(parse_args(argv))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
