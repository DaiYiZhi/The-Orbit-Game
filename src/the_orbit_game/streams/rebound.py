#!/usr/bin/env python3
"""Stream REBOUND telemetry and optional physical samples for a local Jolt consumer."""

from __future__ import annotations

import argparse
import math
import sys
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from typing import Any, Sequence

from the_orbit_game.maneuvers.future import ManeuverFuture
from the_orbit_game.runtime.future_wire import encode_future_trails_hermite_arrays, should_write_binary_future
from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.runtime.time_basis import time_basis_from_metadata
from the_orbit_game.runtime.timing import RuntimeSeek
from the_orbit_game.runtime.trajectory import TrajectorySchedule, endpoint_thrust, publish_trajectory, sample_header
from the_orbit_game.streams.control import StreamControl
from the_orbit_game.streams.identity import BodyCatalog
from the_orbit_game.streams.jolt_output import JoltOutput
from the_orbit_game.streams.native_maneuvers import attach_rebound, refresh_rebound
from the_orbit_game.streams.options import add_output_options, add_rebound_options, add_telemetry_options
from the_orbit_game.streams.output import SCHEMA, make_sink
from the_orbit_game.streams.prediction import FutureSchedule, prioritized_future_sample_counts, priority_indices
from the_orbit_game.streams.rebound_gravity import use_massless_test_particles
from the_orbit_game.streams.rebound_scene import (
    body_metadata, build_default_simulation, load_simulation, metadata_radius, particle_name,
    particle_radius, read_scene_metadata,
)
from the_orbit_game.streams.visual import normalize_visual, stream_visual, visual_result


PATHS = runtime_paths()
DEFAULT_OUTPUT = PATHS.temp_root / "streams" / "rebound_jolt_stream.jsonl"


def ensure_metadata_slot(args: argparse.Namespace, index: int) -> dict[str, Any]:
    metadata = getattr(args, "_body_metadata", None)
    if not isinstance(metadata, list):
        metadata = []
        args._body_metadata = metadata
    while len(metadata) <= index:
        metadata.append({})
    if not isinstance(metadata[index], dict):
        metadata[index] = {}
    return metadata[index]


def create_packet(sim: Any, args: argparse.Namespace) -> dict[str, Any]:
    """
    构建 'create_bodies' 包——告知 Jolt 端需要创建哪些运动学刚体。
    每个粒子映射为一个球体形状的 kinematic 刚体。
    默认不包含粒子0（中心恒星），除非 --include-static-source 为真。
    """
    args._metadata_revision = getattr(args, "_metadata_revision", 0)+1
    bodies = []
    for i, p in enumerate(sim.particles):
        # 默认跳过中心质量（索引0），除非用户显式要求包含
        if not args.include_static_source and i == 0:
            continue
        radius = (metadata_radius(args, i) or particle_radius(p, args.default_radius)) * args.radius_scale
        meta = body_metadata(args, i)
        visual = stream_visual(args, i, meta.get("visual"), radius)
        bodies.append(
            {
                "body_id": particle_name(i, p, args),       # Jolt 端唯一标识
                "source_index": i,                     # REBOUND 粒子索引（调试用）
                "motion_type": "kinematic",            # 运动学类型：位置由外部驱动
                "object_layer": args.object_layer,     # 碰撞层
                "shape": {"type": "sphere", "radius": radius},  # 球体碰撞形状
                "visual": visual,
                "mass": float(p.m),                    # 质量
                "display_name": meta.get("display_name"),
                "tags": meta.get("tags", {}),
                "user_data": i,                        # 用户自定义数据（索引）
            }
        )
    packet = {
        "type": "create_bodies",
        "metadata_revision": args._metadata_revision,
        "schema": SCHEMA,
        "G": float(sim.G) * float(args.position_scale or 1.0) ** 3,
        "position_scale": args.position_scale,
        "radius_scale": args.radius_scale,
        "bodies": bodies,
    }
    units = getattr(args, "_input_metadata_units", {})
    if isinstance(units, dict) and units:
        packet["units"] = units
    time_basis = getattr(args, "_time_basis", None)
    if isinstance(time_basis, dict):
        packet["time_basis"] = time_basis
    return packet


