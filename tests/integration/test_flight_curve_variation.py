"""Nine steering derivatives against independent 100-ship IAS15 replays."""
from contextlib import closing
from dataclasses import replace

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers import burn_fit, native_fit
from the_orbit_game.maneuvers.model import Direction, SCHEMA, Segment, parse_plan
from the_orbit_game.maneuvers.preview import PredictionCache, restore
from tests.integration.test_flight_advisor import scan


def _reference_plan(plan, base, x, thrust):
    """Construct ordinary keyframes without invoking either native curve builder."""
    start, end, total, centre = base[:4]
    first = centre+x[0]*total
    durations = first, total-first
    burns = []
    for i, (node, dt) in enumerate(zip(plan.segments, durations, strict=True)):
        axis = base[4+3*i:7+3*i]
        u = np.eye(3)[np.argmin(abs(axis))]
        u -= axis*(axis@u)
        u /= np.linalg.norm(u)
        basis = np.stack([u, np.cross(axis, u)])
        middle = axis+x[1+2*i:3+2*i]@basis
        bend = x[5+2*i:7+2*i]@basis
        ends = np.stack([middle-bend, middle+bend])
        left, right = ends/np.linalg.norm(ends, axis=1)[:, None]
        at = start if i == 0 else end-dt
        if at+dt > end:
            at = np.nextafter(at, -np.inf)
        steering = Direction("curve", keys=((0., tuple(left)), (dt, tuple(right))))
        burns.append(Segment(node.id, "burn", float(at), float(dt), node.isp_s, steering,
                             ((0., thrust), (float(dt), thrust))))
    return replace(plan, segments=tuple(burns))


@pytest.mark.parametrize("now,epoch,coast,bend", [
    (0., 0., 0., .08),
    (37., 52., 120., 1.e-7),
])
def test_curve_variation_matches_all_nine_terminal_columns(now, epoch, coast, bend):
    with (closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner,
          closing(PredictionCache()) as cache):
        body, partner, arrival, thrust = "SC-37", "SC-24", 10575., 120000.
        before = world.state_rows().copy()
        _, selection = scan(planner, "curve-derivatives", target_body_id=partner, optimizer=dict(reserve_kg=1000.),
                            departures_s=[310.], arrivals_s=[arrival])
        cell = selection["candidate"]
        goal = cell["constraint"]
        assert goal["clearance_m"] > 0. and goal["relative_velocity_m_s"] == [0.]*3
        desired = np.r_[goal["offset_m"], goal["relative_velocity_m_s"]]
        plan = parse_plan(dict(schema=SCHEMA, id="curve", body_id=body, scene_frame=world.axes,
                               segments=cell["segments"]))
        first, last = plan.segments
        assert first.isp_s == last.isp_s
        # Exercise a nonzero duration split, both independent centre offsets
        # and both bends. The second case uses the near-parallel SLERP branch.
        base = np.array([15., arrival-epoch-coast, 680., 590., *first.direction.vector, *last.direction.vector])
        x = np.array([.006, .009, -.004, -.003, .012, bend, -.4*bend, -.7*bend, .2*bend])
        snapshot = world.service.snapshot()
        full, _ = restore(snapshot, cache)
        if now:
            full.advance(now)
            snapshot = dict(full.snapshot(), rail=snapshot["rail"])
        source, _ = restore(burn_fit._trial_snapshot(snapshot, full, body, partner), cache)
        initial = [source.state(k, now) for k in (body, partner)]
        craft = source.crafts[body]
        mass = craft.dry_mass_kg+craft.fuel_mass_kg
        args = source, body, base, x, epoch, arrival, mass, thrust, first.isp_s
        state, jac = native_fit.curve_variation(*args)
        assert state.shape == (6,) and jac.shape == (6, 9)
        repeated, columns = native_fit.curve_variation(*args)
        np.testing.assert_array_equal(repeated, state)
        np.testing.assert_array_equal(columns, jac)
        assert source.sim.t == now and source.sim.N == 2 and source.sim.N_var == 0
        assert not source.executions and craft.dry_mass_kg+craft.fuel_mass_kg == mass
        np.testing.assert_array_equal([source.state(k, now) for k in (body, partner)], initial)

        def replay(controls):
            flight, _ = restore(snapshot, cache)
            burns = _reference_plan(plan, base, controls, thrust)
            flight.schedule(burns, epoch)
            flight.advance(arrival)
            assert flight.executions[body].status == "completed"
            residual = np.asarray(flight._orbital_state(body, partner, arrival)).ravel()-desired
            return residual, np.asarray(flight.state(body, arrival)).ravel()

        _, nominal = replay(x)
        assert np.linalg.norm(state[:3]-nominal[:3]) < .001
        assert np.linalg.norm(state[3:]-nominal[3:]) < 1.e-6
        # Keep both sides inside the same interpolation branch. Scale position
        # by the total burn duration exactly as in the nine-control solver.
        h = 4.e-6
        reference = np.column_stack([(replay(x+d)[0]-replay(x-d)[0])/(2*h) for d in np.eye(9)*h])
        weights = np.array([1./base[2]]*3+[1.]*3)[:, None]
        relative = np.linalg.norm(weights*(jac-reference), axis=0)/np.linalg.norm(weights*reference, axis=0)
        assert np.all(relative < 2.e-5), relative
        assert not world.flight.executions and not world.events and world.time_s == 0.
        np.testing.assert_array_equal(world.state_rows(), before)
