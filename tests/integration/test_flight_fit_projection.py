"""Only the disposable candidate search may use a projected Rail workspace."""
from contextlib import closing

import numpy as np
import pytest

from cde2.game.flight_world import FlightWorld
from cde2.maneuvers import burn_fit
from cde2.maneuvers.dynamics import PAIR_DELTA
from cde2.maneuvers.model import parse_plan
from cde2.maneuvers.preview import PredictionCache, budgeted_samples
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
def test_cutoff_comparison_matches_independent_full_restart(monkeypatch, at):
    with lab() as (world, _), closing(PredictionCache()) as cache:
        snapshot = dict(world.service.snapshot(), fleet=True)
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
