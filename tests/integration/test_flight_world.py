"""The actual Rail, IAS15 and shape-query processes used by local Godot flight."""
from contextlib import closing, contextmanager
import math
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_attitude import axes
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_steering import Steering
from the_orbit_game.game.flight_window import impulse
from the_orbit_game.game.flight_world import FlightWorld, scene_index
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.native import NativeSampler
from the_orbit_game.maneuvers.preview import restore


PAIR = ("SC-01", "SC-02")


def _plan(world, body, *nodes):
    return dict(schema="the_orbit_game.maneuver-plan.v1", id="trim", revision=1, body_id=body,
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


def test_sky_roll_accumulates_about_the_goal_and_respects_turn_rate():
    with closing(FlightWorld()) as w:
        body = "SC-37"
        initial = axes(w._attitudes[body].q)
        fuel = w.flight.crafts[body].fuel_mass_kg
        w.point(body, roll_delta_deg=65., sequence=1)
        result = w.point(body, roll_delta_deg=25., sequence=2)
        np.testing.assert_array_equal(axes(result["q"]), initial)
        np.testing.assert_allclose(axes(result["goal"])[:, 2], initial[:, 2], atol=1.e-12)
        np.testing.assert_allclose(axes(result["goal"])[:, 1], initial[:, 0], atol=1.e-12)
        for bad in (True, 0, math.nan, math.inf, -181., "90"):
            with pytest.raises(ValueError):
                w.point(body, roll_delta_deg=bad, sequence=3)
        with pytest.raises(ValueError):
            w.point(body, [1, 0, 0], roll_delta_deg=5., sequence=3)
        with pytest.raises(ValueError):
            w.point(body, roll_delta_deg=-15., sequence=2)
        assert len(w.events) == 2
        w.step(1.)
        assert w.attitudes([body])[body]["remaining_deg"] == pytest.approx(60.)
        np.testing.assert_allclose(axes(w._attitudes[body].q)[:, 2], initial[:, 2], atol=1.e-12)
        w.step(2.)
        np.testing.assert_allclose(axes(w._attitudes[body].q)[:, 1], initial[:, 0], atol=1.e-12)
        assert w.flight.crafts[body].fuel_mass_kg == fuel


def test_sky_roll_survives_tracking_updates_and_port_realignment():
    with closing(FlightWorld()) as w:
        body = "SC-37"
        aim = w.point(body, tracking=dict(kind="xyz", id="2"))
        w.point(body, roll_delta_deg=-90.)
        for _ in range(14):
            w.step_ticks(10)
        pose = w.attitudes([body])[body]
        assert pose["tracking"] == dict(kind="xyz", id="2")
        np.testing.assert_allclose(axes(pose["q"])[:, 2], axes(aim["goal"])[:, 2], atol=1.e-12)
        np.testing.assert_allclose(axes(pose["q"])[:, 1], -axes(aim["goal"])[:, 0], atol=1.e-12)
        own, target = PAIR
        align = dict(kind="align", id=target)
        w.point(own, tracking=align)
        w.point(own, roll_delta_deg=90.)
        w.point(target, roll_delta_deg=30.)
        w.step_ticks(5)
        partner = axes(w._attitudes[target].q)
        goal = axes(w._attitudes[own].goal)
        np.testing.assert_allclose(-goal[:, 2], partner[:, 2], atol=1.e-12)
        np.testing.assert_allclose(goal[:, 1], -partner[:, 0], atol=1.e-12)
        reset = w.point(own, tracking=align)
        np.testing.assert_allclose(axes(reset["goal"])[:, 1], partner[:, 1], atol=1.e-12)
        assert not w.allowed and not w.locked


def test_tracking_uses_live_line_of_sight_until_another_point():
    with closing(FlightWorld()) as w:
        body, target = "SC-37", "SC-64"
        tracking = dict(kind="body", id=target)
        initial = w.point(body, tracking=tracking, sequence=1)
        fuel = w.flight.crafts[body].fuel_mass_kg
        with pytest.raises(ValueError):
            w.point(body, tracking=dict(kind="body", id=body), sequence=2)
        with pytest.raises(ValueError):
            w.point(body, tracking=tracking, sequence=1)
        with closing(w.step_preview()) as preview:
            preview.step(12.)
            goal = preview.attitudes([body])[body]["goal"]
            assert w.attitudes([body])[body] == dict(initial, locked_to=None)
        w.step(12.)
        np.testing.assert_allclose(w._attitudes[body].goal, goal, atol=1.e-12)
        w.step_ticks(1)
        pose = w.attitudes([body])[body]
        line = w._relative_state(target, body)[:3]
        line /= np.linalg.norm(line)
        assert pose["tracking"] == tracking and pose["sequence"] == 1
        assert not np.allclose(pose["goal"], initial["goal"])
        np.testing.assert_allclose(-axes(pose["goal"])[:, 2], line, atol=1.e-12)
        assert np.linalg.norm(-axes(pose["q"])[:, 2]-line) < .001
        assert [event["kind"] for event in w.events] == ["point"]
        assert w.flight.crafts[body].fuel_mass_kg == fuel
        fixed = w.point(body, line, sequence=2)
        w.step(30.)
        assert "tracking" not in w.attitudes([body])[body]
        np.testing.assert_array_equal(w._attitudes[body].goal, fixed["goal"])


def test_tracking_follows_orbital_axes_and_rotating_ports_without_locking():
    with closing(FlightWorld()) as w:
        own, target = PAIR
        w.point(own, tracking=dict(kind="align", id=target))
        w.point(target, (1., 0., 0.))
        w.point("SC-37", tracking=dict(kind="rtn", id="3"))
        w.step_ticks(5)
        poses = w.attitudes()
        target_axes = axes(poses[target]["q"])
        goal = axes(poses[own]["goal"])
        np.testing.assert_allclose(-goal[:, 2], target_axes[:, 2], atol=1.e-12)
        np.testing.assert_allclose(goal[:, 1], target_axes[:, 1], atol=1.e-12)
        assert not w.allowed and not w.locked
        toward = w._relative_state("earth", "SC-37")[:3]
        np.testing.assert_allclose(-axes(poses["SC-37"]["goal"])[:, 2], toward/np.linalg.norm(toward), atol=1.e-12)


def test_tracking_does_not_restart_a_delayed_turn_on_every_tick():
    with closing(FlightWorld()) as w:
        body = "SC-37"
        w.bodies[body]["hardware"].update(turn_delay_s=.25, torque_nm=100., dry_inertia_kg_m2=100., fuel_inertia_m2=.1)
        initial = w.point(body, tracking=dict(kind="body", id="earth"))
        for _ in range(4):
            w.step_ticks(1)
        np.testing.assert_array_equal(w._attitudes[body].q, initial["q"])
        for _ in range(12):
            w.step_ticks(1)
        assert math.hypot(*w._attitudes[body].omega) == pytest.approx(.55*100./900.)
        assert not np.allclose(w._attitudes[body].goal, initial["goal"])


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
        monkeypatch.setattr("the_orbit_game.game.flight_world.MAX_TRAJECTORY_ROWS", 4*len(fast.bodies))
        fast.step_ticks(10)
        for _ in range(10):
            single.step(.05)
        assert fast.time_s == single.time_s == .55
        assert fast.flight.native.metrics()["checkpoints"] == 1
        assert single.flight.native.metrics()["checkpoints"] == 10
        assert {i/20 for i in range(2, 12)} <= {end for _, end in intervals}
        assert [a for a, _ in intervals] == [.05]+[b for _, b in intervals[:-1]]
        np.testing.assert_allclose(fast.state_rows(), single.state_rows(), rtol=0., atol=1.e-5)


def _guided_port_burn(w, body):
    initial = w.steering_initial(body, 0.)
    angle = math.radians(9.)
    direction = axes(initial[0]) @ (math.sin(angle), 0., -math.cos(angle))
    burn = dict(id="burn", kind="burn", start_s=.31, duration_s=.15, isp_s=1200.,
                direction=dict(mode="vector", vector=direction.tolist()),
                thrust_curve=[dict(t_s=t, thrust_n=1200.) for t in (0., .15)])
    plan = parse_plan(_plan(w, body, burn))
    w.flight.schedule(plan, 0.)
    w.flight.advance(0.)
    w._attitudes[body].follow(Steering(initial, plan, w.flight.crafts[body].fuel_mass_kg), 0.)
    w.paused = False


@pytest.mark.parametrize("body,ticks", [(PAIR[0], 1), (PAIR[1], 10)])
def test_realtime_guided_port_burn_matches_every_original_sweep(body, ticks, monkeypatch):
    with closing(FlightWorld()) as w, closing(FlightWorld()) as ref:
        for item in (w, ref):
            if ticks == 10:
                # Bring both swept envelopes together during the turn.
                _translation(item, closing_speed=5000.)
            _guided_port_burn(item, body)

        calls = []
        batch, shapes = w.jolt.batch, w.jolt.shapes

        def batched(keys, owners, intervals, rows):
            calls.append(len(intervals))
            return batch(keys, owners, intervals, rows)

        def direct(*args):
            calls.append(1)
            return shapes(*args)

        monkeypatch.setattr(w.jolt, "batch", batched)
        monkeypatch.setattr(w.jolt, "shapes", direct)
        w.step_ticks(ticks)
        ref.step_ticks(ticks, batch_maneuvers=False)
        if ticks == 1:
            assert not calls and not w.events
            assert math.hypot(*w._attitudes[body].omega) > 0.
        else:
            assert max(calls) > 30 and len(calls) < 10
            assert w.events[0]["source"] == "Jolt" and w.events[0]["time_s"] < .31
            assert w.flight.executions[body].status == "completed"
        assert w.events == ref.events and w._touching == ref._touching
        assert w.attitudes() == ref.attitudes() and w.flight.status() == ref.flight.status()
        assert w.flight.nodes == ref.flight.nodes and w.time_s == ref.time_s
        np.testing.assert_array_equal(w.state_rows(), ref.state_rows())


def test_realtime_late_batch_failure_rewinds_guidance_and_ignition(monkeypatch):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=5000.)
        _guided_port_burn(w, PAIR[1])
        before = w.state_rows(), w.attitudes(), w.flight.status(), w.flight.nodes.copy()
        original = w.jolt.batch

        @contextmanager
        def interrupted(*args):
            with original(*args) as replies:
                yield replies
            raise TimeoutError("late reply")

        with monkeypatch.context() as patch:
            patch.setattr(w.jolt, "batch", interrupted)
            with pytest.raises(TimeoutError, match="late reply"):
                w.step_ticks(10)
        assert w.paused and w.time_s == 0. and not w.events and not w._touching
        np.testing.assert_array_equal(w.state_rows(), before[0])
        assert (w.attitudes(), w.flight.status(), w.flight.nodes) == before[1:]
        w.paused = False
        w.step_ticks(10)
        assert w.time_s == .5 and len(w.events) == 1
        assert [node["node_id"] for node in w.flight.nodes] == ["port", "burn"]


