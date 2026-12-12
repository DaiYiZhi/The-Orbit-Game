"""The actual Rail, IAS15 and shape-query processes used by local Godot flight."""
from contextlib import closing
import math
import time

import numpy as np
import pytest

from cde2.game.flight_attitude import axes
from cde2.game.flight_planner import FlightPlanner
from cde2.game.flight_window import impulse
from cde2.game.flight_world import FlightWorld, scene_index
from cde2.maneuvers.model import parse_plan
from cde2.maneuvers.native import NativeSampler
from cde2.maneuvers.preview import restore


PAIR = ("SC-01", "SC-02")


def _plan(world, body, *nodes):
    return dict(schema="cde2.maneuver-plan.v1", id="trim", revision=1, body_id=body,
                scene_frame=world.axes, segments=list(nodes))


def _translation(world, *, closing_speed=60):
    body, target = PAIR
    mm_s = world.proximity(body, target)["suggested_mm_s"]
    mm_s[2] = closing_speed
    dv = world.translation(body, target, mm_s)
    plan = _plan(world, body, impulse("port", 0., dv, 1200.))
    world.flight.schedule(parse_plan(plan), world.time_s)
    world.flight.advance(world.time_s)


def _preview(planner, own, target, key):
    w = planner.world
    request = dict(command="maneuver.preview", stream_instance_id=w.session_id, body_id=own,
                   request_id=key, target_body_id=target, reference_body_id="earth", samples=33,
                   effective_time_s=w.time_s, horizon_s=10., plan=_plan(w, own),
                   port_mm_s=w.proximity(own, target)["suggested_mm_s"])
    assert planner.handle(request).get("queued")
    deadline = time.monotonic()+30
    while time.monotonic() < deadline:
        for result in planner.poll():
            if result.get("request_id") == key and not result.get("progress"):
                assert result.get("preview_token"), result.get("error", result.get("review"))
                return result
        time.sleep(.01)
    pytest.fail("translation preview did not finish")


def test_deterministic_restarts_and_orbit():
    assert len(scene_index()[0]["altitudes_km"]) == 100
    sessions = set()
    initial = None
    for _ in range(10):
        with closing(FlightWorld()) as world:
            process = world.jolt.process
            assert world.session_id not in sessions and world.paused and not world.events
            sessions.add(world.session_id)
            if initial is None:
                initial = world.state_rows()
            np.testing.assert_array_equal(initial, world.state_rows())
        assert process.poll() == 0
    assert len(sessions) == 10
    with closing(FlightWorld()) as world:
        assert initial.shape == (110, 6)
        assert all(p.m == 0 for p in world.flight.sim.particles)
        earth = world.bodies["earth"]
        period = math.tau * math.sqrt((earth["radius"]+420000)**3/earth["mu"])
        first, second = np.triu_indices(100, k=1)
        for _ in range(60):
            world.step(10)
            p = world.state_rows()[-100:, :3]
            distances = np.linalg.norm(p[first]-p[second], axis=1)
            assert np.flatnonzero(distances < 100).tolist() == [0]
            assert 29.9 <= distances[0] <= 30.1
        world.step(period-600)
        assert not world.events and world.time_s == pytest.approx(period)
        rows = world.state_rows()
        rel = rows[-100:] - rows[earth["index"]]
        altitude = np.linalg.norm(rel[:, :3], axis=1)-earth["radius"]
        np.testing.assert_allclose(altitude, np.array(world.scene["altitudes_km"])*1000, rtol=0, atol=200)
        assert np.all(np.linalg.norm(rel[:, 3:], axis=1) > 7000)
    with closing(FlightWorld(seed=17)) as world:
        assert not np.array_equal(world.state_rows()[12:], initial[12:])


def test_attitude_controls_have_no_orbital_effect():
    with closing(FlightWorld()) as w, closing(FlightWorld()) as baseline:
        k = "SC-37"
        initial = axes(w.attitudes()[k]["q"])
        w.point(k, initial[:, 2], sequence=5)
        pose = w.attitudes()[k]
        assert pose["remaining_deg"] == pytest.approx(180.)
        np.testing.assert_array_equal(axes(pose["q"]), initial)
        np.testing.assert_allclose(axes(pose["goal"])[:, 1], initial[:, 1], atol=1e-12)
        with pytest.raises(ValueError):
            w.point(k, (0, 0, 1), sequence=4)
        with pytest.raises(ValueError):
            w.point("earth", (0, 0, 1))
        w.step(1.)
        assert w.attitudes()[k]["remaining_deg"] == pytest.approx(150.)
        w.point(k, (1, 0, 0), sequence=6)
        w.step(10.)
        baseline.step(1.)
        baseline.step(10.)
        np.testing.assert_allclose(-axes(w.attitudes()[k]["q"])[:, 2], (1, 0, 0), atol=1e-12)
        np.testing.assert_array_equal(w.state_rows(), baseline.state_rows())
        assert w.flight.crafts[k].fuel_mass_kg == baseline.flight.crafts[k].fuel_mass_kg


