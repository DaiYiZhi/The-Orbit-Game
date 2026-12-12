"""Local Godot wall clock, authoritative KIN1 stream and Rail exhaustion."""
import asyncio
import json
import time

from aiohttp import ClientSession, WSMsgType
import pytest

from cde2.game.flight_session import FlightClock, LocalFlight
from cde2.game.flight_world import REALTIME_HZ
from cde2.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX
from cde2.runtime.state_frame import KinematicFrame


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
                url = f"ws://127.0.0.1:{env['CDE2_FLIGHT_PORT']}/flight"
                async with client.ws_connect(url, max_msg_size=32*1024*1024) as ws:
                    await asyncio.wait_for(play(ws, env["CDE2_FLIGHT_KEY"]), 60.)
        finally:
            await host.close()

    asyncio.run(run())
