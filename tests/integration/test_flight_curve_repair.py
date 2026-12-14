"""Check resource-constrained steering through the ordinary flight preview and commit."""
from contextlib import closing
import math

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_window import sample_preview
from the_orbit_game.game.flight_attitude import axes
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers.model import G0, parse_plan
from tests.integration.test_flight_advisor import scan
from tests.integration.test_flight_planner import command, preview


BODY, PARTNER = "SC-37", "SC-24"
THRUST = 120000.


def _candidate(planner, departure, arrival):
    _, selection = scan(planner, "window", target_body_id=PARTNER, optimizer=dict(reserve_kg=1000.),
                        departures_s=[departure], arrivals_s=[arrival])
    cell = selection["candidate"]
    assert cell["revolutions"] == 1 and cell["constraint"]["mode"] == "match"
    return cell


def _preview(planner, cell, key, constraint):
    return preview(planner, cell["segments"], key=key, constraint=constraint, target_body_id=PARTNER,
                   horizon_s=cell["arrival_s"]+120., burn_fit=dict(mode="auto", thrust_n=THRUST))


@pytest.mark.parametrize("departure,arrival", [(310., 10575.), (260., 10400.)])
def test_steered_burn_restores_reserve_with_fixed_handles(departure, arrival):
    with closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner:
        before = world.state_rows().copy()
        cell = _candidate(planner, departure, arrival)
        limits = cell["constraint"]
        # The ordinary fixed-direction fit is flyable but spends too much
        # propellant for this request. No active limit should leave it alone.
        free = dict(limits)
        del free["reserve_kg"]
        baseline = _preview(planner, cell, "free", free)
        assert baseline.get("preview_token"), baseline["review"]
        assert 8000.-baseline["review"]["fuel_kg"] < limits["reserve_kg"]
        straight = baseline["preview"]["burn_fit"]
        assert "curve_iterations" not in straight
        assert all(n["direction"]["mode"] == "vector" for n in straight["plan"]["segments"])

        packet = _preview(planner, cell, "reserve", limits)
        report = packet["review"]
        assert packet.get("preview_token"), report
        assert not report["failures"] and report["contact"] is None
        assert report["remaining_kg"] >= report["reserve_kg"] == 1000.
        assert report["position_error_m"] <= limits["position_tolerance_m"]
        assert report["speed_error_m_s"] <= limits["speed_tolerance_m_s"]
        assert report["surface_clearance_m"] > 0. and report["ideal_periapsis_altitude_m"] > 0.
        fit = packet["preview"]["burn_fit"]
        assert fit["curve_iterations"] > 0 and fit["comparison_s"] == arrival
        assert [n["time_s"] for n in fit["ideal"]["nodes"]] == [departure, arrival]
        assert fit["target_delta_v_m_s"] == straight["target_delta_v_m_s"]
        plan = parse_plan(fit["plan"])
        first, last = plan.segments
        assert [first.id, last.id] == ["N01", "N02"]
        assert first.start_s == straight["plan"]["segments"][0]["start_s"]
        assert first.end_s < last.start_s and last.end_s == pytest.approx(arrival, abs=1.e-9)
        for segment in plan.segments:
            assert segment.kind == "burn" and segment.isp_s == 1200.
            assert segment.direction.mode == "curve" and segment.direction.frame == "inertial"
            assert [t for t, _ in segment.direction.keys] == [0., segment.duration_s]
            assert segment.thrust_curve == ((0., THRUST), (segment.duration_s, THRUST))
        used = THRUST*(first.duration_s+last.duration_s)/(G0*1200.)
        assert report["fuel_kg"] == pytest.approx(used, abs=1.e-8)
        assert report["delta_v_m_s"] == pytest.approx(-G0*1200.*math.log1p(-used/12000.), abs=1.e-8)
        assert report["delta_v_m_s"] <= limits["budget_m_s"]
        assert world.time_s == 0. and not world.flight.executions and not world.events
        np.testing.assert_array_equal(world.state_rows(), before)

        if departure == 310.:
            # Exercise the actual scheduler and Jolt through the first burn.
            # The long coast and second burn are covered by full-world preview.
            receipt = command(planner, "confirm", "maneuver.commit", preview_token=packet["preview_token"])
            assert receipt["accepted_nodes"] == ["N01", "N02"]
            assert world.flight.executions[BODY].plan == plan
            world.step(first.start_s+first.duration_s/2.)
            (t0, left), (t1, right) = first.direction.keys
            assert t1 > t0 and math.dist(left, right) > 1.e-6
            middle = np.add(left, right)
            acceleration = world.flight.thrust_accelerations(
                world.time_s, lambda key: world.flight.state(key, world.time_s), 1.)[BODY]
            np.testing.assert_allclose(acceleration/np.linalg.norm(acceleration),
                                       middle/np.linalg.norm(middle), atol=1.e-12, rtol=0.)
            # The default ship has a fixed nozzle. Its actual body orientation
            # must follow the same curve that IAS15 uses for acceleration.
            np.testing.assert_allclose(-axes(world._attitudes[BODY].q)[:, 2],
                                       middle/np.linalg.norm(middle), atol=1.e-10, rtol=0.)
            world.step(first.end_s-world.time_s)
            remaining = 8000.-THRUST*first.duration_s/(G0*first.isp_s)
            assert world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(remaining, abs=1.e-8)
            np.testing.assert_allclose(world.state_rows()[world.bodies[BODY]["index"]],
                                       sample_preview(packet["preview"], BODY, first.end_s, "right"),
                                       atol=1.e-4, rtol=0.)


def test_delta_v_limit_alone_can_request_steering_but_cannot_be_relaxed():
    with closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner:
        cell = _candidate(planner, 310., 10575.)
        # For equal Isp this budget allows the same 7000 kg as a 1000 kg reserve.
        limit = G0*1200.*math.log(12000./5000.)
        limits = dict(cell["constraint"], budget_m_s=limit)
        del limits["reserve_kg"]
        repaired = _preview(planner, cell, "velocity", limits)
        assert repaired.get("preview_token"), repaired["review"]
        assert repaired["preview"]["burn_fit"]["curve_iterations"] > 0
        assert repaired["review"]["delta_v_m_s"] <= limit
        assert repaired["review"]["fuel_kg"] <= 7000.+1.e-8
        rejected = _preview(planner, cell, "impossible", dict(limits, budget_m_s=0.))
        assert not rejected.get("preview_token")
        assert "Δv 超预算" in rejected["review"]["failures"]
        assert not world.flight.executions and not world.events and world.time_s == 0.


def test_unresolved_shortfall_keeps_the_original_failed_preview():
    with closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner:
        cell = _candidate(planner, 260., 9700.)
        free = _preview(planner, cell, "base", dict(cell["constraint"], reserve_kg=0.))
        assert free.get("preview_token")
        blocked = _preview(planner, cell, "limits", cell["constraint"])
        assert not blocked.get("preview_token")
        assert blocked["review"]["failures"] == ["实际点火后余油低于保留量"]
        assert blocked["preview"]["burn_fit"]["plan"] == free["preview"]["burn_fit"]["plan"]
        assert "curve_iterations" not in blocked["preview"]["burn_fit"]
        assert not world.flight.executions and not world.events and world.time_s == 0.