@pytest.mark.parametrize("own,target", [PAIR, PAIR[::-1]])
def test_preview_confirm_lock_and_member_prediction(own, target):
    with closing(FlightWorld()) as w, closing(FlightPlanner(w)) as planner:
        w.point(own, align_to=target)
        w.step(.05)
        fuel = w.flight.crafts[own].fuel_mass_kg
        stale = _preview(planner, own, target, "old")
        w.point(own, align_to=target)
        assert not planner.lookup(stale["preview_token"])
        preview = _preview(planner, own, target, "new")
        hit = preview["review"]["contact"]
        assert hit["shapes"] == ["A1", "A1"] and w.flight.crafts[own].fuel_mass_kg == fuel
        result = planner.handle(dict(command="maneuver.commit", request_id="confirm", body_id=own,
                                     stream_instance_id=w.session_id, preview_token=preview["preview_token"]))
        assert result["ok"], result.get("error")
        assert w.flight.crafts[own].fuel_mass_kg < fuel
        w.arm_lock(own, target)
        w.step(10.)
        locked, = [e for e in w.events if e["kind"] == "locked"]
        assert locked["time_s"] == pytest.approx(hit["time_s"], abs=.01)
        assert w.locked[own] == target and not w.can_maneuver(target)
        assert w.flight.sim.N == 99 and len(w.flight.crafts) == 100
        assert w.flight.crafts[target].fuel_mass_kg == fuel
        flight, table = restore(w.service.snapshot())
        try:
            flight.advance(100.)
            predicted = NativeSampler(flight, w.bodies).sample()
        finally:
            table.close()
        w.step(100.-w.time_s)
        assert w.proximity(own, target)["locked"]
        np.testing.assert_allclose(predicted, w.state_rows(), rtol=0, atol=.001)
        assert len([e for e in w.events if e["kind"] == "locked"]) == 1
        assert w.proximity(own, target)["distance_m"] == pytest.approx(29.6, abs=.001)


def test_staged_contact_failure_discards_kick_ledger_and_sequence(monkeypatch):
    with closing(FlightWorld()) as w:
        body = PAIR[0]
        f = w.flight
        f.schedule(parse_plan(_plan(w, body, impulse("once", .5, [.3, 0., 0.], 1200.))), 0.)
        w.step(.25)
        before = w.state_rows(), f.status(), f.native.trajectory_info(), f.sim.dt
        f.native.diagnostics()
        def timeout(*args, **kwargs):
            assert f.sim.t == .5 and f.node_sequence == 0 and not f.nodes
            assert before[1] == f.status()
            raise TimeoutError("review failed after impulse")
        with monkeypatch.context() as patch:
            patch.setattr(w, "_contacts", timeout)
            with pytest.raises(TimeoutError, match="after impulse"):
                w.step(.25)
        assert w.flight is f and f.sim.t == .25 and f.sim.dt == before[3]
        assert f.native.trajectory_info() == before[2]
        np.testing.assert_array_equal(w.state_rows(), before[0])
        assert f.status() == before[1] and not f.events and not f.nodes
        assert f.native.metrics()["checkpoints"] == 1
        w.step(.25)
        assert f.node_sequence == 1 and len(f.nodes) == len(f.events) == 1
        assert f.executions[body].applied == {"once"}
        assert f.native.metrics()["checkpoints"] == 2


def test_ten_ticks_share_one_checkpoint_but_review_each_sweep(monkeypatch):
    with closing(FlightWorld()) as fast, closing(FlightWorld()) as single:
        for w in (fast, single):
            w.step(.05)
            w.flight.native.diagnostics()
        intervals = []
        shapes = fast.jolt.shapes

        def trace(keys, owners, rows, start, end):
            intervals.append((start, end))
            return shapes(keys, owners, rows, start, end)

        monkeypatch.setattr(fast.jolt, "shapes", trace)
        # Force a chunk boundary through the native sampler even on 100 ships.
        monkeypatch.setattr("cde2.game.flight_world.MAX_TRAJECTORY_ROWS", 4*len(fast.bodies))
        fast.step_ticks(10)
        for _ in range(10):
            single.step(.05)
        assert fast.time_s == single.time_s == .55
        assert fast.flight.native.metrics()["checkpoints"] == 1
        assert single.flight.native.metrics()["checkpoints"] == 10
        assert {i/20 for i in range(2, 12)} <= {end for _, end in intervals}
        assert [a for a, _ in intervals] == [.05]+[b for _, b in intervals[:-1]]
        np.testing.assert_allclose(fast.state_rows(), single.state_rows(), rtol=0., atol=1.e-5)


