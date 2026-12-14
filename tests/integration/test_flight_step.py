"""Authoritative paused flight, bounded replay transfer and cancellation."""
import asyncio
import time

from aiohttp import ClientSession, WSMsgType
import pytest

from the_orbit_game.game.flight_session import FlightSession, LocalFlight
from the_orbit_game.game.flight_window import impulse
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.runtime.state_frame import KinematicFrame, MAGIC


def command(session, name="flight.step", **values):
    w = session.world
    packet = dict(type="command", command=name, request_id="seek", stream_instance_id=w.session_id,
                  basis_frame_sequence=w.frame, basis_context_revision=w.service.context_revision,
                  origin_revision=w.origin_revision, duration_s=60.)
    return session.handle({**packet, **values})


def test_step_reuses_one_reader_and_drains_it_on_disconnect(tmp_path, monkeypatch):
    async def exercise():
        session = FlightSession(FlightWorld(), tmp_path)
        queue = asyncio.Queue()
        readers = []
        class Socket:
            async def receive(self):
                readers.append(asyncio.current_task())
                return await queue.get()
        ws = Socket()
        async def run(_):
            assert command(session, duration_s=86400.)["ok"]
            for _ in range(4):
                assert await session._receive(ws, .01) is None
            assert len(readers) == 1
            session.outstanding = 5
            queue.put_nowait("ack")
            assert await session._receive(ws, .5) == "ack"
            session.outstanding = None
            assert await session._receive(ws, .01) is None
            raise ConnectionResetError
        monkeypatch.setattr(session, "_run", run)
        try:
            with pytest.raises(ConnectionResetError):
                await session.run(ws)
            assert len(readers) == 2 and readers[1].cancelled()
            assert session._step_receive is None
        finally:
            await session.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("preview", [True, False])
def test_cancel_after_native_windows_keeps_only_live_progress(tmp_path, preview):
    session = FlightSession(FlightWorld(), tmp_path)
    w = session.world
    try:
        assert command(session, "flight.step_preview" if preview else "flight.step", duration_s=86400.)["ok"]
        world = session.stepping.preview or w
        while world.time_s < 90. and not session.stepping.reason:
            session._step_window()
        assert 90. <= world.time_s <= 360.
        assert command(session, "flight.cancel_step", step_id="seek")["ok"]
        assert session.stepping.reason == "canceled"
        assert w.time_s == (0. if preview else world.time_s)
        assert not w.events and w.paused
    finally:
        asyncio.run(session.close())


def test_step_requires_current_pause_and_excludes_changes(tmp_path):
    session = FlightSession(FlightWorld("stress"), tmp_path)
    w = session.world
    try:
        for duration in (True, "10", None, 0, -1, float("nan"), float("inf"), w.end_s+1):
            with pytest.raises(ValueError):
                command(session, duration_s=duration)
        for field in ("basis_frame_sequence", "basis_context_revision", "origin_revision"):
            with pytest.raises(ValueError):
                command(session, **{field: -1})
        w.paused = False
        with pytest.raises(ValueError):
            command(session)
        w.paused = True
        w.service.previews["old"] = {}
        assert command(session)["ok"]
        assert not w.service.previews and not w.time_s and session.commands.stepping
        for name in ("runtime_timing", "flight.point", "flight.step", "flight.cancel_step",
                     "flight.benchmark_preview", "maneuver.preview", "future_settings"):
            with pytest.raises(ValueError):
                command(session, name, paused=False, step_id="wrong")
        assert w.paused and session.stepping.request_id == "seek"
        assert command(session, "flight.cancel_step", step_id="seek")["ok"]
    finally:
        asyncio.run(session.close())