@pytest.mark.parametrize("scene", ["solar", "ferry"])
def test_paused_coast_prunes_empty_windows_without_changing_preview_or_state(scene, monkeypatch):
    with closing(FlightWorld(scene)) as w, closing(w.step_preview()) as preview:
        def unexpected(*args):
            pytest.fail("Separated coast submitted a Jolt query")
        monkeypatch.setattr(preview.jolt, "shapes", unexpected)
        monkeypatch.setattr(preview.jolt, "batch", unexpected)
        for t in (30., 60., 90., 120., 150.):
            preview.step_window(t)
            assert w.time_s == t-30.
            w._advance(t, single_window=True)  # original, unfiltered Jolt grid
            np.testing.assert_array_equal(preview.state_rows(), w.state_rows())
            assert preview.events == w.events == []
            assert preview._touching == w._touching == set()


@pytest.mark.parametrize("authorized", [False, True])
def test_paused_batch_matches_full_grid_through_port_contact_and_rewind(authorized, monkeypatch):
    with closing(FlightWorld()) as w, closing(FlightWorld()) as ref:
        for item in (w, ref):
            _translation(item, closing_speed=60.)
            if authorized:
                item.arm_lock(*PAIR)
        groups = []
        original = w.jolt.batch
        def trace(keys, owners, intervals, rows):
            groups.append(intervals)
            return original(keys, owners, intervals, rows)
        monkeypatch.setattr(w.jolt, "batch", trace)
        w.step_window(12.)
        ref._advance(12., single_window=True)
        assert len(groups) == 1 and len(groups[0]) > 1
        assert w.events and w.events == ref.events and w._touching == ref._touching
        assert w.events[0]["kind"] == ("locked" if authorized else "contact")
        assert w.time_s == ref.time_s and w.locked == ref.locked
        np.testing.assert_array_equal(w.state_rows(), ref.state_rows())
        assert w.flight.status() == ref.flight.status()


