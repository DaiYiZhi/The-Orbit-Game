"""Only the disposable candidate search may use a projected Rail workspace."""
from contextlib import closing

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers import burn_fit
from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.preview import PredictionCache, budgeted_samples
from tests.integration.test_flight_advisor import scan
from tests.integration.test_flight_burn_fit import BODY, draft, lab


def _request(world, snapshot):
    req = draft(world)
    req.update(end_time_s=world.end_s, purpose="confirm",
               required_body_ids=list(snapshot["render_indices"]), review_ids=[BODY, "earth"])
    if snapshot.get("relative_pair"):
        req["required_body_ids"].append(PAIR_DELTA)
    req["samples"] = budgeted_samples(snapshot, len(snapshot["render_indices"]), req["samples"],
                                      0., req["horizon_s"], (0., parse_plan(req["plan"])))
    return req


def test_solar_fit_projects_only_probes_and_keeps_the_full_preview(monkeypatch):
    with (closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner,
          closing(PredictionCache()) as cache):
        snapshot = world.service.snapshot()
        assert len(snapshot["crafts"]) == 100 and not snapshot.get("fleet")
        _, suggestions = scan(planner, "solar", target_body_id="SC-70", optimizer=dict(time_weight=0., reserve_kg=1000.),
                              departures_s=[60.+100.*i for i in range(21)], arrivals_s=[9600.+100.*i for i in range(21)])
        arrival = suggestions["candidate"]["arrival_s"]
        cell = next(item["candidate"] for item in suggestions["alternatives"]
                    if item["candidate"]["arrival_s"] == arrival and item["candidate"]["departure_s"] == 2060.)
        req = _request(world, snapshot)
        req.update(body_id="SC-37", target_body_id="SC-70", constraint=cell["constraint"],
                   horizon_s=arrival+120., review_ids=["SC-37", "earth"])
        req["plan"].update(body_id="SC-37", segments=cell["segments"])
        req["burn_fit"]["thrust_n"] = 120000.
        before = world.state_rows().copy()
        sizes = []
        restore = burn_fit.restore

        def traced(source, cache):
            f, table = restore(source, cache)
            sizes.append(f.sim.N)
            if f.sim.N < 100:
                assert set(f.crafts) == {"SC-37", "SC-70"}
                assert f.native.rail_indices == world.flight.native.rail_indices
            return f, table

        monkeypatch.setattr(burn_fit, "restore", traced)
        result = burn_fit.fit(snapshot, req, cache, lambda: None)
        assert sizes.count(2) >= 5 and sizes[-1] == 100
        ids, _, states = result["_trajectory"]
        assert len(world.bodies) == 110 and states.shape[1] == 111
        assert set(ids) == set(world.bodies) | {PAIR_DELTA}
        assert len(result["crafts"]) == 100
        assert not snapshot.get("fleet") and not world.flight.executions
        np.testing.assert_array_equal(world.state_rows(), before)
        assert not burn_fit._try_projection(dict(snapshot, rail_grouping="grouped"))
        assert not burn_fit._try_projection(dict(snapshot, rigid_pair=(BODY, "SC-04")))
        assert not burn_fit._try_projection(dict(snapshot, replacements={BODY: object()}))
        world.flight.schedule(parse_plan(req["plan"]), 0.)
        assert not burn_fit._try_projection(world.service.snapshot())


def test_small_ordinary_scene_keeps_full_solve():
    with lab() as (world, _):
        assert not burn_fit._try_projection(world.service.snapshot())


def test_submillimetre_difference_crossing_requested_limit_retries_full_solve(monkeypatch):
    with (closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner,
          closing(PredictionCache()) as cache):
        _, result = scan(planner, "tight", departures_s=[110.], arrivals_s=[7200.],
                         position_tolerance_m=.0001, speed_tolerance_m_s=.1, optimizer={})
        cell = result["candidate"]
        snapshot = world.service.snapshot()
        req = _request(world, snapshot)
        req.update(body_id="SC-37", target_body_id="SC-64", constraint=cell["constraint"],
                   horizon_s=7320., review_ids=["SC-37", "earth"])
        req["plan"].update(body_id="SC-37", segments=cell["segments"])
        req["burn_fit"]["thrust_n"] = 120000.
        solve = burn_fit._solve
        calls = []

        def optimistic(seed, build, residual, scale, timing, match, limits, jacobian=None):
            calls.append(limits)
            if len(calls) == 1:
                # Stop at the ordinary solution (~0.53 mm), then simulate
                # a projected residual which narrowly passes the 0.1 mm limit.
                plan, first, last, count = solve(seed, build, residual, scale, timing, match)
                assert limits[0] < np.linalg.norm(last[:3]) < .001
                last[:3] = 0.
                return plan, first, last, count
            return solve(seed, build, residual, scale, timing, match, limits)

        monkeypatch.setattr(burn_fit, "_solve", optimistic)
        burn_fit.fit(snapshot, req, cache, lambda: None)
        assert calls == [(.0001, .1)]*2