@pytest.mark.parametrize("cancel", [False, True])
def test_preview_then_step_preserves_live_ledger_and_basis(tmp_path, cancel):
    class Output:
        def __init__(self):
            self.frames = []
            self.done = []

        async def send_str(self, message):
            pass

        async def send_json(self, packet):
            if packet["type"] == "flight.step_preview_done":
                self.done.append(packet)

        async def send_bytes(self, payload):
            self.frames.append(KinematicFrame.read(payload, 1, 110).header)

    async def run():
        w = FlightWorld("solar")
        session = FlightSession(w, tmp_path)
        out = Output()
        try:
            body = "SC-37"
            plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="preview", revision=1,
                        body_id=body, scene_frame=w.axes,
                        segments=[impulse("first", .25, [1., 0., 0.], 1200.),
                                  impulse("later", .75, [0., 1., 0.], 1200.)])
            w.flight.schedule(parse_plan(plan), 0.)
            before = w.state_rows().copy()
            fuel = w.flight.crafts[body].fuel_mass_kg
            frame = w.frame
            revision = w.service.context_revision
            assert command(session, "flight.step_preview", duration_s=1.)["ok"]
            preview = session.stepping.preview
            assert preview.flight is not w.flight and preview.jolt is not w.jolt
            assert preview._attitudes[body] is not w._attitudes[body]
            while session.stepping:
                session._step_window()
                await session.publish(out)
                if session.outstanding is not None:
                    session.handle(dict(type="kinematic_received", stream_instance_id=w.session_id,
                                        frame_sequence=session.outstanding))
                if cancel and session.stepping and preview.time_s>=.4:
                    command(session, "flight.cancel_step", step_id="seek")
                    await session.publish(out)
            assert out.done[0]["reason"] == ("canceled" if cancel else "completed")
            assert out.frames and all(p["preview_only"] and p["step_id"] == "seek" for p in out.frames)
            assert preview.jolt is None and preview.flight.crafts[body].fuel_mass_kg < fuel
            assert w.frame == frame and w.service.context_revision == revision and w.time_s == 0.
            assert w.paused and (before == w.state_rows()).all() and not w.events
            assert not w.flight.executions[body].applied and w.flight.crafts[body].fuel_mass_kg == fuel
            if cancel:
                return
            assert out.frames[-1]["t"] == 1.
            assert command(session, duration_s=.537, request_id="stop")["ok"]
            while not session.stepping.reason:
                session._step_window()
            assert w.paused and w.time_s == .537 and w.flight.executions[body].applied == {"first"}
            assert preview.flight.crafts[body].fuel_mass_kg < w.flight.crafts[body].fuel_mass_kg < fuel
        finally:
            await session.close()

    asyncio.run(run())


