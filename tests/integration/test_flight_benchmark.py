"""Player authorization, real-time tick boundaries and full KIN1 membership."""
import asyncio
from contextlib import contextmanager
import json
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_levels import level_file
from the_orbit_game.game.flight_session import FlightSession, LocalFlight
from the_orbit_game.game.flight_world import FlightWorld, REALTIME_HZ
from the_orbit_game.runtime.state_frame import KinematicFrame
from the_orbit_game.maneuvers.model import G0

PAIR = ("SC-01", "SC-02")


@contextmanager
def session_at(path, scene="stress"):
    session = FlightSession(FlightWorld(scene), path)
    try:
        yield session
    finally:
        asyncio.run(session.close())


def command(session, name, request_id="cmd", **params):
    return session.handle(dict(type="command", command=name, request_id=request_id,
                               stream_instance_id=session.world.session_id, **params))


def preview(session):
    world = session.world
    basis = dict(basis_frame_sequence=world.frame, basis_context_revision=world.service.context_revision,
                 origin_revision=world.origin_revision)
    ack = command(session, "flight.benchmark_preview", "review", **basis)
    assert ack.get("queued"), ack
    deadline = time.monotonic()+35
    while time.monotonic() < deadline:
        for result in session.planner.poll():
            if result.get("request_id") == "review" and not result.get("progress"):
                assert result.get("preview_token"), result
                return result
        time.sleep(.005)
    pytest.fail("Benchmark preview did not finish")


def test_stress_metadata_and_interests(tmp_path):
    with session_at(tmp_path) as session:
        world = session.world
        baseline = KinematicFrame.read(session.frame(), 1, 2010)
        assert not baseline.header.get("metadata_delta")
        assert len(baseline.header["attitudes"]) == len(baseline.header["fuel"]) == 2000
        world.point("SC-2000", (1., 0., 0.), sequence=1)
        for _ in range(2):
            frame = KinematicFrame.read(session.frame(), 1, 2010)
            assert frame.header["metadata_delta"] and not frame.header["fuel"]
            assert set(frame.header["attitudes"]) == {"SC-2000"}
            np.testing.assert_array_equal(frame.rows, world.state_rows())
            world.step(.05)
        for invalid in ("SC-01", ["moon"], ["SC-2001"], [None], ["SC-12"]*17):
            with pytest.raises(ValueError):
                command(session, "flight.tracks", ids=invalid)
        command(session, "flight.tracks", ids=["SC-2000", "SC-1000", "SC-1000"])
        assert session.track_ids == ("SC-1000", "SC-2000")
        command(session, "flight.tracks", ids=[])
        assert not session.track_ids
        assert world.flight.sim.N == 2000


def test_regular_flight_does_not_use_benchmark_protocol(tmp_path):
    with session_at(tmp_path, "solar") as session:
        command(session, "flight.roles", pilot=PAIR[0], target_id=PAIR[1])
        for _ in range(2):
            frame = KinematicFrame.read(session.frame(), 1, 110)
            assert not frame.header.get("metadata_delta")
            assert len(frame.header["attitudes"]) == len(frame.header["fuel"]) == 100
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_preview")


def test_fleet_preview_keeps_all_tick_edges_without_changing_propagation(tmp_path, monkeypatch):
    from the_orbit_game.game.flight_fleet_burn import _schedule

    with session_at(tmp_path, "stress-burn") as session:
        world = session.world
        _schedule(world)
        casts = []
        original = world.jolt.shapes

        def capture(keys, owners, rows, start, end):
            casts.append((start, end))
            return original(keys, owners, rows, start, end)

        monkeypatch.setattr(world.jolt, "shapes", capture)
        world.step_window(2., realtime_sweeps=True)
        world.step_window(2.5, realtime_sweeps=True)
        assert casts[0][0] == 0. and casts[-1][1] == 2.5
        assert all(a[1] == b[0] for a, b in zip(casts, casts[1:]))
        assert {i/REALTIME_HZ for i in range(1, 51)} <= {end for _, end in casts}
        with session_at(tmp_path, "stress-burn") as other:
            _schedule(other.world)
            other.world.step_window(2.)
            other.world.step_window(2.5)
            np.testing.assert_array_equal(world.state_rows(), other.world.state_rows())
            assert world.flight.sim.steps_done == other.world.flight.sim.steps_done
            assert world.flight.crafts == other.world.flight.crafts


