"""Compare installed Release FlightWorld with a standalone C++ replay executable.

Run with --installation <payload> --engine <replay executable> --output <external directory>.
The default cases include a through-contact and the two short, unpaced
ferry-twin burns. --full also runs the original 304 second stress-burn.
The optional --reference-root reuses earlier captures for numerical checks.
For performance comparisons always take a fresh reference on the same machine.
"""
from __future__ import annotations

import argparse
from contextlib import closing
import hashlib
import json
import math
import multiprocessing
import os
from pathlib import Path, PureWindowsPath
import platform
import statistics
import subprocess
import sys
import tempfile
import time

import numpy as np


ROOT = Path(__file__).resolve().parents[2]
HZ = 20
LIMITS = dict(position_m=1e-3, velocity_m_s=1e-6, mass_kg=1e-8,
              center_m=1e-11, quaternion=1e-12, contact_s=1e-6)


def directory(value):
    if PureWindowsPath(value).is_absolute():
        value = subprocess.check_output(["wslpath", "-a", value], text=True).strip()
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise argparse.ArgumentTypeError("Use an absolute Windows or Linux directory")
    return path.resolve()


def write(path, data):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(data, stream, ensure_ascii=False, allow_nan=False, indent=2)
        stream.write("\n")


def digest(arr):
    return hashlib.sha256(np.ascontiguousarray(arr, dtype="<f8").tobytes()).hexdigest()


def distribution(samples):
    if not samples:
        return {"count": 0}
    ordered = sorted(samples)
    ranks = {f"p{q}": ordered[math.ceil(len(samples)*q/100)-1] for q in (50, 95, 99)}
    return dict(count=len(samples), mean=statistics.fmean(samples), max=ordered[-1],
                over_50_ms=sum(v > 50 for v in samples), **ranks)


def summarize(frames, samples, fixture):
    end = fixture["end_tick"]
    if len(samples) != end-fixture["skip_ticks"] or not all(math.isfinite(t) and t >= 0 for t in samples):
        raise RuntimeError("Unexpected step measurements")
    result = dict(step_ms=distribution(samples), samples_ms=samples,
                  final_state_sha256=digest(frames[end]["rows"]),
                  final_mass_center_sha256=digest(frames[end]["physical"][:, :4]))
    if fixture["case"] == "full":
        result["burn_step_ms"] = distribution(samples[2*HZ:302*HZ])
    return result


def measure(world, fixture):
    """Measure only one committed 50 ms step. Inspect state outside the timer."""
    checkpoints = set(fixture["checkpoints"])
    frames, samples = {}, []
    for tick in range(fixture["end_tick"]+1):
        if tick:
            start = time.perf_counter_ns()
            world.step(1/HZ)
            elapsed = (time.perf_counter_ns()-start)/1e6
            if tick > fixture["skip_ticks"]:
                samples.append(elapsed)
        if world.time_s != tick/HZ:
            raise RuntimeError(f"Unexpected clock {world.time_s} at tick {tick}")
        if tick in checkpoints:
            frames[tick] = original_frame(world)
    return frames, summarize(frames, samples, fixture)


def stages(profile):
    if not profile:
        return []
    return [dict(limit_kg=profile.dry+limit, base_kg=s.mass, center_m=s.center,
                 load_position_m=s.tank.center, inertia_kg_m2=s.inertia, specific_m2=s.tank.inertia)
            for s, limit in zip(profile.stages, profile.limits, strict=True)]