def body_state(index: int, particle: Any, args: argparse.Namespace, scaled_row=None) -> dict[str, Any]:
    """
    构建单个粒子的运动状态 dict。
    位置和速度乘以输出缩放系数 position_scale，物理单位由输入元数据决定。
    rotation 固定为单位四元数（无旋转），angular_velocity 固定为零。
    """
    scale = args.position_scale
    if scaled_row is None:
        position = [float(particle.x)*scale, float(particle.y)*scale, float(particle.z)*scale]
        velocity = [float(particle.vx)*scale, float(particle.vy)*scale, float(particle.vz)*scale]
    else:
        position, velocity = scaled_row[:3], scaled_row[3:]
    if getattr(args, "tcp_delivery", "reliable") == "display":
        return {"body_id": particle_name(index, particle, args), "source_index": index,
                "position": position, "linear_velocity": velocity,
                "mass": float(particle.m)}
    meta = body_metadata(args, index)
    radius = (metadata_radius(args, index) or particle_radius(particle, args.default_radius)) * args.radius_scale
    return {
        "body_id": particle_name(index, particle, args),
        "source_index": index,
        "position": position,
        "rotation_xyzw": [0.0, 0.0, 0.0, 1.0],    # 单位四元数：无旋转
        "linear_velocity": velocity,
        "angular_velocity": [0.0, 0.0, 0.0],       # 无角速度（粒子是点质量）
        "mass": float(particle.m),
        "radius": radius,
        "visual": stream_visual(args, index, meta.get("visual"), radius),
        "display_name": meta.get("display_name"),
        "tags": meta.get("tags", {}),
    }


def energy_sample(sim, args):
    cached = getattr(args, "_energy_sample", None)
    now = time.monotonic()
    if cached is None or now >= cached[0] or float(sim.t) < cached[1]:
        if not hasattr(sim, "energy"):
            return {}
        cached = args._energy_sample = (now + 1.0, float(sim.t), float(sim.energy()))
    return {"energy": cached[2], "energy_time_s": cached[1]} if math.isfinite(cached[2]) else {}


def exact_metadata(sim, args):
    t = float(sim.t)
    return {"authoritative_time_s": t, "sampling_kind": "exact-output-stops", **energy_sample(sim, args),
            **endpoint_thrust(getattr(args, "_maneuver_flight", None), t, args.position_scale)}


def write_current_snapshot(sim, args, sink):
    if not getattr(sink, "kinematics", False):
        sink.write(snapshot_packet(sim, args))
        return
    import numpy as np
    rows = getattr(args, "_kinematic_rows", None)
    if rows is None or len(rows) != sim.N:
        rows = args._kinematic_rows = np.empty((sim.N, 6), dtype=np.float64)
    sim.serialize_particle_data(xyzvxvyvz=rows)
    visible = rows if args.include_static_source else rows[1:]
    sink.write_kinematics(visible, args.position_scale, args._metadata_revision,
                          {"type": "state", "t": float(sim.t), **exact_metadata(sim, args)})


def snapshot_packet(sim: Any, args: argparse.Namespace, *, rows=None, header=None) -> dict[str, Any]:
    """
    构建 'snapshot' 包——包含当前时间步所有粒子的运动状态。
    这是流中的高频数据包，每个 dt_out 间隔产生一个。
    """
    scaled = (rows * args.position_scale).tolist() if rows is not None else None
    bodies = []
    for i, p in enumerate(sim.particles):
        if not args.include_static_source and i == 0:
            continue
        bodies.append(body_state(i, p, args, None if scaled is None else scaled[i]))
    return {
        **(exact_metadata(sim, args) if header is None else header),
        "type": "snapshot",
        "metadata_revision": getattr(args, "_metadata_revision", 0),
        "schema": SCHEMA,
        "time": float(sim.t) if header is None else header["t"],
        "bodies": bodies,
    }


def future_sample_steps(samples: int, max_samples: int) -> set[int]:
    if samples < 2 or max_samples < 2:
        return set()
    if samples >= max_samples:
        return set(range(max_samples))
    return {round(i * (max_samples - 1) / (samples - 1)) for i in range(samples)}