def test_batched_ticks_stop_before_a_later_impulse(monkeypatch):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=1000.)
        other = "SC-37"
        fuel = w.flight.crafts[other].fuel_mass_kg
        w.flight.schedule(parse_plan(_plan(w, other,
            impulse("first", .123, [.1, 0., 0.], 1200.), impulse("later", .48, [1., 0., 0.], 1200.))), 0.)
        w.paused = False
        monkeypatch.setattr("cde2.game.flight_world.MAX_TRAJECTORY_ROWS", 3*len(w.bodies))
        w.step_ticks(10)
        event, = w.events
        assert event["kind"] == "contact" and event["source"] == "Jolt"
        assert w.paused and .123 < w.time_s == event["time_s"] < .48
        assert w.flight.executions[other].applied == {"first"}
        assert w.flight.crafts[other].fuel_mass_kg < fuel


def test_jolt_hull_contact_glancing_miss_and_timeout_rollback(monkeypatch):
    with closing(FlightWorld()) as w:
        def check(y):
            a, b = PAIR
            return w.query_contacts(1., 2., {a: [-40, y, 0], b: [0, 0, 0]},
                                    {a: [40, y, 0], b: [0, 0, 0]})
        assert not check(31)
        assert check(0)[0]["shapes"] == ["hull", "hull"]
        initial = w.state_rows()

        def timeout(*_args):
            raise TimeoutError("Jolt timeout")

        monkeypatch.setattr(w.jolt, "shapes", timeout)
        with pytest.raises(TimeoutError):
            w.step(1.)
        assert w.time_s == 0. and w.paused and not w.events
        np.testing.assert_array_equal(initial, w.state_rows())


@pytest.mark.parametrize("authorized,speed,reason", [(False, 60., "授权"), (True, 200., "速度")])
def test_contact_pauses_at_first_boundary_before_later_burn(authorized, speed, reason):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=speed)
        if authorized:
            w.arm_lock(*PAIR)
        other = "SC-37"
        fuel = w.flight.crafts[other].fuel_mass_kg
        w.flight.schedule(parse_plan(_plan(w, other, impulse("later", 9., [1., 0, 0], 1200))), 0.)
        w.paused = False
        w.step(10)
        event, = w.events
        assert event["kind"] == "contact" and reason in event["reason"]
        assert event["time_s"] == w.time_s < 9. and w.paused and not w.locked
        assert w.flight.crafts[other].fuel_mass_kg == fuel
        assert not w.flight.executions[other].applied


def test_conflicting_plan_and_contact_shape_filter():
    with closing(FlightWorld()) as w:
        w.flight.schedule(parse_plan(_plan(w, PAIR[0], impulse("busy", 5., [1., 0, 0], 1200))), 0.)
        with pytest.raises(ValueError, match="busy"):
            w.arm_lock(*PAIR)
        assert not w.proximity("SC-37", "SC-64")["compatible"]
        with pytest.raises(ValueError):
            w.arm_lock("SC-37", "SC-64")
        assert not w.query_contacts(0., 1., {"earth": [0]*3, "moon": [0]*3},
                                    {"earth": [0]*3, "moon": [0]*3})


def test_single_ship_different_primary_and_end_of_coverage(monkeypatch):
    level = scene_index()[0]
    del level["pair"]
    level.update(count=1, reference="moon", focus="moon", primary="moon",
                 prefix="L-", goals=[], coverage_s=1.)
    monkeypatch.setattr("cde2.game.flight_world.scene_index", lambda: [level])
    with closing(FlightWorld()) as w:
        assert tuple(w.flight.crafts) == ("L-01",)
        assert w.bodies["L-01"]["primary"] == "moon"
        assert w.bodies["L-01"]["port"] is None
        w.paused = False
        w.step(10.)
        assert w.stopped and w.paused and w.time_s == 1.
        with pytest.raises(ValueError):
            w.query_contacts(1., 2., {}, {})


def test_different_clock_grouping_and_lateral_misalignment():
    times = []
    for dt in (.05, .125, 10.):
        with closing(FlightWorld()) as w:
            _translation(w)
            w.arm_lock(*PAIR)
            for _ in range(round(10/dt)):
                w.step(dt)
            event, = w.events
            assert event["kind"] == "locked"
            times.append(event["time_s"])
    assert max(times)-min(times) < .01
    with closing(FlightWorld()) as w:
        body = PAIR[0]
        # A metre of transverse error steers the two port spheres past
        # each other. The subsequent hull contact must never grant a lock.
        particle = w.flight.sim.particles[w.flight.body_indices[body]]
        particle.z += 1.
        particle.vy += .08
        w.flight.sim.reset_integrator()
        w.flight.bind()
        w.arm_lock(*PAIR)
        w.step(20.)
        event, = w.events
        assert event["kind"] == "contact" and "hull" in event["shapes"]
        assert not w.locked and w.stopped
