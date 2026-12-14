r"""Compare installed solar and stress flight ticks in a managed WSL diagnostic.

Run from the Windows source root with the verified WSL payload directory in
$installation and an external report directory in $output.

    $benchArgs = @('exec', '--', 'python', 'tools/benchmarks/flight_stress.py',
                   '--installation', $installation, '--output', $output)
    .\tools\wsl\run.ps1 -DevArguments $benchArgs
"""
from __future__ import annotations

import argparse
import asyncio
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path, PureWindowsPath
import platform
import statistics
import subprocess
import sys
import tempfile
import time


def directory(value: str) -> Path:
    if PureWindowsPath(value).is_absolute():
        value = subprocess.check_output(["wslpath", "-a", value], text=True).strip()
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise argparse.ArgumentTypeError("Use an absolute Windows or Linux directory")
    return path.resolve()


def configure(app: Path, scratch: Path):
    manifest = json.loads((app / "runtime-manifest.json").read_text(encoding="utf-8"))
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(app / "python"))
    os.environ.update(THE_ORBIT_GAME_APP_ROOT=str(app), THE_ORBIT_GAME_EXAMPLES_ROOT=str(app / "examples"),
                      THE_ORBIT_GAME_FLIGHT_BACKEND="native", THE_ORBIT_GAME_DATA_ROOT=str(scratch / "data"),
                      THE_ORBIT_GAME_STATE_ROOT=str(scratch / "state"), THE_ORBIT_GAME_TEMP_ROOT=str(scratch / "temp"),
                      THE_ORBIT_GAME_JOLT_EXECUTABLE=str(app / manifest["entrypoints"]["jolt"]),
                      THE_ORBIT_GAME_FLIGHT_CORE=str(app / manifest["entrypoints"]["flightCore"]))
    import rebound
    from the_orbit_game.game import flight_session, flight_world
    for module in (flight_world, flight_session, rebound):
        if not Path(module.__file__).resolve().is_relative_to(app):
            raise RuntimeError(f"{module.__name__} did not load from the selected installation")
    if flight_world.REALTIME_HZ != 20:
        raise RuntimeError("The benchmark expects 50 ms runtime ticks")
    return {key: manifest[key] for key in ("config", "runtimeDigest", "runtimeInputDigest", "sourceDigest")}


def summary(values):
    """Nearest-rank percentiles, including for small diagnostic runs."""
    ordered = sorted(values)
    result = {f"p{q}": ordered[math.ceil(q*len(ordered)/100)-1] for q in (50, 95, 99)}
    return dict(result, max=ordered[-1], mean=statistics.fmean(ordered))


def timed(action, *args):
    start = time.perf_counter_ns()
    value = action(*args)
    return value, (time.perf_counter_ns()-start)/1e6


def schedule_burn(world, mode):
    """Disposable benchmark world only. Both modes use the same native scheduler."""
    from the_orbit_game.maneuvers.model import SCHEMA, parse_plan
    spec = world.scene["benchmark"]["burn"]
    thrusts = {}
    for i, key in enumerate(world.flight.crafts):
        ship = world.bodies[key]
        force = spec["thrust_n"] if mode=="shared" else 11000.+2.*i
        thrusts[key] = force
        segment = dict(id=spec["id"], kind="burn", start_s=spec["at_s"], duration_s=spec["duration_s"],
                       isp_s=ship["isp_s"], thrust_curve=[dict(t_s=t, thrust_n=force)
                                                         for t in (0., spec["duration_s"])],
                       direction=dict(mode="frame", frame="RTN", reference_body_id=ship["primary"], vector=[0,1,0]))
        world.flight.schedule(parse_plan(dict(schema=SCHEMA, body_id=key, id="stress",
                              scene_frame=world.axes, segments=[segment])), 0.)
    return thrusts


def verify_burn(world, header, thrusts):
    from the_orbit_game.maneuvers.model import G0
    spec = world.scene["benchmark"]["burn"]
    centers = {slot: group["com_body_m"] for group in header["com_updates"] for slot in group["slots"]}
    if len(centers)!=len(thrusts) or header["attitudes"]:
        raise RuntimeError("Missing incremental COM samples or redundant poses")
    balances = []
    for key, thrust in thrusts.items():
        ship = world.bodies[key]
        fuel = 8000.-(world.time_s-spec["at_s"])*thrust/(G0*ship["isp_s"])
        if not 4000. < fuel < 8000.:
            raise RuntimeError("Expected the forward ferry tank to be in use")
        # Independent ferry-twin oracle. Aft stays full at +5 m and the
        # dry hull and remaining forward tank are centred at -1 m.
        z = (20000.-fuel)/(4000.+fuel)
        if (abs(header["fuel"][key]-fuel)>1.e-8 or
                math.dist(centers[ship["index"]], (0.,0.,z))>1.e-11):
            raise RuntimeError(f"Incorrect balance or centre for {key}")
        balances.append((key, header["fuel"][key], centers[ship["index"]]))
    return hashlib.sha256(json.dumps(balances, allow_nan=False).encode()).hexdigest()