def future_trails_payload(sim: Any, args: argparse.Namespace, copy_sim: bool = True, *,
                          cancelled=None) -> dict[str, Any] | bytes | None:
    import numpy as np
    binary = should_write_binary_future(args.mode, args.future_wire_format)
    horizon = max(0.0, float(args.future_horizon or 0.0))
    if not horizon:
        return None
    count = len(sim.particles)
    included = list(range(0 if args.include_static_source else 1, count))
    wanted = priority_indices(args.future_priority_indices)
    priority = wanted.intersection(included) if wanted else set()
    background_samples, priority_samples = prioritized_future_sample_counts(
        args.future_samples, len(included), len(priority), getattr(args, "future_max_points", 6000))
    by_count = {}
    for index in included:
        samples = priority_samples if index in priority else background_samples
        if samples >= 2:
            by_count.setdefault(samples, []).append(index)
    if not by_count:
        return None

    future = sim.copy() if copy_sim else sim
    t0 = float(future.t)
    max_samples = max(by_count)
    dt = horizon / (max_samples - 1)
    scale = args.position_scale
    groups = []
    tracks = {}
    serialized_rows = None
    for samples, indices in by_count.items():
        steps = sorted(future_sample_steps(samples, max_samples))
        data = np.empty((len(indices), samples, 7 if binary else 4), dtype="<f8")
        data[:, :, 0] = [t0 + step*dt for step in steps]
        groups.append((indices, dict(zip(steps, range(samples))), data))
        tracks.update(zip(indices, data))
        if len(indices) * 2 >= count and hasattr(future, "serialize_particle_data"):
            serialized_rows = np.empty((count, 6 if binary else 3), dtype=np.float64)

    for step in range(max_samples):
        if cancelled is not None and cancelled.is_set():
            return None
        if step:
            future.integrate(t0 + step*dt)
        serialized = False
        for indices, slots, data in groups:
            slot = slots.get(step)
            if slot is None:
                continue
            if serialized_rows is not None and len(indices) * 2 >= count:
                if not serialized:
                    future.serialize_particle_data(**{"xyzvxvyvz" if binary else "xyz": serialized_rows})
                    serialized = True
                np.multiply(serialized_rows[indices], scale, out=data[:, slot, 1:])
            else:
                particles = future.particles
                for row, index in enumerate(indices):
                    p = particles[index]
                    data[row, slot, 1:4] = (p.x*scale, p.y*scale, p.z*scale)
                    if binary:
                        data[row, slot, 4:] = (p.vx*scale, p.vy*scale, p.vz*scale)

    trails = []
    for index in included:
        if index not in tracks:
            continue
        name = particle_name(index, future.particles[index], args)
        if binary:
            trails.append({"idx": index, "id": name, "kind": "rebound", "values": tracks[index]})
        else:
            trails.append({"idx": index, "source_index": index, "body_id": name, "kind": "rebound",
                           "points": tracks[index].tolist()})
    if binary:
        return encode_future_trails_hermite_arrays(schema=SCHEMA, source="rebound", time_value=t0, t0=t0,
                                                   horizon=horizon, dt=dt, trail_arrays=trails)
    return {"type": "future_trails", "schema": SCHEMA, "source": "rebound", "time": t0, "t0": t0,
            "horizon": horizon, "dt": dt, "samples": max_samples,
            "priority_samples": priority_samples if priority else 0,
            "background_samples": background_samples if priority else max_samples,
            "priority_indices": sorted(priority), "trails": trails}


class FutureTrailWorker:
    def __init__(self) -> None:
        self._native = ManeuverFuture()
        self._executor: ThreadPoolExecutor | None = None
        self._cancel = threading.Event()
        self._pending: Future[dict[str, Any] | bytes | None] | None = None

    def request(self, sim: Any, args: argparse.Namespace) -> bool:
        if getattr(args, "_maneuver_flight", None) is not None:
            return self._native.request(args._maneuver_service, args)
        if self._pending is not None and not self._pending.done():
            return False
        if self._executor is None:
            self._executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="future-trails")
        self._cancel = threading.Event()
        settings = argparse.Namespace(**vars(args))
        self._pending = self._executor.submit(future_trails_payload, sim.copy(), settings, False, cancelled=self._cancel)
        return True

    def pop_ready(self, wait: bool = False) -> dict[str, Any] | bytes | None:
        if self._native.job is not None:
            return self._native.pop_ready(wait)
        if self._pending is None:
            return None
        if not wait and not self._pending.done():
            return None
        try:
            return self._pending.result()
        finally:
            self._pending = None

    def invalidate(self):
        self._native.invalidate()
        self._cancel.set()
        if self._pending is not None:
            self._pending.cancel()
            self._pending = None

    def close(self, wait: bool = False) -> None:
        self._native.close()
        self._cancel.set()
        if self._executor is not None:
            self._executor.shutdown(wait=wait, cancel_futures=True)


def _catalog(sim, args) -> BodyCatalog:
    return BodyCatalog((i, particle_name(i, p, args), body_metadata(args, i).get("display_name"))
                       for i, p in enumerate(sim.particles))