def test_late_batch_failure_rolls_back_earlier_hits_and_retries(monkeypatch):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=60.)
        before = w.state_rows(), w.flight.status()
        original = w.jolt.batch
        seen = []
        @contextmanager
        def interrupted(*args):
            with original(*args) as replies:
                results = list(replies)
                if seen:
                    raise TimeoutError("late batch")
                seen.extend(hit for group in results for hit in group)
                yield iter(results)
        with monkeypatch.context() as patch:
            patch.setattr("the_orbit_game.game.flight_world.MAX_BATCH_FRAMES", 2)
            patch.setattr(w.jolt, "batch", interrupted)
            with pytest.raises(TimeoutError, match="late batch"):
                w.step_window(20.)
        assert seen and not w.events and not w._touching and w.time_s == 0.
        np.testing.assert_array_equal(w.state_rows(), before[0])
        assert w.flight.status() == before[1]
        w.step_window(20.)
        assert w.events[0]["time_s"] == seen[0]["time_s"] and w.time_s == 20.


@pytest.mark.parametrize("scene", ["solar", "ferry"])
def test_native_flight_coast_matches_each_window_and_fractional_target(scene, monkeypatch):
    with closing(FlightWorld(scene)) as w, closing(FlightWorld(scene)) as ref:
        for item in (w, ref):
            item.step_window(.125)
            item.flight.native.diagnostics()
            item.window_timings = []
        coast = w.reader.flight_coast
        sizes = []
        def record(*args):
            count, code = coast(*args)
            sizes.append(count)
            return count, code
        monkeypatch.setattr(w.reader, "flight_coast", record)
        for goal in (892.875, 1200.0625):
            while w.time_s < goal:
                w.step_towards(goal)
            while ref.time_s < goal:
                ref.step_window(goal)
            assert w.time_s == ref.time_s == goal
            assert w.frame == ref.frame and w.flight.session.synced == goal
            assert w.flight.native.trajectory_info() == ref.flight.native.trajectory_info()
            assert len(w.window_timings) == len(ref.window_timings)
            assert w.flight.native.metrics()["sampled_rows"] == ref.flight.native.metrics()["sampled_rows"]
            np.testing.assert_array_equal(w.state_rows(), ref.state_rows())
        assert sizes and sum(sizes) >= 20 and max(sizes) <= 16
        w.point("SC-01", [0., 1., 0.], sequence=1)
        n = len(sizes)
        w.step_towards(goal+120.)
        assert len(sizes) == n