def test_projected_probes_keep_full_fleet_and_exact_full_residual(monkeypatch):
    with closing(FlightWorld("stress")) as world, closing(PredictionCache()) as cache:
        snapshot = world.service.snapshot()
        before = world.state_rows()
        req = _request(world, snapshot)
        sizes = []
        restore = burn_fit.restore

        def traced(source, cache):
            f, table = restore(source, cache)
            sizes.append(f.sim.N)
            return f, table

        monkeypatch.setattr(burn_fit, "restore", traced)
        result = burn_fit.fit(snapshot, req, cache, lambda: None)
        fit = result["burn_fit"]
        assert sizes.count(1) >= 5 and sizes[-1] == 2000
        assert result["_trajectory"][2].shape[1] == len(world.bodies)+1

        def full_state(raw):
            f, _ = restore(snapshot, cache)
            f.schedule(parse_plan(raw), 0.)
            f.advance(fit["comparison_s"])
            return np.asarray(f.state(BODY, f.sim.t))

        delta = full_state(fit["plan"])-full_state(req["plan"])
        assert np.linalg.norm(delta[0]) == pytest.approx(fit["position_error_m"], abs=1.e-8)
        assert np.linalg.norm(delta[1]) == pytest.approx(fit["velocity_error_m_s"], abs=1.e-10)
        assert world.time_s == 0. and not world.flight.executions
        np.testing.assert_array_equal(world.state_rows(), before)
        for a, b in [(BODY, "SC-02"), ("SC-01", None)]:
            assert burn_fit._trial_snapshot(snapshot, world.flight, a, b) is None
        two = burn_fit._trial_snapshot(snapshot, world.flight, BODY, "SC-04")
        assert set(two["crafts"]) == {BODY, "SC-04"}
        world.flight.schedule(parse_plan(req["plan"]), 0.)
        assert burn_fit._trial_snapshot(world.service.snapshot(), world.flight, BODY, None) is None


def test_disagreement_repeats_full_fit_and_cancellation_propagates(monkeypatch):
    with lab() as (world, _), closing(PredictionCache()) as cache:
        snapshot = dict(world.service.snapshot(), fleet=True)
        req = _request(world, snapshot)
        solve = burn_fit._solve
        calls = []

        def inaccurate(*args):
            plan, first, last, steps = solve(*args)
            calls.append(steps)
            if len(calls) == 1:
                last = last+1.
            return plan, first, last, steps

        monkeypatch.setattr(burn_fit, "_solve", inaccurate)
        result = burn_fit.fit(snapshot, req, cache, lambda: None)
        assert len(calls) == 2 and result["burn_fit"]["iterations"] == calls[1]

        def cancelled(*args):
            raise InterruptedError("superseded")

        monkeypatch.setattr(burn_fit, "_solve", cancelled)
        with pytest.raises(InterruptedError):
            burn_fit.fit(snapshot, req, cache, lambda: None)


@pytest.mark.parametrize("at", [120., 300., 301.])
@pytest.mark.parametrize("fleet", [False, True])
def test_cutoff_comparison_matches_independent_full_restart(monkeypatch, at, fleet):
    with lab() as (world, _), closing(PredictionCache()) as cache:
        monkeypatch.setattr(burn_fit, "_PROJECT_AT_CRAFTS", 4)
        snapshot = dict(world.service.snapshot(), fleet=fleet)
        req = _request(world, snapshot)
        req["plan"]["segments"][0]["start_s"] = at
        seen = []
        cutoff = burn_fit._cutoff_state

        def verify(flight, source, cache, body, reference, when, active):
            before = (flight.sim.t, flight.crafts[body].fuel_mass_kg, flight.node_sequence)
            final = cutoff(flight, source, cache, body, reference, when, active)
            seen.append(flight.sim.t)
            assert before == (flight.sim.t, flight.crafts[body].fuel_mass_kg, flight.node_sequence)
            assert flight.sim.N == len(snapshot["crafts"])
            independent, _ = burn_fit.restore(snapshot, cache)
            independent.schedule(flight.executions[body].plan, 0.)
            independent.advance(when)
            np.testing.assert_array_equal(final, np.asarray(independent.state(body, when)).ravel())
            return final

        monkeypatch.setattr(burn_fit, "_cutoff_state", verify)
        actual = burn_fit.fit(snapshot, req, cache, lambda: None)
        if at <= 300.:
            assert seen[0] == at
        else:
            assert not seen  # first 300 s preview stop was not an event
        calculate = burn_fit.calculate

        def no_fork(*args, **kwargs):
            return calculate(*args, **dict(kwargs, on_fit_cutoff=None))

        monkeypatch.setattr(burn_fit, "calculate", no_fork)
        with closing(PredictionCache()) as other:
            expected = burn_fit.fit(snapshot, req, other, lambda: None)
        np.testing.assert_array_equal(actual["_trajectory"][2], expected["_trajectory"][2])
        for key in ("burn_fit", "final_states", "crafts", "trajectory_events", "sample_kinds", "trajectory_id"):
            assert actual[key] == expected[key]
        assert not world.flight.executions and world.time_s == 0.


def test_cancel_at_cutoff_cannot_publish_or_poison_retry(monkeypatch):
    with lab() as (world, _), closing(PredictionCache()) as cache:
        snapshot = dict(world.service.snapshot(), fleet=True)
        req = _request(world, snapshot)
        original = burn_fit._cutoff_state

        def cancelled(*args):
            raise InterruptedError("cancel at cutoff")

        monkeypatch.setattr(burn_fit, "_cutoff_state", cancelled)
        with pytest.raises(InterruptedError, match="cancel at cutoff"):
            burn_fit.fit(snapshot, req, cache, lambda: None)
        assert not cache.branches and not world.flight.executions
        monkeypatch.setattr(burn_fit, "_cutoff_state", original)
        first = burn_fit.fit(snapshot, req, cache, lambda: None)
        first["trajectory_events"][0]["left"].clear()
        second = burn_fit.fit(snapshot, req, cache, lambda: None)
        assert second["trajectory_cache_hit"] and BODY in second["trajectory_events"][0]["left"]
        assert first["burn_fit"] == second["burn_fit"]
        assert not world.flight.executions and world.time_s == 0.
