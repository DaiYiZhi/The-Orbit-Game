"""Local performance follows the current craft ledger, including sparse KIN1 frames."""
import asyncio
import math

import numpy as np
import pytest

from the_orbit_game.game import flight_session
from the_orbit_game.game.flight_attitude import axes, product, rotation
from the_orbit_game.game.flight_fleet_burn import _schedule
from the_orbit_game.game.flight_geometry import SweepLayout, fuel_tracks
from the_orbit_game.game.flight_ship import MassProfile
from the_orbit_game.game.flight_world import FlightWorld, scene_index
from the_orbit_game.game.flight_performance import angular_acceleration, performance
from the_orbit_game.game.flight_window import impulse
from the_orbit_game.maneuvers.model import G0, SCHEMA, parse_plan
from the_orbit_game.runtime.state_frame import KinematicFrame
from tests.integration.test_flight_benchmark import command, session_at
from tests.integration.test_flight_burn_fit import BODY, commit, draft, review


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
        assert init["ship_types"]["flight"]["display_radius_m"] == 14.8
        assert world.bodies["SC-01"]["radius"] == 14.5 and world.bodies["SC-2000"]["radius"] == 5.
        assert world.bodies["SC-2000"]["port"] is None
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


def test_v2_axis_limits_and_physical_sweeps(tmp_path):
    with session_at(tmp_path, "ferry") as session:
        w = session.world
        command(session, "flight.roles", pilot="SC-02", target_id="SC-01")
        assert session.catalogue()["ship_types"]["ferry-twin"]["dimensions_m"]["length"] == 15.5
        h = _frame(session)
        p = h["pilot_performance"]
        assert p["com_body_m"] == h["attitudes"]["SC-02"]["com_body_m"] == [0., 0., 1.]
        assert p["tank_mass_kg"] == {"fore":4000., "aft":4000.}
        q = w._attitudes["SC-02"].q
        goal = product(q, rotation([1.,0.,0.], math.pi/2))
        w.point("SC-02", q=goal, sequence=1)
        pose = w._attitudes["SC-02"]
        duration = p["pitch_90_s"]
        assert pose.program.end == pytest.approx(duration)
        w.step(duration/2.)
        assert math.hypot(*pose.omega) == pytest.approx(20000./192000.*duration/2.)
        w.step(duration/2.+1e-6)
        assert pose.program is None
        np.testing.assert_allclose(pose.q, goal, atol=1e-12)
        w.point("SC-02", q=product(goal, rotation([0.,0.,1.], math.pi/2)), sequence=2)
        assert w._attitudes["SC-02"].program.end == pytest.approx(2.*math.sqrt(math.pi/2*48000./8000.))
        # The collision sphere tracks O, while the position row tracks COM.
        w.step(.1)
        layout = w._shapes[1]
        index = w.bodies["SC-01"]["index"]
        np.testing.assert_allclose(layout.offsets[index], -axes(w._attitudes["SC-01"].q)[:,2])
        assert _frame(session)["pilot_performance"]["fuel_mass_kg"] == 8000.


def test_v2_isolated_fit_live_burn_and_ship_independence(tmp_path):
    scene = next(s for s in scene_index() if s["id"] == "ferry")
    scene.update(count=4, ship_type="ferry-twin")
    w = FlightWorld(scenes=[scene])
    session = flight_session.FlightSession(w, tmp_path)
    try:
        assert w.bodies[BODY]["hardware"] is w.bodies["SC-04"]["hardware"]
        command(session, "flight.roles", pilot=BODY, target_id="")
        old = _frame(session)["pilot_performance"]
        proposal = draft(w, thrust=120000.)
        packet = review(session.planner, proposal)
        assert packet.get("preview_token"), packet.get("error", packet.get("review"))
        assert _frame(session)["pilot_performance"] == old
        assert commit(w, session.planner, packet)["ok"]
        w.step(360.)
        p = _frame(session)["pilot_performance"]
        final = next(c for c in packet["preview"]["crafts"] if c["body_id"]==BODY)
        assert p["fuel_mass_kg"] == pytest.approx(final["fuel_mass_kg"])
        assert p["tank_mass_kg"]["fore"] < 4000. == p["tank_mass_kg"]["aft"]
        assert p["com_body_m"][2] > old["com_body_m"][2]
        assert p["pitch_90_s"] < old["pitch_90_s"]
        assert w.flight.crafts["SC-04"].fuel_mass_kg == 8000.
    finally:
        asyncio.run(session.close())


