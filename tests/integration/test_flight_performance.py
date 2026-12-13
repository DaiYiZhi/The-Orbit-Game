"""Local performance follows the current craft ledger, including sparse KIN1 frames."""
import math

import pytest

from cde2.game import flight_session
from cde2.game.flight_performance import angular_acceleration, performance
from cde2.game.flight_window import impulse
from cde2.maneuvers.model import G0, SCHEMA, parse_plan
from cde2.runtime.state_frame import KinematicFrame
from tests.integration.test_flight_benchmark import command, session_at


def _frame(session):
    return KinematicFrame.read(session.frame(), 1, len(session.world.bodies)).header


def test_instantaneous_limits_use_live_mass_and_stop_at_empty():
    hardware = dict(thrust_n=60000., isp_s=800., turn_deg_s=7., dry_mass_kg=777., fuel_mass_kg=999.)
    assert angular_acceleration(hardware, 300.) is None
    assert performance(hardware, 700., 300.)["inertia_kg_m2"] is None
    hardware.update(torque_nm=480., dry_inertia_kg_m2=1200., fuel_inertia_m2=4.)
    values = performance(hardware, 700., 300.)
    assert values["mass_kg"] == 1000.
    assert values["max_acceleration_m_s2"] == 60.
    assert values["inertia_kg_m2"] == 2400.
    assert angular_acceleration(hardware, 300.) == values["angular_acceleration_rad_s2"] == .2
    assert values["mass_flow_kg_s"] == pytest.approx(60000./(800.*G0))
    assert values["full_thrust_duration_s"] == pytest.approx(300.*800.*G0/60000.)
    assert values["remaining_delta_v_m_s"] == pytest.approx(800.*G0*math.log(1000./700.))
    empty = performance(hardware, 700., 0.)
    assert empty["mass_kg"] == 700. and empty["inertia_kg_m2"] == 1200.
    assert empty["angular_acceleration_rad_s2"] == .4
    assert empty["mass_flow_kg_s"] == empty["full_thrust_duration_s"] == 0.
    assert empty["max_acceleration_m_s2"] == empty["remaining_delta_v_m_s"] == 0.
    assert performance(hardware, 1.e9, 1.e-12)["remaining_delta_v_m_s"] > 0.


def test_performance_updates_after_executed_impulse_and_query_is_read_only(tmp_path):
    with session_at(tmp_path, "solar") as session:
        world = session.world
        pilot = "SC-37"
        command(session, "flight.roles", pilot=pilot, target_id="")
        craft = world.flight.crafts[pilot]
        hardware = world.bodies[pilot]["hardware"]
        old = _frame(session)["pilot_performance"]
        assert old["body_id"] == pilot and old["fuel_mass_kg"] == craft.fuel_mass_kg
        assert old["mass_kg"] == craft.dry_mass_kg+craft.fuel_mass_kg
        assert old["max_acceleration_m_s2"] == hardware["thrust_n"]/old["mass_kg"]
        plan = parse_plan(dict(schema=SCHEMA, id="sample", body_id=pilot, scene_frame=world.axes,
                               segments=[impulse("N01", 0., [0., 3., 0.], hardware["isp_s"])]))
        world.flight.schedule(plan, world.time_s)
        world.step(.05)
        frame = _frame(session)
        current = frame["pilot_performance"]
        assert current["fuel_mass_kg"] == frame["fuel"][pilot] < old["fuel_mass_kg"]
        assert current["max_acceleration_m_s2"] > old["max_acceleration_m_s2"]
        assert current["full_thrust_duration_s"] < old["full_thrust_duration_s"]
        assert old["remaining_delta_v_m_s"]-current["remaining_delta_v_m_s"] == pytest.approx(3.)
        session.dirty = False
        response = command(session, "flight.performance", "now")
        assert response["ok"] and response["request_id"] == "now"
        assert response["frame_sequence"] == frame["frame_sequence"] and response["t"] == frame["t"]
        assert response["performance"] == current
        other = command(session, "flight.performance", body_id="SC-64")["performance"]
        assert other["body_id"] == "SC-64" and other["fuel_mass_kg"] == frame["fuel"]["SC-64"]
        for bad in ["earth", "missing", None, ["SC-37"]]:
            with pytest.raises(ValueError):
                command(session, "flight.performance", body_id=bad)
        assert not session.dirty and session.pilot == pilot and world.frame == frame["frame_sequence"]
        assert world.time_s == frame["t"] and world.paused


def test_fleet_catalogue_deduplicates_hardware_and_only_pilot_is_sampled(tmp_path, monkeypatch):
    with session_at(tmp_path) as session:
        world = session.world
        calls = []

        def sample(hardware, dry_mass_kg, fuel_mass_kg):
            calls.append(hardware)
            return performance(hardware, dry_mass_kg, fuel_mass_kg)

        monkeypatch.setattr(flight_session, "performance", sample)
        init = session.catalogue()
        assert set(init["ship_types"]) == {world.bodies[k]["ship_type"] for k in world.flight.crafts}
        assert len(init["ship_types"]) < len(world.flight.crafts)
        for row in init["bodies"]:
            tags = row["tags"]
            if tags["dynamic"]:
                kind = tags["ship_type"]
                assert init["ship_types"][kind]["turn_deg_s"] == world.bodies[row["body_id"]]["hardware"]["turn_deg_s"]
            else:
                assert "ship_type" not in tags
        assert "pilot_performance" not in _frame(session) and not calls
        for ship in ("SC-01", "SC-2000"):
            command(session, "flight.roles", pilot=ship, target_id="")
            frame = _frame(session)
            assert frame["metadata_delta"] and frame["fuel"] == {}
            assert frame["pilot_performance"]["body_id"] == ship
            assert frame["pilot_performance"]["ship_type"] == world.bodies[ship]["ship_type"]
            assert len(calls) == 1 and calls.pop() is world.bodies[ship]["hardware"]
        command(session, "flight.roles", pilot="", target_id="")
        assert "pilot_performance" not in _frame(session) and not calls