def test_full_fleet_burn_preview_is_isolated_and_requires_confirmation(tmp_path):
    with session_at(tmp_path, "stress-burn") as session:
        world = session.world
        command(session, "flight.roles", pilot="SC-01", target_id="")
        baseline = world.state_rows().copy()
        result = preview(session)
        expected = 12000.*300/(1200*G0)
        assert result["review"]["reviewed_bodies"] == 1010
        assert result["review"]["completed_ships"] == 1000
        assert result["review"]["fuel_kg"] == pytest.approx(1000*expected)
        assert result["preview"]["coverage_end_s"] == 304
        np.testing.assert_array_equal(world.state_rows(), baseline)
        token = result["preview_token"]
        for invalid in (dict(confirmed=1, preview_token=token), dict(confirmed=True, preview_token="wrong")):
            with pytest.raises(ValueError):
                command(session, "flight.benchmark_start", **invalid)
        assert not command(session, "maneuver.commit", body_id="SC-01", preview_token=token)["ok"]
        assert world.paused and not world.flight.executions and not world.allowed
        assert command(session, "flight.benchmark_start", confirmed=True, preview_token=token)["ok"]
        assert len(world.flight.executions) == 1000 and not world.allowed
        for i in range(42):
            session.trial.step(world, .05, .05)
            if i==38:
                assert not world.flight._forces
        assert len(world.flight._forces) == 1000 and world.flight.node_sequence == 1000
        assert all(n["time_s"] == 2. and n["kind"] == "burn" and n["duration_s"] == 300.
                   and n["reference_body_id"] == world.bodies[n["body_id"]]["primary"] for n in world.flight.nodes)
        frame = KinematicFrame.read(session.frame(), 1, 1010)
        assert frame.header["fleet_burn"]["active_ships"] == 1000
        assert frame.header["fleet_burn"]["fuel_kg"] == pytest.approx(1000*expected/3000)
        # Removing just one engine must fail the entire trial.
        world.flight.abort("SC-1000")
        session.trial.step(world, .05, .05)
        assert world.paused and not session.trial.result["ok"]


def test_short_fleet_burn_measures_only_powered_intervals(tmp_path):
    with session_at(tmp_path, "stress-burn") as session:
        world = session.world
        spec = world.scene["benchmark"]
        spec["burn"].update(at_s=.1, duration_s=1.)
        spec["stop_s"] = 1.2
        command(session, "flight.roles", pilot="SC-01", target_id="")
        cancelled = preview(session)
        session.planner.invalidate()
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_start", confirmed=True, preview_token=cancelled["preview_token"])
        assert not world.flight.executions
        stale = preview(session)
        spec["burn"]["thrust_n"] = 15000
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_start", confirmed=True, preview_token=stale["preview_token"])
        token = preview(session)["preview_token"]
        command(session, "flight.benchmark_start", confirmed=True, preview_token=token)
        for tick in range(1, 25):
            session.trial.step(world, .05, .05)
            assert len(world.flight._forces) == (1000 if 2 <= tick < 22 else 0)
            used = 15000*min(1., max(0., tick/20-.1))/(1200*G0)
            assert all(abs(c.fuel_mass_kg-(8000-used)) < 1.e-8 for c in world.flight.crafts.values())
        record = KinematicFrame.read(session.frame(), 1, 1010).header["benchmark_result"]
        assert world.paused and record["ok"] and record["completed_ships"] == 1000
        assert record["min_active_ships"] == record["peak_active_ships"] == 1000
        assert record["step_ms"]["count"] == 24 and record["burn_step_ms"]["count"] == 20
        assert record["fuel_kg"] == pytest.approx(1000*used)
        assert record["max_fuel_error_kg"] < 1.e-8


def test_port_change_revokes_contact_review(tmp_path):
    with session_at(tmp_path) as session:
        command(session, "flight.roles", pilot=PAIR[0], target_id=PAIR[1])
        result = preview(session)
        session.world.point(PAIR[1], (1., 0., 0.), sequence=1)
        token = result["preview_token"]
        assert not session.planner.lookup(token)
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_start", preview_token=token, confirmed=True, allow_lock=True)
        assert session.world.paused and not session.world.flight.executions


