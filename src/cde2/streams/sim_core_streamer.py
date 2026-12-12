"""Stream a native orbital constellation to a loopback Web Dashboard."""
from __future__ import annotations

import argparse
from contextlib import ExitStack
import math
from pathlib import Path
import time

from cde2.runtime.delivery import TCPSink
from cde2.runtime.ipc_channel import BoundaryControlServer
from cde2.maneuvers.model import Units
from cde2.runtime.time_basis import time_basis_from_metadata
from cde2.runtime.timing import RuntimeTimingState
from cde2.sim_core import GravitySourceDesc, RailGravitySource, SimConfig, SimCoreWorld, SpawnDesc, WebDisplayBridge
from cde2.sim_core.session import SimCoreSession
from cde2.streams.rail_gravity import G_BY_DISTANCE_UNIT
from cde2.streams.rail_table import read_rail_header


def constellation(world, count, mu, center):
    """SI circular shells translated by the Earth's current position and velocity."""
    flagship = None
    for i in range(count):
        shell, member = divmod(i, 100)
        radius = 7_000_000. + 15_000. * shell
        angle = math.tau * (member / 100 + shell / 161.803398875)
        inclination = (shell % 12) * math.pi / 24
        c, s = math.cos(angle), math.sin(angle)
        ci, si = math.cos(inclination), math.sin(inclination)
        speed = math.sqrt(mu / radius)
        p = (center[0]+radius*c, center[1]+radius*s*ci, center[2]+radius*s*si)
        v = (center[3]-speed*s, center[4]+speed*c*ci, center[5]+speed*c*si)
        eid = world.spawn(SpawnDesc(p, v, bounding_radius_m=5.,
                                   fuel_mass_kg=250., max_thrust_n=200., faction_id=shell % 8))
        if flagship is None:
            flagship = eid
    return flagship


def load_rail(world, path):
    # Pin the file descriptor across header parsing and native mmap. Atomic
    # Rail adoption cannot mix a previous catalog with the replacement's rows.
    with Path(path).open("rb") as stream:
        header, _ = read_rail_header(stream)
        units = Units.from_metadata(header)
        gravity = []
        metadata = {}
        for i, row in enumerate(header["bodies"]):
            bid = str(row.get("body_id", f"rail_{i}"))
            if bid in metadata:
                raise ValueError(f"Duplicate Rail body ID {bid}")
            mass = float(row.get("mass_kg", row.get("mass", 0)))
            mu = float(row.get("gm_m3_s2", row.get("gm", G_BY_DISTANCE_UNIT["m"] * mass)))
            radius = float(row.get("radius", 0))*units.meters_per_unit
            gravity.append((bid, RailGravitySource(i, mu, radius)))
            metadata[bid] = row
        if len(gravity) != header["body_count"]:
            raise ValueError("Rail body catalog count mismatch")
        start = float(header.get("t_start_seconds", 0))
        if start > world.time_s:
            world.step(start-world.time_s)
        world.set_rail_gravity(f"/proc/self/fd/{stream.fileno()}", [s for _, s in gravity], meters_per_unit=0.)
        end = float(header.get("t_end_seconds", header.get("duration_seconds",
                    (header["frame_count"]-1)*header["sample_dt_seconds"])))
        return gravity, metadata, header, end


