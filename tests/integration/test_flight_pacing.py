"""Local Godot wall clock, authoritative KIN1 stream and Rail exhaustion."""
import asyncio
import json
import time
from unittest.mock import AsyncMock

from aiohttp import ClientSession, WSMsgType
import pytest

from the_orbit_game.game.flight_session import FlightClock, FlightSession, LocalFlight
from the_orbit_game.game.flight_world import FlightWorld, REALTIME_HZ
from the_orbit_game.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX
from the_orbit_game.runtime.state_frame import KinematicFrame


def test_fleet_state_published_once_for_cutoff_and_event_only_abort(tmp_path, monkeypatch):
    from the_orbit_game.game.flight_fleet_burn import _schedule

    async def exercise():
        session = FlightSession(FlightWorld("stress-burn"), tmp_path)
        world = session.world
        ws = AsyncMock()
        # Leave KIN1 credit outstanding. State and events use their own stream.
        session.outstanding = world.frame
        monkeypatch.setattr(session.future, "request", lambda *_: True)

        async def publish():
            ws.send_str.reset_mock()
            await session.publish(ws)
            packets = [json.loads(c.args[0]) for c in ws.send_str.call_args_list]
            state, = [p for p in packets if p["type"] == "maneuver_state"]
            assert state["context_revision"] == world.service.context_revision
            assert state["motion_revision"] == world.motion_revision
            assert state["origin_revision"] == world.origin_revision
            assert packets[-1] is state
            return state, [p for p in packets if p["type"] == "maneuver_event"]

        try:
            world.scene["benchmark"]["burn"].update(at_s=.25, duration_s=.25)
            _schedule(world)
            world.step(.25)
            state, nodes = await publish()
            assert len(nodes) == 1000 and all(p["status"] == "executed" for p in nodes)
            assert len(state["crafts"]) == 1000
            generation = session.generation
            world.flight.abort("SC-01")
            state, events = await publish()
            assert session.generation == generation and len(events) == 1
            assert events[0]["body_id"] == "SC-01" and events[0]["status"] == "aborted"
            assert next(c for c in state["crafts"] if c["body_id"] == "SC-01")["status"] == "aborted"
            world.step(.25)
            # A concurrent CLI receipt belongs to this batch as well.
            cli = session.planner.cli
            cli.outbox.append(cli._packet(dict(command="maneuver.status", request_id="cli-status")))
            state, events = await publish()
            assert session.generation != generation and len(events) == 999
            assert sum(json.loads(c.args[0]).get("request_id") == "cli-status"
                       for c in ws.send_str.call_args_list) == 1
            assert all(p["status"] == "completed" for p in events)
            assert sum(c["status"] == "completed" for c in state["crafts"]) == 999
            ws.send_str.reset_mock()
            await session.publish(ws)
            ws.send_str.assert_not_awaited()
        finally:
            await session.close()

    asyncio.run(exercise())


def test_fleet_preview_replacement_and_invalidation_reply_once(tmp_path, monkeypatch):
    from the_orbit_game.game import flight_fleet_burn

    class Job:
        def __init__(self, *args, **kwargs):
            self.result = None
            self.closed = False

        def poll(self):
            return None if self.closed else self.result

        def close(self):
            self.closed = True

    monkeypatch.setattr(flight_fleet_burn, "PredictionJob", Job)
    session = FlightSession(FlightWorld("stress-burn"), tmp_path)
    planner, world = session.planner, session.world

    def request(key):
        ack = session.handle(dict(type="command", command="flight.benchmark_preview", request_id=key,
            stream_instance_id=world.session_id, basis_frame_sequence=world.frame,
            basis_context_revision=world.service.context_revision, origin_revision=world.origin_revision))
        assert ack["queued"] and "preview_token" not in ack
        return planner.fleet_preview.job

    def cancelled(key):
        packet, = planner.poll()
        assert packet["request_id"] == key and packet["code"] == "preview_superseded"
        assert not packet["ok"] and "preview_token" not in packet
        assert not planner.poll()

    try:
        session.handle(dict(type="command", command="flight.roles", request_id="roles",
                            stream_instance_id=world.session_id, pilot="SC-01", target_id=""))
        first = request("first")
        assert request("first") is first
        second = request("second")
        assert first.closed
        cancelled("first")
        planner.invalidate()
        planner.invalidate()
        assert second.closed
        cancelled("second")
        request("failure").result = dict(ok=False, code="prediction_failed", error="failed")
        failure, = planner.poll()
        assert failure["code"] == "prediction_failed"
        request("success").result = dict(ok=True, preview=dict(complete=True, review={}))
        success, = planner.poll()
        assert success["preview_token"]
        planner.invalidate()
        assert not planner.poll() and not world.flight.executions
    finally:
        asyncio.run(session.close())


