"""Compare installed Release fits in independent ABBA runs via managed WSL exec.

    python tools/benchmarks/flight_fit.py --baseline OLD --installation NEW --output REPORT_DIR

The direct fit and the planner each see a first request followed by distinct
edits. Only the planner includes worker startup, IPC and the Jolt review.
All worlds, caches and plans are disposable. No plan is committed.
"""
from __future__ import annotations

import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

from flight_stress import configure, directory, timed


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"),
                                     allow_nan=False).encode()).hexdigest()


def physics(preview):
    # Exclude session-specific identifiers, cache state, timings and tokens.
    fit = preview["burn_fit"]
    ideal = fit["ideal"]
    return dict(plan=digest({k: v for k, v in fit.items() if k != "ideal"}),
                ideal=digest([ideal[k] for k in ("times_s", "tracks_m", "velocities_m_s",
                                                  "trajectory_events", "nodes")]),
                grid=digest([preview["times_s"], preview["sample_kinds"]]),
                events=digest(preview["trajectory_events"]), nodes=digest(preview["nodes"]))


def measure(app, scratch, edits):
    identity = configure(app, scratch)
    if identity["config"] != "Release" or identity["runtimeDigest"] != app.name:
        raise ValueError(f"Expected immutable Release payload: {app}")
    # Load production modules from the installation and only fixtures from the runner.
    sys.path.insert(1, str(Path(__file__).resolve().parents[2]))
    import numpy as np
    from the_orbit_game.game.flight_planner import FlightPlanner
    from the_orbit_game.game.flight_world import FlightWorld
    from the_orbit_game.maneuvers import burn_fit
    from the_orbit_game.maneuvers.model import parse_plan
    from the_orbit_game.maneuvers.preview import FrozenSnapshot, PredictionCache, restore
    from tests.integration.test_flight_burn_fit import BODY, draft, review
    from tests.integration.test_flight_fit_projection import _request

    with closing(FlightWorld("stress")) as world, closing(FlightPlanner(world)) as planner, \
            closing(PredictionCache()) as cache:
        assert world.flight.sim.N == 2000
        initial = world.state_rows().copy()
        sealed = FrozenSnapshot.seal(world.service.snapshot(), world.session_id, world.service.context_revision)
        snapshot = sealed.restore()

        def endpoint(plan, when):
            flight, _ = restore(snapshot, cache)
            flight.schedule(parse_plan(plan), 0.)
            flight.advance(when)
            assert flight.executions[BODY].status == "completed"
            return np.asarray(flight.state(BODY, when)), flight.crafts[BODY].fuel_mass_kg

        samples = []
        for i in range(edits+1):
            dv = 100. + .01*i
            request = _request(world, snapshot)
            request["snapshot_id"] = sealed.identity
            request["plan"]["segments"][0]["delta_v_m_s"] = dv
            result, fit_ms = timed(burn_fit.fit, snapshot, request, cache, lambda: None)
            fit = result["burn_fit"]
            ids, required, rows = result["_trajectory"]
            assert result["complete"] and rows.shape == (len(result["times_s"]), len(world.bodies)+1, 6)
            assert np.isfinite(rows).all()
            actual, fuel = endpoint(fit["plan"], fit["comparison_s"])
            ideal, _ = endpoint(request["plan"], fit["comparison_s"])
            errors = np.linalg.norm(actual-ideal, axis=1)
            np.testing.assert_allclose(errors[0], fit["position_error_m"], rtol=0, atol=1e-8)
            np.testing.assert_allclose(errors[1], fit["velocity_error_m_s"], rtol=0, atol=1e-10)
            checks = dict(direct=physics(result), columns=digest([ids, required]),
                          trajectory=hashlib.sha256(rows.tobytes()).hexdigest(),
                          final=digest([result["final_states"], result["crafts"]]),
                          endpoint=actual.tolist(), errors=errors.tolist(), fuel_kg=fuel)
            command = draft(world, request_id=f"edit-{i}")
            command["plan"]["segments"][0]["delta_v_m_s"] = dv
            packet, planner_ms = timed(review, planner, command)
            report = packet.get("review", {})
            if not packet.get("preview_token") or report.get("reviewed_bodies") != len(world.bodies):
                raise RuntimeError(f"Missing full reviewed prediction: {packet.get('error', report)}")
            published = packet["preview"]
            assert published["complete"] and published["burn_fit"]["plan"] == fit["plan"]
            np.testing.assert_allclose(report["fuel_kg"], snapshot["crafts"][BODY].fuel_mass_kg-fuel,
                                       rtol=0, atol=1e-8)
            checks.update(planner=physics(published), report=digest(report),
                          tracks=digest([published["tracks_m"], published["velocities_m_s"]]))
            samples.append(dict(dv=dv, fit_ms=fit_ms, planner_ms=planner_ms, checks=checks))
            np.testing.assert_array_equal(initial, world.state_rows())
            assert world.time_s == 0. and not world.flight.executions and not world.events
            del result, rows, packet, published
        return dict(identity=identity, rail=world.scene["sha256"], seed=world.scene["seed"], samples=samples)