def extract(world, case, thrusts, warmup, steps):
    """Resolve the game's profiles and units once. No game objects cross processes."""
    from the_orbit_game.maneuvers.model import G0

    initial = world.state_rows()
    burn = world.scene["benchmark"]["burn"]
    bodies, forces = [], []
    for key, craft in world.flight.crafts.items():
        info = world.bodies[key]
        hw = info["hardware"]
        row = initial[info["index"]]
        mass = craft.dry_mass_kg+craft.fuel_mass_kg
        bodies.append(dict(id=key, position_m=row[:3].tolist(), velocity_m_s=row[3:].tolist(),
                           radius_m=info["radius"], inertial_mass_kg=mass, gravity_mass_kg=0.,
                           orientation_xyzw=world._attitudes[key].q.tolist(),
                           shape_center_m=hw.get("collision_center_m", (0., 0., 0.)),
                           mass_stages=stages(hw.get("profile"))))
        if thrusts:
            force = thrusts[key]
            forces.append(dict(body_id=key, frame="RTN", reference_body_id=info["primary"],
                               start_s=burn["at_s"], duration_s=burn["duration_s"], vector=[0., force, 0.],
                               mass_kg=[mass, -force/(info["isp_s"]*G0), 0.]))
    if case == "contact":
        skip, end = 0, 2
    elif case == "full":
        skip, end = 0, 304*HZ
    else:
        skip = 2*HZ+warmup
        end = skip+steps
    probes = {0, 1, 39, 40, 41, skip, (skip+end)//2, end, 302*HZ-1, 302*HZ, 302*HZ+1}
    if case == "full":
        probes.update(range(0, end, HZ*30))
    return dict(case=case, seed=world.scene["seed"], ordered_ids=list(world.bodies),
                rail_path=str(world.table.path), rail_sha256=world.table.descriptor.to_dict()["sha256"],
                origin=world.inertial_origin, bodies=bodies, forces=forces, skip_ticks=skip,
                end_tick=end, checkpoints=sorted(n for n in probes if n <= end))


def original_frame(world):
    physical = []
    for key, craft in world.flight.crafts.items():
        profile = world.bodies[key]["hardware"].get("profile")
        center = profile.center(craft.fuel_mass_kg) if profile else (0., 0., 0.)
        physical.append((craft.dry_mass_kg+craft.fuel_mass_kg, *center, *world._attitudes[key].q))
    return dict(rows=world.state_rows(), physical=np.asarray(physical, dtype="<f8"))


def reference(args, case, folder):
    """Only this spawned process may import the existing game's Python modules."""
    sys.path.insert(0, str(ROOT/"tools"/"benchmarks"))
    from flight_stress import configure, schedule_burn

    with tempfile.TemporaryDirectory(prefix="orbit-reference-") as temp:
        identity = configure(args.installation, Path(temp))
        if identity["config"] != "Release":
            raise ValueError("The reference must be a verified Release installation")
        from the_orbit_game.game.flight_levels import scene_index
        from the_orbit_game.game.flight_world import FlightWorld
        from the_orbit_game.game.flight_fleet_burn import _ledger, _schedule

        level = next(row for row in scene_index() if row["id"] == "stress-burn")
        if case == "contact":
            level.update(count=2, regions=[dict(level["regions"][0], count=2)])
        elif case != "full":
            level.update(ship_type="ferry-twin", ship_types={})
        with closing(FlightWorld(level["id"], scenes=[level])) as world:
            thrusts = {}
            if case == "contact":
                # Disjoint endpoints, intersection inside the first 50 ms chord.
                a, b = world.flight.sim.particles[0], world.flight.sim.particles[1]
                b.x, b.y, b.z = a.x+12., a.y, a.z
                b.vx, b.vy, b.vz = a.vx-500., a.vy, a.vz
            elif case == "full":
                _schedule(world)
                thrusts = dict.fromkeys(world.flight.crafts, level["benchmark"]["burn"]["thrust_n"])
            else:
                thrusts = schedule_burn(world, case)
            fixture = extract(world, case, thrusts, args.warmup, args.steps)
            if len(fixture["bodies"]) != (2 if case == "contact" else 1000):
                raise RuntimeError("Unexpected number of dynamic bodies")
            write(folder/"fixture.json", fixture)
            world.paused = False
            frames, report = measure(world, fixture)
            report.update(identity=identity, contacts=[
                dict(bodies=e["bodies"], shapes=e["shapes"], time_s=e["time_s"]) for e in world.events
                if e["kind"] == "contact" and e["source"] == "Jolt"])
            if len(world.events) != len(report["contacts"]) or len(world.events) != int(case == "contact"):
                raise RuntimeError("Unexpected reference contact history")
            if case == "contact" and abs(report["contacts"][0]["time_s"]-.004) > LIMITS["contact_s"]:
                raise RuntimeError("Expected the two hulls to cross 4 ms into the first tick")
            if case == "full":
                report["ledger"] = _ledger(world)
                if report["ledger"]["completed_ships"] != 1000 or report["ledger"]["max_fuel_error_kg"] > 1e-8:
                    raise RuntimeError("Reference burn did not complete correctly")
            with (folder/"reference.npz").open("xb") as out:
                np.savez(out, **{f"{tick}_{k}": v for tick, state in frames.items() for k, v in state.items()})
            write(folder/"reference.json", report)


def replay(executable, jolt, fixture_path, fixture):
    """Only the numeric fixture is passed to the executable. No reference samples."""
    run = subprocess.run([str(executable), str(fixture_path), str(jolt)], stdout=subprocess.PIPE, check=True)
    result = json.loads(run.stdout)
    if [f["tick"] for f in result["frames"]] != fixture["checkpoints"]:
        raise RuntimeError("Missing or unexpected C++ checkpoints")
    frames = {}
    for record in result["frames"]:
        tick = record["tick"]
        rows = np.asarray(record["rows"], dtype="<f8")
        physical = np.asarray(record["physical"], dtype="<f8")
        if (record["time_s"] != tick/HZ or rows.shape != (len(fixture["ordered_ids"]), 6)
                or physical.shape != (len(fixture["bodies"]), 8)
                or not np.isfinite(rows).all() or not np.isfinite(physical).all()):
            raise RuntimeError(f"Invalid C++ state at tick {tick}")
        frames[tick] = dict(rows=rows, physical=physical)
    report = summarize(frames, result["samples_ms"], fixture)
    report["contacts"] = result["contacts"]
    report["force_starts"] = result["starts"]
    report["force_stops"] = result["stops"]
    return frames, report


def compare(folder, fixture, old, new, frames):
    cases = []
    contacts = new["contacts"]
    contact_match = len(contacts) == len(old["contacts"])
    contact_s = 0.
    for a, b in zip(old["contacts"], contacts):
        # Only sphere hulls participate. The SDK calls this generic shape "sphere".
        contact_match &= (sorted(a["bodies"]) == sorted(b["bodies"]) and
                          a["shapes"] == ["hull", "hull"] and b["shapes"] == ["sphere", "sphere"])
        contact_s = max(contact_s, abs(a["time_s"]-b["time_s"]))
    initial = np.array([b["inertial_mass_kg"] for b in fixture["bodies"]])
    rate = np.array([f["mass_kg"][1] for f in fixture["forces"]]) if fixture["forces"] else 0.
    with np.load(folder/"reference.npz", allow_pickle=False) as recorded:
        for tick, frame in frames.items():
            rows, props = frame["rows"], frame["physical"]
            original_rows, original_props = recorded[f"{tick}_rows"], recorded[f"{tick}_physical"]
            if rows.shape != original_rows.shape or props.shape != original_props.shape:
                raise RuntimeError("Unexpected numeric state dimensions")
            delta = np.abs(rows-original_rows)
            diff = np.abs(props-original_props)
            # The second oracle checks the prescribed mass and ferry-twin COM.
            expected = initial+rate*min(300., max(0., tick/HZ-2.))
            centers = np.zeros_like(props[:, 1:4])
            if fixture["case"] in ("shared", "independent"):
                centers[:, 2] = (24000.-expected)/expected
            errors = dict(position_m=float(delta[:, :3].max()), velocity_m_s=float(delta[:, 3:].max()),
                          mass_kg=float(max(diff[:, 0].max(), np.abs(props[:, 0]-expected).max())),
                          center_m=float(max(diff[:, 1:4].max(), np.abs(props[:, 1:4]-centers).max())),
                          quaternion=float(diff[:, 4:].max()))
            cases.append(dict(time_s=tick/HZ, errors=errors, state_sha256=digest(rows),
                              reference_state_sha256=digest(original_rows)))
    maxima = {k: max(c["errors"][k] for c in cases) for k in cases[0]["errors"]}
    maxima["contact_s"] = contact_s
    ok = contact_match and all(v <= LIMITS[k] for k, v in maxima.items())
    return dict(case=fixture["case"], ok=ok, contact_match=contact_match, max_error=maxima, checkpoints=cases,
                fixture_sha256=hashlib.sha256((folder/"fixture.json").read_bytes()).hexdigest(),
                rail_sha256=fixture["rail_sha256"], seed=fixture["seed"], skip_ticks=fixture["skip_ticks"],
                reference=old, engine=new)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installation", required=True, type=directory)
    parser.add_argument("--engine", required=True, type=directory, help="Absolute path to the C++ replay executable")
    parser.add_argument("--output", required=True, type=directory)
    parser.add_argument("--reference-root", type=directory, help="Read a previous run's fixtures and reference data")
    parser.add_argument("--warmup", type=int, default=20)
    parser.add_argument("--steps", type=int, default=120)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--case", choices=("contact", "shared", "independent", "full"))
    selection.add_argument("--full", action="store_true", help="Also measure the full 304 s original fleet")
    args = parser.parse_args()
    if args.steps <= 0 or args.warmup < 0 or args.steps+args.warmup >= 300*HZ:
        parser.error("Use positive steps and nonnegative warmup ending before cutoff")
    protected = [ROOT, args.installation]
    if args.reference_root:
        protected.append(args.reference_root)
    if source := os.environ.get("THE_ORBIT_GAME_SOURCE_ROOT"):
        protected.append(directory(source))
    if any(args.output.is_relative_to(p) for p in protected):
        parser.error("Choose a fresh report directory outside the source and installation")
    if not args.engine.is_file() or not os.access(args.engine, os.X_OK):
        parser.error("--engine must be an executable file")
    manifest = json.loads((args.installation/"runtime-manifest.json").read_text(encoding="utf-8"))
    if manifest["config"] != "Release":
        parser.error("Use a verified Release installation")
    jolt = (args.installation/manifest["entrypoints"]["jolt"]).resolve(strict=True)
    args.output.mkdir(parents=True, exist_ok=True)
    modes = [args.case] if args.case else ["contact", "shared", "independent"] + (["full"] if args.full else [])
    results = []
    for case in modes:
        folder = args.output/case
        folder.mkdir()
        if not args.reference_root:
            print(f"{case}: capturing Release FlightWorld", flush=True)
            worker = multiprocessing.get_context("spawn").Process(target=reference, args=(args, case, folder))
            worker.start()
            worker.join()
            if worker.exitcode:
                raise RuntimeError(f"Reference exited with status {worker.exitcode}")
        source = args.reference_root/case if args.reference_root else folder
        fixture = json.loads((source/"fixture.json").read_text(encoding="utf-8"))
        old = json.loads((source/"reference.json").read_text(encoding="utf-8"))
        if fixture["case"] != case or old["identity"]["runtimeDigest"] != manifest["runtimeDigest"]:
            raise RuntimeError("Reference fixture does not match the requested case and installation")
        print(f"{case}: replaying C++ engine", flush=True)
        frames, new = replay(args.engine, jolt, source/"fixture.json", fixture)
        result = compare(source, fixture, old, new, frames)
        write(folder/"result.json", result)
        results.append(result)
        print(f"{case}: ok={result['ok']}, p95 ms {old['step_ms']['p95']:.3f} -> {new['step_ms']['p95']:.3f}, "
              f"max errors {result['max_error']}", flush=True)
    report = dict(schema="orbit_engine.comparison.v2", ok=all(c["ok"] for c in results),
                  scope="Unpaced 50 ms steps with contacts. Excludes setup, snapshots, rendering and network.",
                  percentiles="nearest rank", python=platform.python_version(), numpy=np.__version__,
                  replay_sha256=hashlib.sha256(args.engine.read_bytes()).hexdigest(),
                  native_sha256={p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                                 for p in (args.engine.parent/"liborbit_engine.so",
                                           args.engine.parent/"native/liborbit_rebound.so") if p.is_file()},
                  reference_root=str(args.reference_root) if args.reference_root else None,
                  jolt_sha256=hashlib.sha256(jolt.read_bytes()).hexdigest(), limits=LIMITS, cases=results)
    write(args.output/"compare.json", report)
    if not report["ok"]:
        raise SystemExit("One or more physics comparisons failed")


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
    main()