def test_fleet_surface_events_reach_the_live_socket_once_and_kinematics_continue(tmp_path, monkeypatch):
    from the_orbit_game.game import flight_world

    deploy = flight_world.deploy

    def low_pass(scene, table, **kwargs):
        bodies, ships, poses = deploy(scene, table, **kwargs)
        # All 1000 hulls reach the surface in the same 50 ms tick. Keep
        # them laterally separated so there are no hull-to-hull events.
        for i, ship in enumerate(ships):
            ship["state"][:] = [bodies["earth"]["radius"]+105., 0., 12.*(i-500), -210., 6500., 0.]
        return bodies, ships, poses
    monkeypatch.setattr(flight_world, "deploy", low_pass)

    async def exercise(ws, secret):
        await ws.send_json(dict(auth=secret, scene="stress-burn"))
        stream = None
        events = []
        async for message in ws:
            if message.type == WSMsgType.TEXT:
                packet = message.json()
                assert packet["type"] != "flight.error", packet
                if packet["type"] == "runtime_timing" and stream:
                    assert not packet["paused"]
                if packet["type"] == "flight.event":
                    assert packet["stream_instance_id"] == stream
                    events.append(packet["event"])
                continue
            if message.data.startswith(FUTURE_MAGIC_V2):
                continue
            frame = KinematicFrame.read(message.data, 1, 1010).header
            await ws.send_json(dict(type="kinematic_received", stream_instance_id=frame["stream_instance_id"],
                                    frame_sequence=frame["frame_sequence"]))
            if stream is None:
                stream = frame["stream_instance_id"]
                await ws.send_json(dict(type="command", command="runtime_timing", request_id="resume",
                                        stream_instance_id=stream, time_scale=10, paused=False))
            elif frame["t"] >= 2.:
                assert [event["sequence"] for event in events] == list(range(1, 1001))
                assert {event["bodies"][1] for event in events} == {f"SC-{i:02}" for i in range(1, 1001)}
                for event in events:
                    assert event["kind"] == "contact" and event["source"] == "Jolt"
                    assert event["bodies"][0] == "earth" and event["shapes"] == ["surface", "hull"]
                    assert .45 < event["time_s"] <= .50
                assert frame["motion_revision"] == 0
                return
        pytest.fail("No live frame after surface contact")

    async def run():
        host = LocalFlight(tmp_path)
        env = await host.start()
        try:
            async with ClientSession() as client:
                url = f"ws://127.0.0.1:{env['THE_ORBIT_GAME_FLIGHT_PORT']}/flight"
                async with client.ws_connect(url, max_msg_size=32*1024*1024) as ws:
                    await asyncio.wait_for(exercise(ws, env["THE_ORBIT_GAME_FLIGHT_KEY"]), 20.)
        finally:
            await host.close()
    asyncio.run(run())


def test_clock_preserves_time_through_pause_overload_and_recovery():
    clock = FlightClock()
    clock.update(0., paused=True)
    clock.set_speed(10.)
    clock.update(.023, paused=False)
    assert clock.due() == 0  # An early client ACK does not split the batch.
    clock.update(100., paused=True)
    clock.set_speed(2.)
    clock.update(100.012, paused=False)
    expected = (.023*10+.012*2)*REALTIME_HZ
    assert clock.debt == pytest.approx(expected)
    assert clock.due() == 2
    clock.set_speed(10.)
    clock.update(100.812, paused=False)
    expected += .8*10*REALTIME_HZ
    assert clock.debt > 5*REALTIME_HZ
    assert 0 < clock.effective < clock.speed == 10.
    advanced = 0
    for i in range(1, 1201):
        ticks = clock.due()
        assert 0 <= ticks <= 10
        clock.consume(ticks)
        advanced += ticks
        expected += .005*clock.effective*REALTIME_HZ
        clock.update(100.812+i*.005, paused=False)
        assert clock.debt+advanced == pytest.approx(expected)
    assert clock.debt < 11 and clock.effective == 10.


def test_clock_benchmark_does_not_hide_overload():
    clock = FlightClock()
    clock.update(0., paused=False, benchmark=True)
    clock.update(6., paused=False, benchmark=True)
    assert clock.effective == 1. and clock.due() == 1
    assert clock.debt == 6*REALTIME_HZ