def test_v2_fleet_coast_does_not_resample_idle_hulls(tmp_path, monkeypatch):
    scene = next(s for s in scene_index() if s["id"]=="stress")
    scene.update(ship_type="ferry-twin", ship_types={"SC-01":"flight", "SC-02":"flight"})
    w = FlightWorld(scenes=[scene])
    session = flight_session.FlightSession(w, tmp_path)
    try:
        command(session, "flight.roles", pilot="SC-37", target_id="")
        assert len(session.catalogue()["ship_types"]) == 2
        full = _frame(session)
        assert len(full["attitudes"]) == 2000
        def unexpected(*args):
            pytest.fail("Idle mass properties must stay cached")
        monkeypatch.setattr(MassProfile, "center", unexpected)
        monkeypatch.setattr(MassProfile, "at", unexpected)
        for _ in range(3):
            w.step(.05)
            frame = _frame(session)
            assert not frame["attitudes"] and not frame["fuel"]
            assert frame["pilot_performance"] == full["pilot_performance"]
    finally:
        asyncio.run(session.close())


def test_detailed_burn_batches_keep_independent_hull_positions_and_sparse_frames(tmp_path):
    scene = next(s for s in scene_index() if s["id"]=="stress-burn")
    scene.update(ship_type="ferry-twin", count=12)
    for region in scene["regions"]:
        region["count"] = 3
    w = FlightWorld(scenes=[scene])
    session = flight_session.FlightSession(w, tmp_path)
    try:
        _schedule(w)
        _frame(session)
        w.step(2.1)
        h = _frame(session)
        update, = h["com_updates"]
        assert len(update["slots"]) == len(h["fuel"]) == 12 and not h["attitudes"]
        layout = w._shapes[1]
        assert len(layout.batch.rows) == 12 and len(layout.batch.pinned) == 12
        zeros = np.zeros((len(w.bodies), 3))
        elapsed = w.time_s-layout.epoch
        rows = layout.rows(zeros, zeros, [], w._attitudes, 0., elapsed)
        for k, (profile, parts) in layout.mounts.items():
            slot = parts[0][0]
            com = profile.center(w.flight.crafts[k].fuel_mass_kg)
            assert update["com_body_m"] == pytest.approx(com)
            assert rows[slot, 0] == 10.
            np.testing.assert_allclose(rows[slot, 4:7], -axes(w._attitudes[k].q) @ com, atol=1e-13)
        # One manual slew uses a timed arc inside the same batch. Only this
        # ship's pose is resent, and none of the other bindings are rebuilt.
        batch = layout.batch
        w.point("SC-01", axes(w._attitudes["SC-01"].q)[:, 1], sequence=1)
        w.step(.05)
        h = _frame(session)
        assert set(h["attitudes"]) == {"SC-01"} and len(h["com_updates"][0]["slots"]) == 11
        assert layout.batch is batch and len(batch.fixed_q) == 11
        assert batch.parts["SC-01"][0].count > 0 and not batch.rotating
    finally:
        asyncio.run(session.close())


def test_v2_switch_and_impulse_are_distinct_sweep_boundaries(tmp_path):
    with session_at(tmp_path, "ferry") as session:
        w = session.world
        key = "SC-02"
        mount = w._shapes[1].mounts[key]
        profile = mount[0]
        local = SweepLayout([0], [10.], {key:(profile, [(0,np.zeros(3))])})
        burn = dict(id="burn", kind="burn", start_s=1., duration_s=500., isp_s=1200.,
                    direction=dict(mode="vector", vector=[0.,1.,0.]),
                    thrust_curve=[dict(t_s=t, thrust_n=120000.) for t in (0.,500.)])
        proposed = dict(body_id=key, effective_time_s=0., plan=dict(
            schema=SCHEMA, id="trial", body_id=key, scene_frame=w.axes, segments=[burn]))
        tracks = fuel_tracks(w.flight, local.mounts, proposed)
        times = {0., 505.}
        local.prepare(w._attitudes, {key:8000.}, tracks, times, 0., 0., 505.)
        switch = 1.+4000.*G0*1200./120000.
        assert sorted(times) == pytest.approx([0., 1., switch, 501., 505.])
        zeros = np.zeros((1,3))
        direction = -axes(w._attitudes[key].q)[:,2]
        positions = local.rows(zeros, zeros, [], {}, 1., switch)
        np.testing.assert_allclose(positions[0,1:4], direction)
        np.testing.assert_allclose(positions[0,4:], 2.*direction)
        proposed["plan"]["segments"] = [impulse("kick", 2., [0., 100., 0.], 1200.)]
        tracks = fuel_tracks(w.flight, local.mounts, proposed)
        times = {0., 4.}
        local.prepare(w._attitudes, {key:8000.}, tracks, times, 0., 0., 4.)
        assert times == {0., 2., 4.}
        before = local.rows(zeros, zeros, [], {}, 0., 2.)
        after = local.rows(zeros, zeros, [], {}, 2., 4.)
        np.testing.assert_allclose(before[0,4:], direction)
        assert math.hypot(*after[0,1:4]) > 1.
        assert w.flight.crafts[key].fuel_mass_kg==8000. and not w.flight.executions