async def measure(scene, ships, args, scratch):
    from the_orbit_game.game.flight_session import FlightSession
    from the_orbit_game.game.flight_world import FlightWorld, REALTIME_HZ
    from the_orbit_game.runtime.state_frame import KinematicFrame

    def start():
        if not args.detailed_ships:
            return FlightWorld(scene)
        from the_orbit_game.game.flight_levels import scene_index
        level = next(row for row in scene_index() if row["id"] == scene)
        # Keep both A1 ships, all original phases, the IAS15 differential and
        # the same Jolt participants. Only ordinary ship hardware changes.
        level.update(ship_type="ferry-twin", ship_types={"SC-01":"flight", "SC-02":"flight"} if "pair" in level else {})
        return FlightWorld(scene, scenes=[level])

    world, world_ms = timed(start)
    try:
        session, session_ms = timed(FlightSession, world, scratch / scene)
    except BaseException:
        world.close()
        raise
    try:
        dt = 1/REALTIME_HZ
        if len(world.flight.crafts) != ships or world.flight.sim.N != ships:
            raise RuntimeError(f"Unexpected {scene} spacecraft count")
        if (args.warmup+args.steps)*dt >= world.end_s:
            raise ValueError("Requested steps exceed the flight ephemeris")
        count = len(world.bodies)
        warmup = args.warmup
        if args.ship_burn:
            burn = world.scene["benchmark"]["burn"]
            warmup += math.ceil(burn["at_s"]*REALTIME_HZ)
            if (warmup+args.steps)*dt >= burn["at_s"]+burn["duration_s"]:
                raise ValueError("Measurement must end before cutoff")
            thrusts = schedule_burn(world, args.ship_burn)
        if args.detailed_ships:
            session.handle(dict(type="command", command="flight.roles", request_id="pilot",
                                stream_instance_id=world.session_id, pilot="SC-37", target_id=""))
        first, first_ms = timed(session.frame)
        first_state = KinematicFrame.read(first, 1, count)
        if first_state.header["t"] != 0. or first_state.header.get("metadata_delta"):
            raise RuntimeError("Expected initial full state at t=0")
        world.paused = False
        samples = []
        for n in range(warmup+args.steps):
            if n == 0 or n == warmup:
                # Reset pacing after warmup without resetting physical time.
                deadline = time.perf_counter()
            if not args.unpaced:
                delay = deadline-time.perf_counter()
                if delay > 0:
                    time.sleep(delay)
            deadline += dt
            start = time.perf_counter_ns()
            world.step(dt)
            step_ms = (time.perf_counter_ns()-start)/1e6
            session.elapsed_ms = step_ms
            frame, frame_ms = timed(session.frame)
            elapsed_ms = (time.perf_counter_ns()-start)/1e6
            if (world.time_s != (n+1)/REALTIME_HZ or world.stopped or world.events
                    or (not args.ship_burn and world.flight.executions)):
                raise RuntimeError(f"{scene} interrupted at t={world.time_s}, events={world.events[:1]}")
            if n >= warmup:
                if args.ship_burn and len(world.flight._forces)!=ships:
                    raise RuntimeError("Not all ships are burning")
                samples.append(dict(time_s=world.time_s, step_ms=step_ms, frame_ms=frame_ms,
                                    tick_ms=elapsed_ms, frame_bytes=len(frame)))
        final = KinematicFrame.read(frame, 1, count)
        balance_digest = None
        if args.ship_burn:
            balance_digest = verify_burn(world, final.header, thrusts)
        elif args.detailed_ships:
            perf = final.header["pilot_performance"]
            if (perf["ship_type"] != "ferry-twin" or perf["tank_mass_kg"] != {"fore":4000., "aft":4000.}
                    or len(world._shapes[1].mounts) != ships-2
                    or world.scene["fleet"] and (final.header["attitudes"] or final.header["fuel"])):
                raise RuntimeError("Detailed ship readout or sparse coast metadata mismatch")
        if (final.header["t"] != world.time_s or final.header["frame_sequence"] != world.frame
                or not (final.rows != first_state.rows).any()):
            raise RuntimeError(f"Invalid or stationary {scene} output")
        # Snapshot probes are deliberately outside the paced loop. Repeating
        # this extra work at 20 Hz would change allocation and GC pressure.
        world.paused = True
        world.service.snapshot()
        snapshot_ms = []
        for _ in range(args.steps):
            snapshot, elapsed = timed(world.service.snapshot)
            if snapshot["time_s"] != world.time_s or len(snapshot["crafts"]) != ships:
                raise RuntimeError("Snapshot changed the epoch or lost participants")
            snapshot_ms.append(elapsed)
            del snapshot
        metrics = {key: summary([row[key] for row in samples])
                   for key in ("step_ms", "frame_ms", "tick_ms", "frame_bytes")}
        metrics["snapshot_ms"] = summary(snapshot_ms)
        return dict(scene=scene, ships=ships, bodies=count, seed=world.scene["seed"],
                    detailed_ships=len(world._shapes[1].mounts) if args.detailed_ships else 0, pilot=session.pilot,
                    ship_burn=args.ship_burn, fuel_com_sha256=balance_digest,
                    final_state_sha256=hashlib.sha256(final.rows.tobytes()).hexdigest(),
                    epoch=world.epoch, rail_sha256=world.scene["sha256"],
                    start_s=warmup/REALTIME_HZ, end_s=world.time_s,
                    world_init_ms=world_ms, session_init_ms=session_ms,
                    first_frame_ms=first_ms, first_frame_bytes=len(first),
                    final_metadata_delta=bool(final.header.get("metadata_delta")),
                    tick_over_50_ms=sum(row["tick_ms"] > dt*1000 for row in samples),
                    metrics=metrics, samples=samples, snapshot_samples_ms=snapshot_ms)
    finally:
        await session.close()