def test_sustained_overload_controls_new_time_without_discarding_old_ticks():
    clock = FlightClock()
    clock.set_speed(10.)
    clock.update(0., paused=False)
    elapsed = moved = 0.
    # A slow machine completes a maximum of four ten-tick batches per
    # wall second. The scheduler must settle below the requested 10x.
    for i in range(1, 121):
        elapsed += .25*clock.effective
        clock.update(i*.25, paused=False)
        ticks = clock.due()
        moved += ticks
        clock.consume(ticks)
        assert elapsed*REALTIME_HZ == pytest.approx(moved+clock.debt)
    assert 0. < clock.effective < clock.speed and clock.debt < 50


@pytest.mark.parametrize("stall", [False, True])
def test_local_tenfold_flight(tmp_path, monkeypatch, stall):
    """Real IAS15, Jolt, future worker, socket and KIN1 acknowledgements."""
    if stall:
        # Account a single long stall at launch. No wall-clock sleep or
        # machine-dependent threshold is required to exceed the old limit.
        update = FlightClock.update
        delay = 0.

        def delayed(self, now, **kwargs):
            nonlocal delay
            if self.speed == 10. and not kwargs["paused"]:
                delay = .8
            update(self, now+delay, **kwargs)

        monkeypatch.setattr(FlightClock, "update", delayed)

    async def play(ws, secret):
        await ws.send_json(dict(auth=secret, scene="solar"))
        started = None
        t = -1.
        revision = None
        forecasts = []
        timing = []
        errors = []
        steps = []
        async for message in ws:
            if message.type == WSMsgType.TEXT:
                packet = message.json()
                assert packet["type"] != "flight.error", packet
                if packet["type"] == "command_ack" and not packet["ok"]:
                    errors.append(packet)
                if packet["type"] == "runtime_timing" and started is not None:
                    assert packet["time_scale"] == 10.
                    assert packet["throttled"] == (0 < packet["effective_time_scale"] < 10.)
                    timing.append(packet)
                    if packet["paused"]:
                        assert stall and [e.get("code") for e in errors] == ["coverage_end"]
            else:
                assert message.type == WSMsgType.BINARY
                if message.data.startswith(FUTURE_MAGIC_V2):
                    _, size, _ = HEADER_PREFIX.unpack_from(message.data)
                    header = json.loads(message.data[HEADER_PREFIX.size:HEADER_PREFIX.size+size])
                    if header["context_revision"] == revision:
                        forecasts.append(header["t0"])
                    continue
                frame = KinematicFrame.read(message.data, 1, 110).header
                # Resuming invalidates draft previews. The revised context
                # can arrive at the same simulation epoch as the paused frame.
                if frame["context_revision"] != revision:
                    forecasts.clear()
                    revision = frame["context_revision"]
                    assert t <= frame["t"]
                else:
                    assert t < frame["t"]
                t = frame["t"]
                stream = frame["stream_instance_id"]
                await ws.send_json(dict(type="kinematic_received", stream_instance_id=stream,
                                        frame_sequence=frame["frame_sequence"]))
                if started is None:
                    started = time.monotonic()
                    await ws.send_json(dict(type="command", command="runtime_timing", request_id="start",
                                            stream_instance_id=stream, time_scale=10, paused=False))
                elif t > 0:
                    steps.append(frame["step_ms"])
                    if stall and t == 9.123:
                        assert timing[-1]["paused"] and any(p["throttled"] for p in timing)
                        return
                    if not stall and len(forecasts) >= 2:
                        elapsed = time.monotonic()-started
                        assert t >= forecasts[1] >= forecasts[0]+60.
                        assert not errors and timing and not timing[-1]["paused"]
                        print(f"solar 100 ships at 10x: {t:.3f} sim s / {elapsed:.3f} wall s = "
                              f"{t/elapsed:.3f}x, {len(steps)} KIN1 frames, last step {steps[-1]:.2f} ms, "
                              f"{sum(p['throttled'] for p in timing)} throttled updates")
                        return
        pytest.fail("Local flight closed before the expected boundary")

    async def run():
        host = LocalFlight(tmp_path)
        if stall:
            next(s for s in host.scenes if s["id"] == "solar")["coverage_s"] = 9.123
        env = await host.start()
        try:
            async with ClientSession() as client:
                url = f"ws://127.0.0.1:{env['THE_ORBIT_GAME_FLIGHT_PORT']}/flight"
                async with client.ws_connect(url, max_msg_size=32*1024*1024) as ws:
                    await asyncio.wait_for(play(ws, env["THE_ORBIT_GAME_FLIGHT_KEY"]), 60.)
        finally:
            await host.close()

    asyncio.run(run())
