"""Compare the private two-burn Jacobian with independent full-world IAS15 replays."""
from contextlib import closing

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers import burn_fit, native_fit
from the_orbit_game.maneuvers.model import SCHEMA, parse_plan
from the_orbit_game.maneuvers.preview import PredictionCache, restore
from tests.integration.test_flight_advisor import scan
from tests.integration.test_flight_fit_projection import _request


@pytest.mark.parametrize("now,epoch,coast,isp", [
    (0., 0., 0., (1200., 1200.)),
    (37., 52., 100., (850., 1300.)),
])
def test_rail_variation_matches_relative_terminal_residual(now, epoch, coast, isp):
    with (closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner,
          closing(PredictionCache()) as cache):
        body, partner, arrival = "SC-37", "SC-64", 7200.
        before = world.state_rows().copy()
        _, result = scan(planner, "derivatives", target_body_id=partner, departures_s=[110.],
                         arrivals_s=[arrival], optimizer=dict(reserve_kg=1000.))
        cell = result["candidate"]
        goal = cell["constraint"]
        assert goal["clearance_m"] > 0. and goal["relative_velocity_m_s"] == [0.]*3
        desired = np.r_[goal["offset_m"], goal["relative_velocity_m_s"]]

        # A later activation and an earlier second handle exercise both a
        # moving cutoff and the coast beyond it. Keep the comparison time fixed.
        nodes = [dict(node, start_s=node["start_s"]-epoch-shift, isp_s=efficiency)
                 for node, shift, efficiency in zip(cell["segments"], (0., coast), isp, strict=True)]
        plan = parse_plan(dict(schema=SCHEMA, id="sensitivity", body_id=body,
                               scene_frame=world.axes, segments=nodes))
        seed = np.array([np.multiply(s.direction.vector, s.delta_v_m_s) for s in plan.segments]).ravel()
        snapshot = world.service.snapshot()
        full, _ = restore(snapshot, cache)
        if now:
            full.advance(now)
            snapshot = dict(full.snapshot(), rail=snapshot["rail"])
        reduced = burn_fit._trial_snapshot(snapshot, full, body, partner)
        source, _ = restore(reduced, cache)
        craft = source.crafts[body]
        mass = craft.dry_mass_kg+craft.fuel_mass_kg
        schedule = native_fit.BurnSchedule(plan, mass, craft.dry_mass_kg, 120000.)
        initial = source._orbital_state(body, partner, now)
        state, jac = native_fit.variation(source, body, schedule, seed, epoch, arrival)
        assert state.shape == (6,) and jac.shape == (6, 6)
        state2, jac2 = native_fit.variation(source, body, schedule, seed, epoch, arrival)
        np.testing.assert_array_equal(state, state2)
        np.testing.assert_array_equal(jac, jac2)
        assert source.sim.t == now and source.sim.N == 2 and source.sim.N_var == 0
        assert not source.executions and craft.dry_mass_kg+craft.fuel_mass_kg == mass
        np.testing.assert_array_equal(source._orbital_state(body, partner, now), initial)

        def replay(x):
            # Each perturbation must rebuild the actual burn times and
            # masses and independently propagate both participants.
            schedule.vectors[:] = x.reshape(2, 3)
            burns = schedule.build(arrival-epoch, 0.)
            flight, _ = restore(snapshot, cache)
            flight.schedule(burns, epoch)
            flight.advance(arrival)
            assert flight.executions[body].status == "completed"
            residual = np.asarray(flight._orbital_state(body, partner, arrival)).ravel()-desired
            return residual, np.asarray(flight.state(body, arrival)).ravel(), burns

        _, nominal, burns = replay(seed)
        assert (epoch+burns.duration_s < arrival-1.) == bool(coast)
        assert np.linalg.norm(state[:3]-nominal[:3]) < .001
        assert np.linalg.norm(state[3:]-nominal[3:]) < 1.e-6
        # Use a different step than the algebraic schedule probes. The
        # position rows use the same characteristic time as the solver.
        step = .01
        reference = np.column_stack([(replay(seed+d)[0]-replay(seed-d)[0])/(2*step)
                                     for d in np.eye(6)*step])
        scale = max(1., burns.segments[-1].duration_s)
        weights = np.array([1./scale]*3+[1.]*3)[:, None]
        differences = np.linalg.norm(weights*(jac-reference), axis=0)
        relative = differences/np.linalg.norm(weights*reference, axis=0)
        assert np.all(relative < 1.e-6), relative
        assert not world.flight.executions and not world.events and world.time_s == 0.
        np.testing.assert_array_equal(world.state_rows(), before)


def test_projected_solver_checks_nominal_state_before_using_derivatives(monkeypatch):
    with (closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner,
          closing(PredictionCache(reuse_trajectories=False)) as cache):
        _, result = scan(planner, "guards", departures_s=[110.], arrivals_s=[7200.], optimizer={})
        cell = result["candidate"]
        snapshot = world.service.snapshot()
        req = _request(world, snapshot)
        req.update(body_id="SC-37", target_body_id="SC-64", constraint=cell["constraint"],
                   horizon_s=7320., review_ids=["SC-37", "earth"])
        req["plan"].update(body_id="SC-37", segments=cell["segments"])
        req["burn_fit"]["thrust_n"] = 120000.
        original = native_fit.variation
        visits = []

        def guarded(*args):
            visits.append(args[0].sim.N)
            state, jac = original(*args)
            if mismatch:
                # This invalid Jacobian would stop the solve at the initial
                # guess. Its divergent nominal state must trigger differences.
                state[0] += .01
                jac.fill(0.)
            return state, jac

        monkeypatch.setattr(native_fit, "variation", guarded)
        mismatch = False
        fit = burn_fit.fit(snapshot, req, cache, lambda: None)["burn_fit"]
        assert visits == [2]*fit["iterations"] and len(visits) >= 2
        visits.clear()
        mismatch = True
        retry = burn_fit.fit(snapshot, req, cache, lambda: None)["burn_fit"]
        assert visits == [2] and retry["iterations"] > 0
        monkeypatch.setattr(burn_fit, "_can_vary", lambda *args: False)
        reference = burn_fit.fit(snapshot, req, cache, lambda: None)["burn_fit"]
        assert retry == reference
        assert not world.flight.executions and not world.events and world.time_s == 0.