def test_confirmed_2000_ship_rendezvous(tmp_path):
    with session_at(tmp_path) as session:
        world = session.world
        command(session, "flight.roles", pilot=PAIR[0], target_id=PAIR[1])
        initial = KinematicFrame.read(session.frame(), 1, 2010)
        assert initial.header["proximity"]["distance_m"] == pytest.approx(200.)
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_preview", basis_frame_sequence=world.frame-1,
                    basis_context_revision=world.service.context_revision, origin_revision=world.origin_revision)
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_start", confirmed=True, allow_lock=True)
        result = preview(session)
        token = result["preview_token"]
        permission = dict(preview_token=token, confirmed=True, allow_lock=True)
        for invalid in (dict(preview_token=token, confirmed=True), dict(preview_token=token, allow_lock=True),
                        dict(permission, confirmed=1), dict(permission, preview_token="unknown")):
            with pytest.raises(ValueError):
                command(session, "flight.benchmark_start", **invalid)
        assert world.paused and not world.allowed and not world.flight.executions
        assert command(session, "flight.benchmark_start", "start", **permission)["ok"]
        assert not world.paused and session.speed == 1.
        with pytest.raises(ValueError):
            command(session, "flight.benchmark_start", "replay", **permission)
        with pytest.raises(ValueError):
            command(session, "runtime_timing", time_scale=10)
        for tick in range(1, 28*REALTIME_HZ+1):
            assert not world.paused
            session.trial.step(world, 1/REALTIME_HZ, 1/REALTIME_HZ)
            if tick < 19*REALTIME_HZ:
                assert not world.allowed
            if tick == 19*REALTIME_HZ:
                assert frozenset(PAIR) in world.allowed
        assert world.paused and world.time_s == 28.
        final = KinematicFrame.read(session.frame(), 1, 2010)
        assert set(final.header["attitudes"]) == set(PAIR)
        assert set(final.header["fuel"]) == {PAIR[0]}
        assert final.header["proximity"]["locked"]
        stats = final.header["benchmark_result"]
        assert stats["ok"] and stats["ships"] == 2000 and stats["reviewed_bodies"] == 2010
        assert stats["nodes"] == ["approach", "brake"]
        assert stats["step_ms"]["count"] == 560
        assert stats["windows_ms"]["jolt"]["count"] >= 560
        assert stats["event"]["source"] == "Jolt" and stats["event"]["shapes"] == ["A1", "A1"]
        assert [e for e in world.events if e["kind"] in ("contact", "locked")] == [stats["event"]]
        assert stats["event"]["time_s"] == pytest.approx(25.98457, abs=.001)
        assert stats["contact_error_ms"] < .1
        assert stats["fuel_kg"] == pytest.approx(result["review"]["fuel_kg"])


def test_personal_json_controls_the_flight_without_changing_the_builtin(tmp_path):
    directory = tmp_path/"levels"
    directory.mkdir()
    spec = json.loads(level_file("stress.json").read_text(encoding="utf-8"))["benchmark"]
    spec.update(plan_id="small-trial", stop_s=27.25, forecast_s=80, arm_after="terminal")
    spec["burns"][0].update(id="start")
    spec["burns"][1].update(id="terminal")
    spec["camera"] = [spec["camera"][0], spec["camera"][-1]]
    custom = dict(extends="stress.json", id="club", count=5, prefix="LAB-",
                  pilot="LAB-03", target="LAB-04", pair=dict(indices=[3, 4], names=["A", "B"],
                  altitude_km=420, separation_m=200, tilt_deg=0), benchmark=spec,
                  regions=[dict(primary="earth", count=5, altitude_range_km=[600, 2000])])
    (directory/"index.json").write_text(json.dumps(dict(schema="the_orbit_game.flight-levels.v1",
        scenes=["trial.json"])), encoding="utf-8")
    path = directory/"trial.json"
    path.write_text(json.dumps(custom), encoding="utf-8")
    host = LocalFlight(tmp_path, data_root=tmp_path)
    assert not host.level_errors
    # A running window must keep the same validated definition as its menu.
    path.write_text("{}", encoding="utf-8")
    session = FlightSession(FlightWorld("club", scenes=host.scenes), tmp_path)
    try:
        world = session.world
        command(session, "flight.roles", pilot="LAB-03", target_id="LAB-04")
        result = preview(session)
        assert result["plan_id"] == "small-trial"
        command(session, "flight.benchmark_start", "start", preview_token=result["preview_token"],
                confirmed=True, allow_lock=True)
        assert session.horizon == 80.
        for _ in range(545):
            session.trial.step(world, .05, .05)
        record = session.trial.result
        assert world.paused and record["ok"] and record["sim_s"] == 27.25
        assert record["scene_id"] == "club" and len(record["scene_sha256"]) == 64
        assert record["nodes"] == ["start", "terminal"] and record["ships"] == 5
        assert set(record["event"]["bodies"]) == {"LAB-03", "LAB-04"}
        assert next(s for s in host.scenes if s["id"] == "stress")["benchmark"]["stop_s"] == 28
    finally:
        asyncio.run(session.close())