def apply_add_body_command(sim: Any, args: argparse.Namespace, command: dict[str, Any]) -> bool:
    if command.get("type") != "command" or command.get("command") != "add_body":
        return False

    def frame_state(i):
        p = sim.particles[i]
        return p.x, p.y, p.z, p.vx, p.vy, p.vz

    index = len(sim.particles)
    created = _catalog(sim, args).spawn(args, command, index, frame_state)
    if created is None:
        return False
    body, (x, y, z, vx, vy, vz) = created
    body_id = body["body_id"]
    # Vendored REBOUND hashes ASCII names. Metadata owns the full Unicode ID.
    sim.add(m=0.0, x=x, y=y, z=z, vx=vx, vy=vy, vz=vz, r=body["radius"],
            hash=body_id if body_id.isascii() else 0)
    use_massless_test_particles(sim)
    body["tags"]["restricted_nbody"] = True
    meta = ensure_metadata_slot(args, index)
    meta.clear()
    meta.update(body, mass_kg=0.0)
    print(f"[rebound_to_jolt] added massless body {body_id!r} at index {index}", file=sys.stderr)
    return True


def apply_set_visual_command(sim: Any, args: argparse.Namespace, command: dict[str, Any]) -> dict | None:
    if command.get("type") != "command" or command.get("command") != "set_visual":
        return None
    index = _catalog(sim, args).visual_index(command)
    if not (0 <= index < len(sim.particles)):
        print(
            f"[rebound_to_jolt] rejected set_visual for {command.get('body_id')!r}/{command.get('idx')!r}: body not found",
            file=sys.stderr,
        )
        return visual_result(command)
    radius = (metadata_radius(args, index) or particle_radius(sim.particles[index], args.default_radius)) * args.radius_scale
    meta = ensure_metadata_slot(args, index)
    meta["visual"] = normalize_visual(command.get("visual"), radius)
    print(f"[rebound_to_jolt] updated visual for {particle_name(index, sim.particles[index], args)!r}", file=sys.stderr)
    return visual_result(command, index, particle_name(index, sim.particles[index], args), meta["visual"])