@pytest.mark.parametrize("reason,duration", [("canceled", 60), ("completed", 60), ("coverage_end", 86400)])
def test_solar_step_replay_over_socket(tmp_path, reason, duration):
    async def exercise(ws, secret):
        await ws.send_json(dict(auth=secret, scene="solar"))
        initial = final = None
        replies = []
        progress = []
        samples = []
        async for msg in ws:
            if msg.type == WSMsgType.TEXT:
                packet = msg.json()
                kind = packet["type"]
                assert kind != "flight.error", packet
                if kind == "command_ack":
                    assert packet["ok"], packet
                    replies.append(packet["command"])
                elif kind == "flight.step_progress":
                    assert packet["request_id"] == "jump"
                    progress.append(packet["time_s"])
                elif kind == "flight.step_done":
                    assert packet["ok"] and packet["request_id"] == "jump", packet
                    assert final and final["t"] == packet["time_s"] and "metadata_delta" not in final
                    assert len(final["fuel"]) == len(final["attitudes"]) == 100
                    assert packet["stream_instance_id"] == initial["stream_instance_id"]
                    assert packet["reason"] == reason
                    if reason == "canceled":
                        assert replies == ["flight.step", "flight.cancel_step"]
                        assert samples == [final["t"]] == [.5]
                    elif reason == "completed":
                        assert final["t"] == duration and samples == [i/2 for i in range(1, 120)]
                    else:
                        assert replies == ["flight.step"]
                        assert final["t"] == 86400.
                        assert samples == list(range(360, 86400, 360))
                        assert progress == sorted(progress) and progress
                        print(f"solar 100 ships: 1 day in {time.monotonic()-start:.3f}s, "
                              f"{len(samples)} replay frames and full terminal KIN1")
                    return
                continue
            assert msg.type == WSMsgType.BINARY
            if not msg.data.startswith(MAGIC):
                assert not replies  # No forecast packets while stepping.
                continue
            frame = KinematicFrame.read(msg.data, 1, 110).header
            stream = frame["stream_instance_id"]
            received = dict(type="kinematic_received", stream_instance_id=stream,
                            frame_sequence=frame["frame_sequence"])
            if initial is None:
                initial = frame
                start = time.monotonic()
                await ws.send_json(received)
                await ws.send_json(dict(type="command", command="flight.step", request_id="jump",
                    stream_instance_id=stream, duration_s=duration,
                    basis_frame_sequence=initial["frame_sequence"], basis_context_revision=initial["context_revision"],
                    origin_revision=initial["origin_revision"]))
                continue
            if "step_id" in frame:
                assert frame["step_id"] == "jump" and frame["metadata_delta"]
                assert not frame["attitudes"] and not frame["fuel"]
                assert frame["pair_delta"]["ids"] == ["SC-01", "SC-02"]
                samples.append(frame["t"])
                if reason == "canceled":
                    # Cancel before returning credit. The complete terminal
                    # frame must wait for the outstanding sample's ACK.
                    await ws.send_json(dict(type="command", command="flight.cancel_step", request_id="cancel",
                                            stream_instance_id=stream, step_id="jump"))
            else:
                assert final is None
                final = frame
            await ws.send_json(received)
        pytest.fail("Step ended without a terminal packet")

    async def run():
        host = LocalFlight(tmp_path)
        env = await host.start()
        try:
            async with ClientSession() as client:
                url = f"ws://127.0.0.1:{env['THE_ORBIT_GAME_FLIGHT_PORT']}/flight"
                async with client.ws_connect(url, max_msg_size=32*1024*1024) as ws:
                    await asyncio.wait_for(exercise(ws, env["THE_ORBIT_GAME_FLIGHT_KEY"]), 240.)
        finally:
            await host.close()

    asyncio.run(run())


@pytest.mark.parametrize("fail", [False, True])
def test_step_continues_after_contact_but_stops_on_query_error(tmp_path, monkeypatch, fail):
    w = FlightWorld()
    session = FlightSession(w, tmp_path)
    try:
        body = "SC-01"
        fuel = w.flight.crafts[body].fuel_mass_kg
        correction = w.proximity(body, "SC-02")["suggested_mm_s"]
        correction[2] = 60.
        delta = w.translation(body, "SC-02", correction)
        plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="trim", revision=1, body_id=body,
                    scene_frame=w.axes, segments=[impulse("approach", .123, delta, 1200.),
                                                   impulse("later", 11., [.1, 0., 0.], 1200.)])
        w.flight.schedule(parse_plan(plan), 0.)
        w.point("SC-37", [0., 1., 0.], sequence=1)
        assert command(session)["ok"]
        step = session.stepping
        while not session.dirty:
            session._step_window()
        assert w.time_s == .5 and not step.reason
        sample = KinematicFrame.read(session.frame(step_id=step.request_id), 1, 110).header
        assert sample["fuel"][body] < fuel and list(sample["attitudes"]) == ["SC-37"]
        if fail:
            def timeout(*args):
                raise TimeoutError("Jolt review failed")
            monkeypatch.setattr(w.jolt, "shapes", timeout)
        while not step.reason:
            session._step_window()
        assert w.paused
        if fail:
            assert w.flight.executions[body].applied == {"approach"}
            assert step.reason == "error" and step.error == "Jolt review failed" and w.time_s == .5
        else:
            assert step.reason == "completed" and w.time_s == 60.
            assert w.flight.executions[body].applied == {"approach", "later"}
            contacts = [e for e in w.events if e["kind"] == "contact"]
            assert len(contacts) == 1 and contacts[0]["source"] == "Jolt"
            assert contacts[0]["time_s"] < 11.
    finally:
        asyncio.run(session.close())