def test_coast_returns_to_jolt_at_surface_and_preserves_earlier_progress(monkeypatch):
    with closing(FlightWorld()) as w, closing(FlightWorld()) as ref:
        for item in (w, ref):
            p = item.flight.sim.particles[item.flight.body_indices["SC-37"]]
            p.x, p.y, p.z = item.bodies["earth"]["radius"]+30000., 0., 0.
            p.vx, p.vy, p.vz = -50., 0., 0.
            item.flight.sim.reset_integrator()
            item.flight.bind()
            item.step_window(.125)
        batch = w.jolt.batch
        catalogs = []
        def trace(keys, *args):
            catalogs.append(keys)
            return batch(keys, *args)
        monkeypatch.setattr(w.jolt, "batch", trace)
        while w.time_s < 121.:
            w.step_towards(121.)
        while ref.time_s < 121.:
            ref._advance(min(121., ref.time_s+30.), single_window=True)
        assert catalogs and all(keys == [("earth", "surface"), ("SC-37", "hull")] for keys in catalogs)
        assert w.events and w.events == ref.events and w.frame == ref.frame
        assert w.flight.native.trajectory_info() == ref.flight.native.trajectory_info()
        np.testing.assert_array_equal(w.state_rows(), ref.state_rows())


def test_native_coast_does_not_cross_scheduled_impulse():
    with closing(FlightWorld()) as w, closing(FlightWorld()) as ref:
        for item in (w, ref):
            item.flight.schedule(parse_plan(_plan(item, "SC-37",
                impulse("kick", 74.125, [.5, 0., 0.], 1200.))), 0.)
        while w.time_s < 300.:
            w.step_towards(300.)
        while ref.time_s < 300.:
            ref.step_window(300.)
        assert w.flight.executions["SC-37"].applied == {"kick"}
        assert w.flight.status() == ref.flight.status()
        assert w.motion_revision == ref.motion_revision
        np.testing.assert_array_equal(w.state_rows(), ref.state_rows())


