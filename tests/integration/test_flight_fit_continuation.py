"""A cooperative one-turn transfer needs more than five accepted corrections."""
from contextlib import closing

import numpy as np

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_world import FlightWorld
from tests.integration.test_flight_advisor import scan
from tests.integration.test_flight_planner import preview


def test_tighter_rendezvous_tolerance_takes_precedence_over_default_early_exit():
    with closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner:
        _, result = scan(planner, "fine", target_body_id="SC-64", departures_s=[110.], arrivals_s=[7200.],
                         position_tolerance_m=.0001, speed_tolerance_m_s=1.e-7, optimizer=dict(reserve_kg=1000.))
        cell = result["candidate"]
        packet = preview(planner, cell["segments"], constraint=cell["constraint"], target_body_id="SC-64",
                         horizon_s=7320., burn_fit=dict(mode="auto", thrust_n=120000.))
        report = packet["review"]
        assert packet.get("preview_token"), report
        assert report["position_error_m"] <= .0001 and report["speed_error_m_s"] <= 1.e-7
        assert not world.flight.executions and not world.events and world.time_s == 0.


def test_late_departure_velocity_match_continues_without_changing_locked_times():
    with closing(FlightWorld("solar", seed=20261623)) as world, closing(FlightPlanner(world)) as planner:
        before = world.state_rows().copy()
        departure, arrival = 2060., 10687.5
        _, result = scan(planner, "locked", target_body_id="SC-70",
                         departures_s=[departure], arrivals_s=[arrival],
                         optimizer=dict(reserve_kg=1000.))
        cell = result["candidate"]
        assert cell["revolutions"] == 1 and cell["constraint"]["mode"] == "match"
        packet = preview(planner, cell["segments"], constraint=cell["constraint"], target_body_id="SC-70",
                         horizon_s=arrival+120., burn_fit=dict(mode="auto", thrust_n=120000.))
        report = packet["review"]
        assert packet.get("preview_token"), report
        assert not report["failures"] and report["contact"] is None
        assert report["remaining_kg"] >= 1000. and report["surface_clearance_m"] > 0.
        assert report["position_error_m"] < 50. and report["speed_error_m_s"] < .1
        fit = packet["preview"]["burn_fit"]
        assert 5 < fit["iterations"] <= 10
        assert fit["comparison_s"] == arrival
        assert [n["time_s"] for n in fit["ideal"]["nodes"]] == [departure, arrival]
        assert [s["id"] for s in fit["plan"]["segments"]] == ["N01", "N02"]
        assert not world.flight.executions and not world.events and world.time_s == 0.
        np.testing.assert_array_equal(before, world.state_rows())