def run(args):
    timing = RuntimeTimingState(time_scale=args.time_scale, output_fps=args.output_fps)
    with ExitStack() as resources:
        config = SimConfig(worker_threads=args.workers, initial_capacity=max(1, args.entities),
                           integrator_kind=1 if args.rails else 0, rel_tol=1e-12 if args.rails else 1e-9)
        world = resources.enter_context(SimCoreWorld(config))
        if args.rails:
            gravity, metadata, header, rail_end = load_rail(world, args.rails)
        else:
            earth = GravitySourceDesc((0., 0., 0.), 3.986004418e14, 6_371_000.)
            world.set_analytic_gravity([earth])
            gravity, metadata, header, rail_end = [("earth", earth)], {}, {}, math.inf
        end = min(args.t_end or math.inf, rail_end)
        if end <= world.time_s:
            raise ValueError("End time must follow the start of Rail coverage")
        if len(gravity) > args.display_limit:
            raise ValueError("Display limit must accommodate all Rail bodies")
        flagship = None
        if args.entities:
            earth = next(((i, src) for i, (bid, src) in enumerate(gravity) if bid.casefold() == "earth"
                          or str(metadata.get(bid, {}).get("display_name", "")).casefold() == "earth"), None)
            if earth is None or earth[1].mu_m3_s2 <= 0:
                raise ValueError("A massive Earth is required for the initial constellation")
            center = world.sample_gravity_body(getattr(earth[1], "rail_body_index", earth[0]), [world.time_s])[0]
            flagship = constellation(world, args.entities, earth[1].mu_m3_s2, center)
        bridge = WebDisplayBridge(world, gravity_sources=gravity, max_display_entities=args.display_limit-len(gravity),
                                  position_scale=args.position_scale, gravity_metadata=metadata)
        bridge.flagship = flagship
        session = SimCoreSession(bridge, timing, coverage_end=rail_end)
        bridge.sampling_kind = "sim-core-dop853-v1" if args.rails else "sim-core-dopri54-v1"
        resources.callback(session.close)
        basis = time_basis_from_metadata(header, override_epoch=args.epoch_utcgregorian)

        def packets(baseline=False):
            output = session.snapshot(baseline=baseline)
            if basis and isinstance(output[0], dict):
                output[0] = {**output[0], "time_basis": basis}
            if args.control_port and isinstance(output[0], dict):
                output[0] = {**output[0], "control_endpoint": [args.control_host, args.control_port]}
            return output

        control = (resources.enter_context(BoundaryControlServer(args.control_host, args.control_port, timing.activity))
                   if args.control_port else None)
        sink = resources.enter_context(TCPSink(args.host, args.port, display=True, connect_async=True, frame_credit=True))
        sink.activity = timing.activity
        sink.set_baseline(lambda: packets(True))
        print(f"[sim_core] {args.entities} spacecraft, {args.display_limit} display rows, "
              f"{world.worker_threads} native workers", flush=True)
        next_step = next_display = time.monotonic()
        version = -1

        def handle(command, *, reverse=False):
            reply = session.handle(command)
            immediate = (reply.get("ok") and command.get("command") == "add_body" or
                         reply["type"] == "runtime_timing" and reply.get("paused"))
            if immediate and session.dirty_display:
                for packet in packets():
                    sink.write(packet)
            if reverse or reply["type"] in ("runtime_timing", "body_visuals"):
                sink.write(reply)
            return reply

        while world.time_s < end:
            timing.activity.clear()
            if control:
                control.drain(handle)
            for command in sink.pop_commands():
                handle(command, reverse=True)
            clock = timing.snapshot()
            now = time.monotonic()
            if version != clock.version:
                next_step = next_display = now
                version = clock.version
            if session.dirty_display or (not clock.paused and now >= next_display):
                for packet in packets():
                    sink.write(packet)
                next_display = now + 1 / clock.output_fps
            future = session.future_frame()
            if future is not None:
                sink.write(future)
            status = session.changed_status()
            if status is not None:
                sink.write(status)
            if clock.paused:
                timing.activity.wait(.25)
                continue
            if args.realtime and now < next_step:
                timing.activity.wait(max(0, min(next_step, next_display) - now))
                continue
            dt = args.dt
            if args.realtime and clock.time_scale > 1 and args.entities + len(bridge.pinned) <= 64:
                dt = min(max(dt, clock.time_scale/clock.output_fps), 60.)
            dt = min(dt, end-world.time_s)
            events = session.step(dt)
            if events:
                sink.write(events)
            next_step += dt / clock.time_scale
        for packet in packets():
            sink.write(packet)
        sink.write({"type": "end", "time": world.time_s})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    loopback = ("127.0.0.1", "localhost", "::1")
    parser.add_argument("--host", choices=loopback, default="127.0.0.1")
    parser.add_argument("--port", type=int, default=7777)
    parser.add_argument("--control-host", choices=loopback, default="127.0.0.1")
    parser.add_argument("--control-port", type=int, default=0)
    parser.add_argument("--entities", type=int, default=10_000)
    parser.add_argument("--rails", type=Path, help="Standard Rail gravity and body catalog")
    parser.add_argument("--display-limit", type=int, default=512)
    parser.add_argument("--workers", type=int, default=0)
    parser.add_argument("--dt", type=float, default=.1)
    parser.add_argument("--t-end", type=float, default=0.)
    parser.add_argument("--position-scale", type=float, default=1.)
    parser.add_argument("--time-scale", type=float, default=1.)
    parser.add_argument("--output-fps", type=float, default=30.)
    parser.add_argument("--epoch-utcgregorian", default="")
    parser.add_argument("--realtime", action="store_true")
    args = parser.parse_args()
    if (not 0 < args.port <= 65535 or not 0 <= args.control_port <= 65535 or args.entities < (0 if args.rails else 1)
            or not 2 <= args.display_limit <= 1024 or args.workers < 0 or args.t_end < 0
            or not math.isfinite(args.t_end) or not .001 <= args.output_fps <= 240
            or not all(math.isfinite(x) and x > 0 for x in (args.dt, args.time_scale, args.position_scale))):
        parser.error("Invalid port, population, display limit, or timing parameters")
    try:
        run(args)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