@pytest.mark.parametrize("scene", ["solar", "ferry"])
def test_compact_batches_match_full_jolt_on_crossings_and_separations(scene):
    with closing(FlightWorld(scene)) as w:
        # Repeat passes on alternate sides of tangency, retaining all original
        # large-coordinate rows. Include independent pairs on the same chord.
        times = [float(t) for t in range(31)]
        w.flight.advance_to_boundary(times[-1], event_body_ids=())
        rows = w.reader.sample_trajectory(times, pair_frame=w.flight.relative_pair is not None)
        for i in range(1, len(times), 4):
            for slot in ([-1, -3] if scene == "solar" else [-1]):
                base = rows[i:i+2, slot-1, :3]
                rows[i:i+2, slot, :3] = base+np.array([[-50., i % 12, 0.], [50., i % 12, 0.]])
        full = dict(w._window_contacts(times, rows, 0., False))
        compact = dict(w._window_contacts(times, rows, 0., True))
        assert any(full.values())
        assert [compact.get(i, []) for i in full] == list(full.values())


def test_batched_ticks_record_contact_and_execute_the_later_impulse(monkeypatch):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=1000.)
        other = "SC-37"
        fuel = w.flight.crafts[other].fuel_mass_kg
        w.flight.schedule(parse_plan(_plan(w, other,
            impulse("first", .123, [.1, 0., 0.], 1200.), impulse("later", .48, [1., 0., 0.], 1200.))), 0.)
        w.paused = False
        monkeypatch.setattr("the_orbit_game.game.flight_world.MAX_TRAJECTORY_ROWS", 3*len(w.bodies))
        w.step_ticks(10)
        event, = w.events
        assert event["kind"] == "contact" and event["source"] == "Jolt"
        assert not w.paused and .123 < event["time_s"] < .48 < w.time_s == .5
        assert w.flight.executions[other].applied == {"first", "later"}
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


@pytest.mark.parametrize("primary", ["earth", "moon"])
def test_jolt_surface_begin_rearms_only_after_separation_and_keeps_schedule(primary):
    level = scene_index()[0]
    del level["pair"]
    level.update(count=2, primary=primary, pilot="SC-01", target="SC-02")
    with closing(FlightWorld(scenes=[level])) as w:
        ship = "SC-01"
        particle = w.flight.sim.particles[w.flight.body_indices[ship]]
        particle.x, particle.y, particle.z = w.bodies[primary]["radius"]+105., 0., 0.
        particle.vx, particle.vy, particle.vz = -200., 300., 0.
        w.flight.sim.reset_integrator()
        w.flight.bind()
        w.flight.schedule(parse_plan(_plan(w, ship, impulse("exit", 1., [400.,0.,0.], 1200.),
                                            impulse("return", 3., [-400.,0.,0.], 1200.))), 0.)
        w.paused = False
        for _ in range(100):
            w.step(.05)
        assert not w.paused and not w.stopped and w.time_s == 5.
        assert w.flight.executions[ship].applied == {"exit", "return"}
        first, second = w.events
        assert .45 < first["time_s"] < .51 and 3.8 < second["time_s"] < 4.7
        for event in w.events:
            assert event["source"] == "Jolt" and event["kind"] == "contact"
            assert event["bodies"] == [primary, ship] and event["shapes"] == ["surface", "hull"]
            assert event["reason"] == "天体表面接触"