def run(args: argparse.Namespace) -> None:
    read_scene_metadata(args)
    args._time_basis = time_basis_from_metadata(
        args._input_metadata_packet, override_epoch=args.epoch_utcgregorian, source="rebound",
    )
    # 加载仿真：指定输入文件则从文件加载，否则构建默认场景
    if args.input:
        sim = load_simulation(Path(args.input), args.snapshot, args.integrator)
    else:
        sim = build_default_simulation(args.integrator)
    if args.dt is not None:
        sim.dt = args.dt

    maneuver_service = attach_rebound(args, sim)
    trajectory_schedule = TrajectorySchedule(float(sim.t))
    with ExitStack() as resources:
        resources.callback(maneuver_service.close)
        sink = resources.enter_context(make_sink(args))
        jolt = resources.enter_context(JoltOutput(args, float(sim.t))) if args.jolt_port else None
        control = StreamControl(args, maneuver_service, sink, name="rebound_to_jolt",
                                start=float(sim.t), end=args.t_end)
        resources.callback(control.server.close)
        timing, pacer = control.timing, control.pacer
        control.start(lambda: create_packet(sim, args), lambda: snapshot_packet(sim, args))

        def seek_to(seek: RuntimeSeek) -> dict:
            nonlocal trajectory_schedule
            if seek.target_time > float(sim.t) + 1.0e-12:
                if args._maneuver_flight is not None:
                    args._maneuver_flight.advance(seek.target_time)
                else:
                    sim.integrate(seek.target_time)
                if jolt is not None:
                    jolt.seek(sim)
            trajectory_schedule = TrajectorySchedule(float(sim.t))
            return snapshot_packet(sim, args)

        def add_body(command: dict) -> bool:
            if not apply_add_body_command(sim, args, command):
                return False
            refresh_rebound(args, sim)
            if jolt is not None:
                jolt.topology(sim, args)
            return True

        def on_maneuver() -> None:
            if jolt is not None:
                jolt.snapshot(sim)
            sink.write(snapshot_packet(sim, args))

        if jolt is not None:
            jolt.topology(sim, args)
        control.status.write_topology(create_packet(sim, args))
        control.status.publish()
        sink.write(snapshot_packet(sim, args))
        future = FutureSchedule(args, sink, FutureTrailWorker, lambda worker, now: worker.request(sim, args))
        resources.callback(future.close)
        future.reset(float(sim.t))
        lag_warning_count = 0

        def process_commands() -> None:
            changes = control.drain(
                float(sim.t), seek_to=seek_to, add_body=add_body, on_maneuver=on_maneuver,
                set_visual=lambda command: apply_set_visual_command(sim, args, command),
            )
            if changes.topology:
                control.status.write_topology(create_packet(sim, args))
                sink.write(snapshot_packet(sim, args))
            if changes.seek or changes.prediction or changes.maneuver or changes.topology:
                future.reset(float(sim.t))
            elif changes.timing:
                future.retime(float(sim.t))

        sampler = None
        sampler_revision = None
        while float(sim.t) + 1.0e-12 < args.t_end:
            timing.activity.clear()
            process_commands()
            timing_snapshot = timing.snapshot()
            if timing_snapshot.paused:
                future.publish()
                pacer.reset(float(sim.t), timing_snapshot)
                maneuver_service.wait_paused()
                continue

            flight = args._maneuver_flight
            dense_display = flight is not None and flight.native is not None
            emit_snapshot = not dense_display
            if dense_display:
                from the_orbit_game.maneuvers.native import NativeSampler
                trajectory_schedule.configure_output(float(sim.t), timing_snapshot)
                target_t = trajectory_schedule.boundary(float(sim.t), timing_snapshot, args.t_end, realtime=args.realtime)
                if sampler is None or sampler.flight is not flight or sampler_revision != args._metadata_revision:
                    sampler = NativeSampler(flight, [particle_name(i, p, args) for i, p in enumerate(sim.particles)])
                    sampler.meters = 1.0  # Stream coordinates remain in source units.
                    sampler_revision = args._metadata_revision

                def emit(t, rows, authority, *, sample_kind, step_hash, event=None):
                    header = sample_header(maneuver_service, sampler, rows, t, authority,
                                           sample_kind, step_hash, event, args.position_scale)
                    header.update(energy_sample(sim, args))
                    if args.realtime:
                        pacer.wait(t, timing)
                    if getattr(sink, "kinematics", False) and event is None:
                        visible = rows if args.include_static_source else rows[1:]
                        sink.write_kinematics(visible, args.position_scale, args._metadata_revision, header)
                        return
                    sink.write(snapshot_packet(sim, args, rows=rows, header=header))

                publish_trajectory(flight, target_t, trajectory_schedule, sampler, emit,
                                   single_window=args.realtime,
                                   on_window=jolt.accepted_window if jolt is not None else None)
            else:
                if jolt is not None:
                    trajectory_schedule.configure_output(float(sim.t), timing_snapshot)
                    target_t = min(jolt.next_time, args.t_end)
                else:
                    target_t = min(float(sim.t) + timing_snapshot.dt_out, args.t_end)
                if flight is not None:
                    flight.advance(target_t)
                else:
                    sim.integrate(target_t)
                if jolt is not None:
                    jolt.endpoint(sim)
                    emit_snapshot = trajectory_schedule.display_due(float(sim.t)) or target_t == args.t_end
            control.status.publish()
            if emit_snapshot:
                write_current_snapshot(sim, args, sink)
            process_commands()
            future.publish(float(sim.t))

            # 实时模式：根据 time_scale 计算应消耗的墙钟时间，必要时 sleep
            if args.realtime:
                lag = pacer.wait(float(sim.t), timing)
                if lag_warning_count < 5 and lag > 1.0:
                    print(
                        f"[rebound_to_jolt] realtime lag {lag:.2f}s; "
                        "integration/output is slower than requested time-scale",
                        file=sys.stderr,
                    )
                    lag_warning_count += 1
        control.flush_statuses()
        future.publish(wait=True)
        # 仿真结束标记
        if jolt is not None:
            jolt.finish(sim)
        sink.write({"type": "end", "schema": SCHEMA, "time": float(sim.t)})

# ---------------- 命令行参数解析 ----------------

def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    """解析命令行参数，返回 argparse.Namespace 对象。"""
    parser = argparse.ArgumentParser(
        description="Stream REBOUND particles as kinematic body transforms for a Jolt receiver."
    )
    add_rebound_options(parser)
    add_output_options(parser, DEFAULT_OUTPUT, default_radius=0.02)
    add_telemetry_options(parser, future_every=60.0)
    parser.add_argument("--include-static-source", action="store_true", help="Include particle zero in telemetry.")
    parser.add_argument("--jolt-port", type=int, default=0, help="Loopback port for physical samples; 0 disables.")
    parser.add_argument("--jolt-dt", type=float, default=0.1, help="Collision sampling interval in simulation time.")
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    run(parse_args(argv))
    return 0

# ---------------- 入口点 ----------------

if __name__ == "__main__":
    raise SystemExit(main())
