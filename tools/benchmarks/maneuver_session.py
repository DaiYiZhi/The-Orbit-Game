"""Compare two installed Release payloads with identical seeded maneuver jobs.

Invoke via managed WSL exec. Report files are exclusive, outside both installs.
The live Fleet microbenchmark includes IAS15 and ledger updates. The Flight
case additionally measures Jolt and KIN1. No browser times are inferred here.
"""
from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import math
import os
from pathlib import Path
import resource
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import closing

from flight_stress import configure, directory


def burn(flight, body, duration=300.):
    from the_orbit_game.maneuvers.model import parse_plan
    return parse_plan(dict(schema="the_orbit_game.maneuver-plan.v1", id="fleet", body_id=body, revision=1,
        scene_frame=flight.units.frame, segments=[dict(id="engine", kind="burn", start_s=0., duration_s=duration,
        isp_s=1200., thrust_curve=[dict(t_s=0., thrust_n=5.), dict(t_s=duration, thrust_n=10.)],
        direction=dict(mode="vector", vector=[.1, 1., .2]))]))


def stats(samples):
    return dict(median=statistics.median(samples), p95=sorted(samples)[math.ceil(.95*len(samples))-1],
                over_50=sum(x > 50. for x in samples), n=len(samples), samples_ms=samples)


def measure(action, n):
    values = []
    for _ in range(n+4):
        start = time.perf_counter_ns()
        action()
        values.append((time.perf_counter_ns()-start)*1.e-6)
    return dict(cold_ms=values[0], warmup_ms=values[1:4], **stats(values[4:]))


