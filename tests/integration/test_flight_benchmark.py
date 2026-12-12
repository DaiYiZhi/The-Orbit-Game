"""Player authorization, real-time tick boundaries and full KIN1 membership."""
import asyncio
from contextlib import contextmanager
import json
import time

import numpy as np
import pytest

from cde2.game.flight_levels import level_file
from cde2.game.flight_session import FlightSession, LocalFlight
from cde2.game.flight_world import FlightWorld, REALTIME_HZ
from cde2.runtime.state_frame import KinematicFrame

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
    (directory/"index.json").write_text(json.dumps(dict(schema="cde2.flight-levels.v1",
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