def test_surface_contacts_share_a_window_and_rollback_with_it(monkeypatch):
    with closing(FlightWorld()) as w:
        radius = w.bodies["earth"]["radius"]
        for i, ship in enumerate(("SC-37", "SC-64")):
            particle = w.flight.sim.particles[w.flight.body_indices[ship]]
            particle.x, particle.y, particle.z = radius+40.+i*20., 1000.*i, 0.
            particle.vx, particle.vy, particle.vz = -200., 0., 0.
        w.flight.sim.reset_integrator()
        w.flight.bind()
        original = w.jolt.shapes
        def interrupted(*args):
            if args[-2] >= .35:
                raise TimeoutError("last sweep")
            return original(*args)
        with monkeypatch.context() as patch:
            patch.setattr(w.jolt, "shapes", interrupted)
            with pytest.raises(TimeoutError, match="last sweep"):
                w.step_ticks(10)
        assert w.time_s == 0. and not w.events and not w._touching
        w.paused = False
        revisions = w.motion_revision, w.service.context_revision
        w.step_ticks(10)
        w.step_ticks(10)
        assert not w.paused and w.time_s == 1. and revisions == (w.motion_revision, w.service.context_revision)
        first, second = w.events
        assert 0. < first["time_s"] < second["time_s"] < .35
        assert first["bodies"] == ["earth", "SC-37"] and second["bodies"] == ["earth", "SC-64"]


def test_capture_rewind_rearms_only_separated_jolt_pairs(monkeypatch):
    with closing(FlightWorld()) as w:
        _translation(w, closing_speed=1000.)
        w.arm_lock(*PAIR)  # The ports meet near .4 s, too fast to lock.
        crossing, sustained = ("SC-37", "SC-64"), ("SC-36", "SC-65")

        def place(pair, separation, speed):
            sim = w.flight.sim
            a, b = (sim.particles[w.flight.body_indices[key]] for key in pair)
            b.x, b.y, b.z = a.x+separation, a.y, a.z
            b.vx, b.vy, b.vz = a.vx+speed, a.vy, a.vz
            sim.reset_integrator()
            sim.dt = .75
            w.flight.bind()

        # Both pairs contact before the port hit on one chord. Only the
        # second pair still overlaps when IAS15 rewinds to the port hit.
        place(crossing, 40., -250.)
        place(sustained, 12., -10.)
        before = w.state_rows()
        shapes = w.jolt.shapes

        def timeout(keys, owners, rows, start, end):
            if start == end:
                raise TimeoutError("boundary overlap")
            return shapes(keys, owners, rows, start, end)

        with monkeypatch.context() as patch:
            patch.setattr(w.jolt, "shapes", timeout)
            with pytest.raises(TimeoutError, match="boundary overlap"):
                w.step_window(.75)
        assert w.time_s == 0. and not w.events and not w._touching
        np.testing.assert_array_equal(w.state_rows(), before)
        w.step_window(.75)
        assert .35 < w.time_s < .45 and not w.locked
        assert w._touching == {frozenset(sustained), frozenset(PAIR)}
        assert [tuple(e["bodies"]) for e in w.events] == [crossing, sustained, PAIR]
        # Reverse the relative motion. Re-entry on the very next chord
        # must report a new begin without duplicating either ongoing contact.
        place(crossing, -60., 250.)
        w.step_window(.75)
        assert [tuple(e["bodies"]) for e in w.events] == [crossing, sustained, PAIR, crossing]


@pytest.mark.parametrize("authorized,speed,reason", [(False, 60., "授权"), (True, 200., "速度")])
def test_contact_only_reports_the_first_boundary_without_canceling_burn(authorized, speed, reason):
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
        assert event["time_s"] < 9. and w.time_s == 10. and not w.paused and not w.locked
        assert w.flight.crafts[other].fuel_mass_kg < fuel
        assert w.flight.executions[other].applied == {"later"}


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
    monkeypatch.setattr("the_orbit_game.game.flight_world.scene_index", lambda: [level])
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
        assert not w.locked and not w.stopped and w.time_s == 20.