def fleet(scratch, size, percent, n, *, algorithm="single", lanes=1, sources=7):
    import rebound
    from maneuver_preview import scene
    from the_orbit_game.maneuvers.native import NativeSampler, SealedTrajectory
    from the_orbit_game.maneuvers.groups import enable
    flight, _, table = scene(scratch, sources)
    with closing(table):
        # The reusable preview fixture constructs a force-free simulation
        # before binding its Rail. Match RailDrivenReboundRuntime from t=0.
        flight.sim.ri_ias15.adaptive_mode = rebound.Simulation().ri_ias15.adaptive_mode
        flight.sim.rand_seed = 17
        for i in range(1, size):
            radius = 7.e6+i*500.
            flight.sim.add(m=0., x=radius, vy=math.sqrt(6.6743e-11*5.972168e24/radius))
            flight.register(f"ship-{i}", i)
        if algorithm == "packed":
            enable(flight, "rail-packed-v2", workers=lanes)
        if algorithm == "force":
            flight.native.force_lanes(lanes)
        active = math.ceil(size*percent/100)
        for key in list(flight.crafts)[:active]:
            flight.schedule(burn(flight, key), 0.)
        admission = time.perf_counter()
        flight.advance(0.)
        admit_ms = (time.perf_counter()-admission)*1000
        calls = getattr(flight.native, "session_calls", None)
        def advance_tick():
            target = float(flight.sim.t)+.05
            while flight.sim.t < target:
                start = float(flight.sim.t)
                flight.advance_to_boundary(target)
                if flight.sim.t <= start:
                    raise RuntimeError(("No accepted progress", size, active, start, target, flight.sim.dt))
        tick = measure(advance_tick, n)
        if len(flight._forces) != active or abs(flight.sim.t-.05*(n+4)) >= 1.e-8:
            raise RuntimeError((size, active, len(flight._forces), flight.sim.t, flight.events[:1]))
        sampler = NativeSampler(flight, flight.crafts)
        state_hash = hashlib.sha256(sampler.sample().tobytes()).hexdigest()
        if calls is not None:
            calls = flight.native.session_calls-calls
        result = dict(algorithm=algorithm, lanes=lanes, ships=size, active=active, visible=size, sources=sources,
            rail=table.descriptor.to_dict()["sha256"], admission_ms=admit_ms, session_calls=calls,
            adaptive_mode=flight.sim.ri_ias15.adaptive_mode,
            tick=tick, state_hash=state_hash, fuel=sum(c.fuel_mass_kg for c in flight.crafts.values()))
        if algorithm == "read":
            import numpy as np
            grid = np.linspace(flight.sim.t-.049, flight.sim.t, min(512, 262144//size))
            with closing(SealedTrajectory(sampler)) as window:
                result["read"] = measure(lambda: window.sample(grid, workers=lanes), n)
                result["sample_hash"] = hashlib.sha256(window.sample(grid, workers=lanes)[0].tobytes()).hexdigest()
        return result


async def local(scratch, n):
    from the_orbit_game.game.flight_session import FlightSession
    from the_orbit_game.game.flight_world import FlightWorld
    world = FlightWorld("stress")
    session = FlightSession(world, scratch/"stress")
    try:
        world.paused = False
        for body in world.flight.crafts:
            world.flight.schedule(burn(world.flight, body), 0.)
        world.flight.advance(0.)
        session.frame()
        rows = []
        world.window_timings = []
        for i in range(n+4):
            t = time.perf_counter_ns()
            world.step(.05)
            step = time.perf_counter_ns()
            frame = session.frame()
            end = time.perf_counter_ns()
            assert not world.stopped and world.time_s == (i+1)/20 and len(world.flight._forces) == 2000
            rows.append(((step-t)*1.e-6, (end-step)*1.e-6, (end-t)*1.e-6, len(frame)))
        return dict(ships=2000, active=2000, visible=2000, seed=world.scene["seed"], rail=world.scene["sha256"],
            tick=stats([row[2] for row in rows[4:]]), warmup=rows[:4], samples=rows[4:],
            checkpoint_advance_sample_contact_ms=world.window_timings,
            state_hash=hashlib.sha256(world.state_rows().tobytes()).hexdigest())
    finally:
        await session.close()


def service_jobs(scratch, n):
    from maneuver_preview import scene, plan
    from the_orbit_game.maneuvers.delivery import SCHEMA
    from the_orbit_game.maneuvers.service import ManeuverService
    flight, snapshot, table = scene(scratch, 7)
    service = ManeuverService(lambda: flight, snapshot=snapshot, end_time=20000.)
    protocol = service.capabilities()["maneuver_capabilities"].get("progress_protocol", SCHEMA)
    try:
        rows = {}
        for purpose in ("interactive", "confirm"):
            results = []
            # A separate attribution pass keeps instrumentation (including
            # diagnostic interval retention) outside the latency distribution.
            for i in range(n+5):
                draft = plan(False)
                draft["segments"][0]["delta_v_m_s"] += i*.01
                request = dict(command="maneuver.preview", request_id=f"{purpose}-{i}", stream_instance_id=service.instance_id,
                    body_id="ship", plan=draft, horizon_s=3600., effective_time_s=0., purpose=purpose,
                    selected_node_id="node-0", samples=8192, reference_body_id="earth", progress_protocol=protocol,
                    _diagnostics=i == n+4)
                t = time.perf_counter_ns()
                ack = service.handle(request, 0.)
                if not ack.get("queued"):
                    raise RuntimeError(ack)
                first = final = None
                while not final:
                    for packet in service.poll():
                        if packet.get("request_id") != request["request_id"]:
                            continue
                        if not packet.get("ok"):
                            raise RuntimeError(packet)
                        elapsed = (time.perf_counter_ns()-t)*1.e-6
                        if packet.get("progress"):
                            if first is None and len(packet["preview"]["times_s"]) > 1:
                                first = elapsed
                        else:
                            final = packet
                    if time.perf_counter_ns()-t > 31.e9:
                        raise TimeoutError(request["request_id"])
                    if not final:
                        time.sleep(.0005)
                assert first and final["preview"]["complete"]
                assert bool(final.get("preview_token")) == (purpose == "confirm")
                info = final["preview"]
                results.append(dict(first_ms=first, complete_ms=elapsed, points=final["trajectory"]["total_points"],
                    ipc_bytes=info.get("ipc_bytes"), timings=info.get("timings_ms"), diagnostics=info.get("diagnostics")))
            diagnostic = results.pop()
            rows[purpose] = dict(protocol=protocol, diagnostic=diagnostic, first=stats([r["first_ms"] for r in results[4:]]),
                                 complete=stats([r["complete_ms"] for r in results[4:]]), rows=results)
        return rows
    finally:
        service.close(wait=True)
        table.close()


def predictions(scratch, n):
    """Frozen P0 grid, wider views and exact reference costs. Excludes IPC."""
    from orbital_p0 import PROFILE, fixture
    from orbital_p1 import physical_digest
    from the_orbit_game.maneuvers.preview import calculate
    result = {}
    for spec in json.loads(PROFILE.read_text())["cases"]:
        _, snapshot = fixture(scratch, spec)
        request = dict(command="maneuver.preview", purpose="confirm", samples=spec["samples"],
                       horizon_s=spec["horizon_s"], required_body_ids=["ship", "earth"])
        elapsed = measure(lambda: calculate(snapshot, request), n)
        completed = calculate(snapshot, {**request, "_diagnostics": True})
        assert completed["complete"] and len(completed["times_s"]) == spec["samples"]
        result[spec["id"]] = dict(tick=elapsed, state_hash=physical_digest(completed),
            diagnostics=completed["diagnostics"]["native"], sources=spec["sources"], ships=spec["crafts"])

    for ships in (1, 16, 128):
        for sources in (0, 7, 32):
            _, snapshot = fixture(scratch, dict(crafts=ships, sources=sources))
            ids = list(dict.fromkeys(["ship", "earth", *snapshot["render_indices"]]))
            for samples in (64, 256, 1024, 8192):
                request = dict(command="maneuver.preview", purpose="confirm", samples=samples,
                               horizon_s=3600., required_body_ids=["ship", "earth"])
                visible = ids[:262144//samples]
                if len(visible) < len(ids):
                    try:
                        calculate(snapshot, request, array_output=True)
                    except ValueError as exc:
                        assert getattr(exc, "code", None) == "preview_too_large"
                    else:
                        raise RuntimeError("An oversized trajectory was accepted")
                projected = {**snapshot, "render_indices": dict.fromkeys(visible)}
                elapsed = measure(lambda: calculate(projected, request, array_output=True), n)
                value = calculate(projected, request, array_output=True)
                rows = value["_trajectory"][2]
                assert rows.shape == (samples, len(visible), 6) and value["complete"]
                result[f"grid-{ships}-{sources}-{samples}"] = dict(tick=elapsed,
                    state_hash=hashlib.sha256(rows.tobytes()).hexdigest(), ships=ships, sources=sources,
                    visible=len(visible), requested=len(ids), samples=samples)
    for samples in (64, 256, 1024, 8192):
        _, snapshot = fixture(scratch, dict(crafts=1, sources=7))
        request = dict(command="maneuver.reference", reference_body_id="earth",
                       horizon_s=3600., required_body_ids=["ship", "earth"], samples=samples)
        elapsed = measure(lambda: calculate(snapshot, request, array_output=True), n)
        value = calculate(snapshot, request, array_output=True)
        assert value["sampling_kind"] == "exact-output-stops"
        result[f"reference-{samples}"] = dict(tick=elapsed,
            state_hash=hashlib.sha256(value["_trajectory"][2].tobytes()).hexdigest())
    return result


def sim_core_jobs(n):
    """Synchronous world-owner latency for two dynamic observation references."""
    from the_orbit_game.runtime.timing import RuntimeTimingState
    from the_orbit_game.sim_core import GravitySourceDesc, SimConfig, SimCoreWorld, SpawnDesc, DisplayBridge
    from the_orbit_game.sim_core.session import SimCoreSession, body_id
    with SimCoreWorld(SimConfig(worker_threads=1)) as world:
        source = GravitySourceDesc((0, 0, 0), 3.986004418e14)
        world.set_analytic_gravity([source])
        ids = [body_id(world.spawn(SpawnDesc((7.e6+i*2.e4, 0, 0), (0, 7546., 0), fuel_mass_kg=100)))
               for i in range(3)]
        bridge = DisplayBridge(world, gravity_sources=[("earth", source)])
        with closing(SimCoreSession(bridge, RuntimeTimingState())) as host:
            host.snapshot()
            plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="native", body_id=ids[0], revision=1,
                        segments=[dict(id="node", kind="impulse", start_s=10., isp_s=300., delta_v_m_s=.1,
                                       direction=dict(mode="vector", vector=[1., 0., 0.]))])
            serial = 0

            def predict():
                nonlocal serial
                serial += 1
                packet = host.handle(dict(type="command", command="maneuver.preview", command_id=f"trial-{serial}",
                    body_id=ids[0], reference_body_id=ids[1], view_reference_body_id=ids[2], plan=plan,
                    samples=256, horizon_s=3600., stream_instance_id=bridge.instance_id))
                assert packet.get("preview_token") and set(packet["preview"]["tracks_m"]) == set(ids), packet.get("error")
                return packet["preview"]

            elapsed = measure(predict, n)
            return dict(tick=elapsed, state_hash=hashlib.sha256(json.dumps(predict(), sort_keys=True).encode()).hexdigest())


def concurrent_jobs(n):
    """A paused Flight owner, two review clients, one scan and one future job."""
    import threading
    from types import SimpleNamespace
    from the_orbit_game.game.flight_planner import FlightPlanner
    from the_orbit_game.game.flight_window import impulse
    from the_orbit_game.game.flight_world import FlightWorld
    from the_orbit_game.maneuvers.future import ManeuverFuture
    with closing(FlightWorld("stress")) as world, closing(FlightPlanner(world)) as planner, closing(ManeuverFuture()) as future:
        args = SimpleNamespace(future_samples=61, future_max_points=262144, future_horizon=30.,
                               mode="tcp", position_scale=1., future_body_ids=["SC-01", "SC-02"])
        base = dict(body_id="SC-01", target_body_id="SC-02", reference_body_id="earth",
                    stream_instance_id=world.session_id)
        rows = []
        for iteration in range(n+4):
            targets = {f"{name}-{iteration}": name for name in ("scan", "player", "cli")}
            plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="trial", body_id=base["body_id"], revision=1,
                        scene_frame=world.axes, segments=[impulse("start", 3., [.01+iteration*1.e-5, 0., 0.], 1200.)])
            start = time.perf_counter()
            for key, name in targets.items():
                if name == "scan":
                    command = dict(command="flight.window", departures_s=[30.*i for i in range(21)],
                                   arrivals_s=[1500.+90.*i for i in range(21)])
                else:
                    command = dict(command="maneuver.preview", purpose="confirm", source=name,
                                   effective_time_s=0., horizon_s=30., samples=61, plan=plan)
                ack = planner.handle(dict(command, request_id=key, **base))
                if not ack.get("queued"):
                    raise RuntimeError(ack)
            assert future.request(world.service, args)
            values = {}
            count = peak = 0
            while len(values) < 5:
                if time.perf_counter()-start > 32.:
                    raise TimeoutError(values)
                for packet in planner.poll():
                    if packet.get("request_id") not in targets:
                        continue
                    if not packet.get("ok"):
                        raise RuntimeError(packet.get("error"))
                    name = targets[packet["request_id"]]
                    elapsed = (time.perf_counter()-start)*1000.
                    if packet.get("progress"):
                        if name == "scan":
                            count += len(packet["cells"])
                            values.setdefault("first_row", elapsed)
                        continue
                    if name != "scan":
                        assert packet.get("preview_token") and packet["review"]["reviewed_bodies"] == len(world.bodies)
                    values[name] = elapsed
                if "future" not in values:
                    data = future.pop_ready()
                    if isinstance(data, bytes):
                        values["future"] = (time.perf_counter()-start)*1000.
                    elif not future.job:
                        raise RuntimeError("No FT2 result")
                peak = max(peak, len(planner.reviews))
                time.sleep(.0005)
            assert count == 441 and not world.flight.executions and world.time_s == 0.
            rows.append(dict(**values, reviews=peak, threads=threading.active_count()))
        return dict(ships=2000, rows=rows, rail=world.scene["sha256"], tick=stats([max(r[k] for k in
            ("scan", "player", "cli", "future")) for r in rows[4:]]),
            peak_review_bytes=getattr(planner, "review_high_water", None))


def run(app, output, n, extra, matrix, mixed):
    with tempfile.TemporaryDirectory(prefix="the-orbit-game-session-") as folder:
        scratch = Path(folder)
        result = dict(identity=configure(app, scratch), affinity=sorted(os.sched_getaffinity(0)), cases={})
        if result["identity"]["config"] != "Release":
            raise ValueError("Requires Release")
        cases = result["cases"]
        if mixed:
            cases["mixed"] = concurrent_jobs(n)
        elif matrix:
            os.environ["THE_ORBIT_GAME_SIM_CORE"] = str(app/"python/the_orbit_game/sim_core/libthe_orbit_game_sim_core.so")
            cases["sim-core"] = sim_core_jobs(n)
            cases.update(predictions(scratch, n))
        elif extra:
            for algorithm in ("read", "force", "packed"):
                for lanes in (1, 2, 4):
                    size = 1024 if algorithm == "read" else 2000
                    sources = 32 if algorithm == "force" else 7
                    cases[f"{algorithm}-{lanes}"] = fleet(scratch, size, 10, n, algorithm=algorithm,
                                                         lanes=lanes, sources=sources)
                for field in ("state_hash", "sample_hash", "fuel"):
                    if len({cases[f"{algorithm}-{i}"].get(field) for i in (1, 2, 4)}) != 1:
                        raise RuntimeError(f"{algorithm} lane mismatch: {field}")
            for lanes in (1, 2, 4):
                cases[f"weak-{lanes}"] = fleet(scratch, 500*lanes, 10, n, algorithm="packed", lanes=lanes)
            cases["flight"] = asyncio.run(local(scratch, 1000))
        else:
            cases["service"] = service_jobs(scratch, n)
            for size in (1, 255, 256, 257, 1024, 2000):
                for percent in ((0, 100) if size == 1 else (0, 1, 10, 100)):
                    cases[f"fleet-{size}-{percent}"] = fleet(scratch, size, percent, n)
            cases["flight"] = asyncio.run(local(scratch, n))
        result["resources"] = {}
        for role, who in (("self", resource.RUSAGE_SELF), ("children", resource.RUSAGE_CHILDREN)):
            data = resource.getrusage(who)
            result["resources"][role] = dict(cpu_s=data.ru_utime+data.ru_stime, peak_kib=data.ru_maxrss)
        with output.open("x", encoding="utf-8") as file:
            json.dump(result, file, allow_nan=False)
        print(output, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--installation", required=True, type=directory)
    parser.add_argument("--output", required=True, type=directory)
    parser.add_argument("--samples", default=20, type=int)
    parser.add_argument("--baseline", type=directory)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--extra", action="store_true")
    mode.add_argument("--matrix", action="store_true", help="Use the prediction grid and sim_core owner profile")
    mode.add_argument("--mixed", action="store_true", help="Measure concurrent Flight work on a paused stress scene")
    args = parser.parse_args()
    protected = [args.installation, Path(__file__).resolve().parents[2]]
    if args.baseline:
        protected.append(args.baseline)
    if source := os.environ.get("THE_ORBIT_GAME_SOURCE_ROOT"):
        protected.append(directory(source))
    if args.samples < 20 or any(args.output.is_relative_to(root) for root in protected):
        parser.error("Use >=20 samples and a new external report path")
    if args.baseline:
        args.output.mkdir(parents=True, exist_ok=False)
        runs = [("a1", args.baseline), ("b1", args.installation), ("b2", args.installation), ("a2", args.baseline)]
        if not args.matrix and not args.mixed:
            runs.extend([("parallel1", args.installation), ("parallel2", args.installation)])
        for label, app in runs:
            subprocess.run([sys.executable, __file__, "--installation", str(app), "--samples", str(args.samples),
                            "--output", str(args.output/f"{label}.json"), *(["--matrix"] if args.matrix else []),
                            *(["--mixed"] if args.mixed else []), *(["--extra"] if label.startswith("parallel") else [])],
                           check=True)
    else:
        run(args.installation, args.output, args.samples, args.extra, args.matrix, args.mixed)
