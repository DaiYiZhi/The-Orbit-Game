"""Incremental Rail display work scales with the new span, with a bounded recovery path."""
import asyncio
import json

import numpy as np
import pytest

from the_orbit_game.gateway.rail_window import RailWindowCache
from the_orbit_game.gateway.server import LiveServer, _Client, _Message
from the_orbit_game.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX, RAIL_WINDOW_MAGIC
from the_orbit_game.streams.rail_window import RailWindow


class Table:
    def __init__(self, count=28):
        self.body_count = count
        self.calls = []
        self.ids = {f"body_{i}": i for i in range(count)}

    def sample_selected(self, time, columns):
        self.calls.append(time)
        return [[1.e9+i+time, 2*i, 3, 1, 0, 0] for i in columns]


def plan(table, at, previous=None, **settings):
    params = dict(start=at, limit=1.e7, horizon=86400, samples=720, budget=24000, indices=table.ids,
                  cadence=3600, time_scale=3600, output_dt=120, scale=.125, context=1,
                  descriptor={"sha256": "test", "sample_dt_s": 120.})
    return RailWindow.plan(previous, **{**params, **settings})


def read(payload, magic=FUTURE_MAGIC_V2):
    found, n, offset = HEADER_PREFIX.unpack_from(payload)
    assert found == magic
    return json.loads(payload[16:16+n]), np.frombuffer(payload, "<f8", offset=offset).reshape(-1, 7)


@pytest.mark.parametrize("cadence,budget", [(3600, 24000), (36000, 34000)])
def test_rolling_full_resolution_is_proportional_to_new_time(cadence, budget):
    table, cache = Table(), RailWindowCache()
    prev = None
    for i in range(36):
        start = 60 + i*cadence
        window = plan(table, start, prev, cadence=cadence, budget=budget)
        assert window.end >= start+86400+cadence+7200
        table.calls.clear()
        wire = window.encode(table, table.ids, .125)
        assert cache.apply(wire) == (i == 0)
        if prev:
            assert window.generation == prev.generation
            assert len(table.calls) == cadence//120
            assert table.calls[0] == prev.end+120
            assert len(read(wire, RAIL_WINDOW_MAGIC)[1]) == 28*cadence//120
        header, rows = read(cache.snapshot())
        assert len(rows) == 28*window.count <= budget
        assert header["rail_window"]["append"] == window.first
        knots = np.arange(window.first, window.stop)*120.
        tracks = rows.reshape(28, -1, 7)
        np.testing.assert_array_equal(tracks[0, :, 0], knots)
        np.testing.assert_array_equal(tracks[:, :, 1],
                                      (1.e9+np.arange(28)[:, None]+knots[None, :])*.125)
        prev = window


def test_late_refill_does_not_shorten_visible_horizon_or_rebuild_the_overlap():
    table = Table()
    initial = plan(table, 60)
    # A delayed result reached a live viewer 1.9 real seconds after the
    # preceding one at 3600x. The following two refills arrive back-to-back.
    for elapsed in range(0, 2*3600+1, 120):
        assert initial.end >= initial.start+elapsed+86400
    delayed = plan(table, 3660, initial)
    caught_up = plan(table, 7260, delayed)
    assert delayed.append == initial.stop and caught_up.append == delayed.stop
    assert delayed.stop-delayed.append == caught_up.stop-caught_up.append == 30
    assert initial.count*len(table.ids) <= 24000


def test_rebase_gaps_identity_seek_budget_and_exact_coverage_boundary():
    table = Table(1)
    a = plan(table, 0)
    b = plan(table, 3600, a)
    c = plan(table, 7200, b)
    cache = RailWindowCache()
    cache.apply(a.encode(table, table.ids, .125))
    saved = cache.snapshot()
    with pytest.raises(ValueError, match="baseline"):
        cache.apply(c.encode(table, table.ids, .125))
    with pytest.raises(ValueError):
        cache.apply(b.encode(table, table.ids, .125)[:-56])
    assert cache.snapshot() == saved
    for window in (plan(table, 1800, b), plan(table, 150000, b), plan(table, 7200, b, context=2),
                   plan(table, 7200, b, scale=.5), plan(table, 7200, b, samples=500),
                   plan(table, 7200, b, descriptor={"sha256":"next", "sample_dt_s":120.})):
        assert window.generation != b.generation and window.append == window.first
    assert plan(table, 0, budget=720) is None
    a = plan(table, 0, limit=90001.)
    b = plan(table, 3600, a, limit=90001.)
    cache.apply(a.encode(table, table.ids, .125))
    cache.apply(b.encode(table, table.ids, .125))
    assert b.append == b.stop
    _, rows = read(cache.snapshot())
    assert rows[-1, 0] == 90001 and np.all(np.diff(rows[:, 0]) > 0)


def test_slow_websocket_coalescing_and_explicit_resync_send_standalone_state():
    async def check():
        server = LiveServer()
        server._loop = asyncio.get_running_loop()
        fast, slow, legacy = _Client(rail_windows=True), _Client(rail_windows=True), _Client()
        server._client_state = {1: fast, 2: slow, 3: legacy}
        table, prev = Table(2), None
        for i in range(4):
            window = plan(table, 3600*i, prev)
            server.broadcast(window.encode(table, table.ids, .125))
            front = fast.outbox.pop().payload
            assert front.startswith(RAIL_WINDOW_MAGIC if i else FUTURE_MAGIC_V2)
            full = legacy.outbox.pop().payload
            header, rows = read(full)
            assert header["t0"] == 3600*i and len(rows) == 2*window.count
            prev = window
        assert slow.outbox.pop().payload == full
        assert slow.outbox.pop() is None
        await server._handle_client_message(1, '{"type":"rail_window_resync"}')
        assert fast.outbox.pop().payload == full
        # A reliable event between updates keeps both dependencies in order.
        server.broadcast(plan(table, 14400, prev).encode(table, table.ids, .125))
        server._enqueue(fast, _Message.create("barrier"))
        server.broadcast(plan(table, 18000, plan(table, 14400, prev)).encode(table, table.ids, .125))
        assert fast.outbox.pop().payload.startswith(RAIL_WINDOW_MAGIC)
        assert fast.outbox.pop().payload == "barrier"
        assert fast.outbox.pop().payload.startswith(RAIL_WINDOW_MAGIC)
        server.broadcast({"type":"runtime_seek", "ok":True})
        assert server._rail_window is None
    asyncio.run(check())