async def run(args):
    protected = [args.installation, Path(__file__).resolve().parents[2]]
    if source := os.environ.get("THE_ORBIT_GAME_SOURCE_ROOT"):
        protected.append(directory(source))
    if any(args.output.is_relative_to(root) for root in protected):
        raise ValueError("Choose a report directory outside the installation and source")
    args.output.mkdir(parents=True, exist_ok=True)
    report = dict(schema="the_orbit_game.flight-stress.v1", started_utc=datetime.now(timezone.utc).isoformat(),
                  installation=str(args.installation), python=platform.python_version(), platform=platform.platform(),
                  warmup_steps=args.warmup, steps=args.steps, step_s=.05, paced=not args.unpaced,
                  clock="perf_counter_ns", percentiles="nearest rank",
                  scope=(f"1000 ferry-twin burns ({args.ship_burn}), SC-37 piloted. " if args.ship_burn
                         else "Detailed non-docking fleet, SC-37 piloted. " if args.detailed_ships
                         else "Unmodified scenes, no maneuvers or roles. ") +
                        "Each tick measures FlightWorld.step "
                        "with IAS15 and Jolt, then FlightSession.frame including KIN1 encoding. "
                        "Init and initial full frame measured once per case in the same process. "
                        "Snapshot probes repeat at the final epoch after one untimed call. "
                        "Excludes forecast, network, rendering, sleep and client acknowledgments.",
                  cases=[])
    with tempfile.TemporaryDirectory(prefix="the-orbit-game-flight-stress-") as tmp:
        scratch = Path(tmp)
        report["identity"] = configure(args.installation, scratch)
        cases = (("stress-burn", 1000),) if args.ship_burn else (("solar", 100), ("stress", 2000))
        for scene, ships in cases:
            case = await measure(scene, ships, args, scratch)
            report["cases"].append(case)
            metrics = case["metrics"]
            times = "/".join(f"{metrics['step_ms'][q]:.3f}" for q in ("p50", "p95", "p99", "max"))
            print(f"{scene} ({ships}) init {case['world_init_ms']:.1f} ms, "
                  f"step p50/p95/p99/max {times} ms, frame p50 {metrics['frame_ms']['p50']:.3f} ms "
                  f"({metrics['frame_bytes']['p50']} B), snapshot p50 {metrics['snapshot_ms']['p50']:.3f} ms, "
                  f"step+frame >50 ms {case['tick_over_50_ms']}/{args.steps}", flush=True)
    target = args.output / "flight_stress.json"
    with target.open("x", encoding="utf-8") as file:
        json.dump(report, file, indent=2, allow_nan=False, ensure_ascii=False)
        file.write("\n")
    print(target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Diagnose installed flight server costs without rendering")
    parser.add_argument("--installation", required=True, type=directory, help="Verified WSL payload root")
    parser.add_argument("--output", required=True, type=directory, help="External report directory")
    parser.add_argument("--steps", type=int, default=120, help="Measured steps per scene")
    parser.add_argument("--warmup", type=int, default=20, help="Unmeasured steps per scene")
    parser.add_argument("--unpaced", action="store_true", help="Advance 50 ms ticks without real-time pacing")
    parser.add_argument("--detailed-ships", action="store_true",
                        help="Use ferry-twin on every non-docking ship and sample the pilot each frame")
    parser.add_argument("--ship-burn", choices=("shared", "independent"),
                        help="Run the 1000-ship ferry burn. Warmup starts at ignition.")
    args = parser.parse_args()
    if args.ship_burn:
        args.detailed_ships = True
    if args.steps < 1 or args.warmup < 0:
        parser.error("--steps must be positive and --warmup nonnegative")
    asyncio.run(run(args))