def compare(args):
    roots = {"A": args.baseline, "B": args.installation}
    protected = [*roots.values(), Path(__file__).resolve().parents[2]]
    if source := os.environ.get("THE_ORBIT_GAME_SOURCE_ROOT"):
        protected.append(directory(source))
    if any(args.output.is_relative_to(p) for p in protected):
        raise ValueError("Choose an external report directory")
    args.output.mkdir(parents=True, exist_ok=True)
    target = args.output / "flight_fit.json"
    if target.exists():
        raise FileExistsError(target)
    runs = []
    env = dict(os.environ, OPENBLAS_NUM_THREADS="1", OMP_NUM_THREADS="1",
               PYTHONHASHSEED="7", PYTHONDONTWRITEBYTECODE="1")
    for label in "ABBA"*args.rounds:
        with tempfile.TemporaryDirectory(prefix="the-orbit-game-fit-") as folder:
            path = Path(folder)/"result.json"
            subprocess.run([sys.executable, "-c",
                "import sys, json, pathlib, flight_fit as f; p=pathlib.Path(sys.argv[2]); "
                "p.write_text(json.dumps(f.measure(pathlib.Path(sys.argv[1]),p.parent,int(sys.argv[3])),"
                "allow_nan=False),encoding='utf-8')",
                str(roots[label]), str(path), str(args.edits)], cwd=Path(__file__).parent,
                env=env, check=True, timeout=120*(args.edits+1))
            run = json.loads(path.read_text(encoding="utf-8"))
        runs.append(dict(version=label, **run))
        print(label, run["identity"]["runtimeDigest"], flush=True)
    mismatches = []
    for i, run in enumerate(runs):
        if (run["seed"], run["rail"]) != (runs[0]["seed"], runs[0]["rail"]):
            mismatches.append([i, "scene"])
        for j, sample in enumerate(run["samples"]):
            ref = runs[0]["samples"][j]["checks"]
            mismatches.extend([i, j, k] for k, v in sample["checks"].items() if v != ref[k])
    medians = {}
    for key in ("fit_ms", "planner_ms"):
        for name, section in (("first", slice(1)), ("edits", slice(1, None))):
            medians[f"{name}_{key}"] = {label: statistics.median(
                row[key] for run in runs if run["version"] == label for row in run["samples"][section])
                for label in roots}
    with target.open("x", encoding="utf-8") as file:
        json.dump(dict(schema="the_orbit_game.flight-fit.v1", medians=medians, mismatches=mismatches, runs=runs),
                  file, indent=2, allow_nan=False)
    print(json.dumps(medians, indent=2), target, sep="\n")
    if mismatches:
        raise RuntimeError(f"Different physical results in {len(mismatches)} checks: {mismatches[:5]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("--baseline", "--installation", "--output"):
        parser.add_argument(arg, type=directory, required=True)
    parser.add_argument("--rounds", type=int, default=1, help="ABBA blocks")
    parser.add_argument("--edits", type=int, default=3, help="Distinct edits after the first request")
    args = parser.parse_args()
    if min(args.rounds, args.edits) < 1:
        parser.error("Use positive rounds and edits")
    compare(args)
