"""Realizable main-engine directions, actuator state, and confirmation boundaries."""
from copy import deepcopy
import math

import numpy as np
import pytest

from the_orbit_game.game.flight_attitude import Attitude, axes
from the_orbit_game.game.flight_geometry import SweepLayout
from the_orbit_game.game.flight_steering import Steering, earliest_ignition, time_burns
from the_orbit_game.game.flight_window import impulse
from the_orbit_game.maneuvers.model import Direction, ManeuverError, Plan, Segment
from tests.integration.test_flight_burn_fit import BODY, commit, draft, lab, review


def _nose(degrees):
    t = math.radians(degrees)
    return (math.sin(t), 0., -math.cos(t))


def _initial(**options):
    return np.array([0., 0., 0., 1.]), np.zeros(3), dict(turn_deg_s=30., **options), 0.


def _burn(key, start, dt, left, right=None):
    aim = (Direction("vector", vector=_nose(left)) if right is None else
           Direction("curve", keys=((0., _nose(left)), (dt, _nose(right)))))
    return Segment(key, "burn", start, dt, 1200., aim, ((0., 100.), (dt, 100.)))


def _plan(*nodes):
    return Plan("a", "slews", 1, BODY, nodes)


def test_slew_and_actuator_limits_use_current_mass_and_delay():
    initial = _initial(turn_delay_s=.4, torque_nm=10., dry_inertia_kg_m2=100., fuel_inertia_m2=1.)
    full = earliest_ignition(initial, _nose(90.), 100.)
    empty = earliest_ignition(initial, _nose(90.), 0.)
    assert full == pytest.approx(.4+2.*math.sqrt(math.pi/.1))
    assert empty < full
    with pytest.raises(ManeuverError, match="转向时间不足"):
        Steering(initial, _plan(_burn("A", full-.01, 5., 90.)), 100.)
    guide = Steering(initial, _plan(_burn("A", full, 5., 90.)), 100.)
    np.testing.assert_allclose(guide.sample(.3)[0], initial[0])
    assert math.hypot(*guide.sample(1.4)[1]) == pytest.approx(.05)
    np.testing.assert_allclose(-axes(guide.sample(full)[0])[:, 2], _nose(90.), atol=1.e-12)
    # A half-turn reserve would displace the second burn past the limit.
    timed = time_burns(_initial(), _plan(_burn("A", 0., 1., 3.), _burn("B", 7., 1., 6.)), 100., 8., True)
    assert timed.segments[0].start_s == pytest.approx(.1) and timed.duration_s == 8.


def test_tracking_and_nozzle_recentre_include_continuous_braking():
    initial = _initial(gimbal_deg=4., gimbal_rate_deg_s=2., torque_nm=50.,
                       dry_inertia_kg_m2=100., fuel_inertia_m2=1.)
    plan = _plan(_burn("A", 10., 4., 0., 24.), _burn("B", 50., 1., 15.))
    guide = Steering(initial, plan, 100.)
    a, _ = guide.burns
    assert a["tracking_deg_s"] == pytest.approx(5.)
    assert a["nozzle_rate_deg_s"] == pytest.approx(1.)
    for t in (10., 11., 12., 13., 14.):
        q, omega = guide.sample(t)
        np.testing.assert_allclose(-axes(q)[:, 2], _nose((t-10.)*5.), atol=1.e-11)
        assert math.degrees(guide.nozzle(t)) == pytest.approx(t-10.)
        assert math.degrees(math.hypot(*omega)) == pytest.approx(5.)
    assert 0. < math.hypot(*guide.sample(14.1)[1]) < math.radians(5.)
    assert math.degrees(guide.nozzle(15.)) == pytest.approx(2.)
    assert guide.nozzle(16.) == 0.
    with pytest.raises(ManeuverError, match="喷管"):
        Steering(initial, _plan(_burn("fast", 10., .5, 0., 30.)), 100.)
    # Replacing a moving curve preserves its prefix, and starts recentering
    # from its actual nozzle offset at the new activation time.
    pose = Attitude(initial[0], 30.)
    pose.follow(guide, 0.)
    pose.advance(11.)
    release = Steering((*guide.sample(12.), initial[2], guide.nozzle(12.)), None, 100.)
    pose.follow(release, 1.)
    assert pose.packet()["nozzle_deg"] == pytest.approx(1.)
    pose.advance(1.)
    assert pose.packet()["nozzle_deg"] == pytest.approx(2.)
    pose.advance(.5)
    assert pose.packet()["nozzle_deg"] == pytest.approx(1.)


def test_automatic_port_sweeps_use_both_orientations_without_changing_radius():
    initial = _initial()
    pose = Attitude(initial[0], 30.)
    pose.follow(Steering(initial, _plan(_burn("A", 10., 4., 90., 114.)), 100.), 0.)
    layout = SweepLayout([0], [.15])
    center = np.array([0., 0., -14.65])
    p = np.zeros((1, 3))
    row, = layout.rows(p, p, [(0, BODY, center)], {BODY: pose}, 9., 12.)
    assert row[0] == .15
    np.testing.assert_allclose(row[1:4], np.multiply(_nose(60.), 14.65), atol=1.e-12)
    np.testing.assert_allclose(row[4:7], np.multiply(_nose(102.), 14.65), atol=1.e-12)
    times = list(pose.edges(8., 13., math.radians(.1)))
    assert len(times) >= 660 and times[-1] == 13.
    assert not list(pose.edges(0., 6., math.radians(.1)))


def test_main_engine_slews_only_after_confirmation_and_releases_on_abort():
    with lab() as (world, planner):
        pose = world._attitudes[BODY]
        initial = pose.q.copy()
        opposite = axes(initial)[:, 2]
        nodes = [impulse("flip", 0., opposite*100., 1200.)]
        assert not planner.handle(draft(world, thrust=120001., request_id="excess"))["ok"]
        stale = review(planner, draft(world, nodes=nodes, thrust=120000., request_id="before"))
        assert stale.get("preview_token"), stale
        world.point(BODY, -opposite, sequence=1)
        assert not commit(world, planner, stale)["ok"]
        packet = review(planner, draft(world, nodes=nodes, thrust=120000., request_id="after"))
        assert packet.get("preview_token"), packet
        fit = packet["preview"]["burn_fit"]
        burn, = fit["plan"]["segments"]
        turn, = fit["steering"]["burns"]
        assert burn["start_s"] >= turn["turn_s"]-1.e-9 and turn["turn_deg"] > 170.
        assert world._attitudes[BODY].program is None and not world.flight.executions
        np.testing.assert_allclose(world._attitudes[BODY].q, initial, atol=1.e-14)
        assert commit(world, planner, packet)["ok"]
        with pytest.raises(ValueError, match="自动机动"):
            world.point(BODY, opposite, sequence=2)
        world.step(burn["start_s"])
        np.testing.assert_allclose(-axes(world._attitudes[BODY].q)[:, 2], burn["direction"]["vector"], atol=1.e-10)
        assert world.flight.crafts[BODY].fuel_mass_kg == 8000.
        req = dict(command="maneuver.abort", request_id="stop", body_id=BODY, stream_instance_id=world.session_id,
                   confirmed=True, plan_id=packet["plan_id"], revision=packet["revision"])
        assert planner.handle(req)["ok"]
        world.point(BODY, opposite, sequence=2)


def test_revision_releases_only_at_boundary_and_manual_turn_uses_ship_inertia():
    with lab() as (world, planner):
        hw = world.bodies[BODY]["hardware"]
        hw.update(turn_delay_s=.25, torque_nm=100., dry_inertia_kg_m2=100., fuel_inertia_m2=.1)
        goal = axes(world._attitudes[BODY].q)[:, 2]
        world.point(BODY, goal, sequence=1)
        before = world._attitudes[BODY].q.copy()
        world.step(.2)
        np.testing.assert_array_equal(world._attitudes[BODY].q, before)
        world.step(.55)
        assert math.hypot(*world._attitudes[BODY].omega) == pytest.approx(.5*100./900.)
        first = review(planner, draft(world, request_id="initial"))
        assert first.get("preview_token") and commit(world, planner, first)["ok"]
        old = deepcopy(world._attitudes[BODY])
        req = draft(world, request_id="replace")
        req.pop("burn_fit")
        req["plan"]["revision"] = 2
        req.update(replace_active=True, effective_time_s=world.time_s+12.)
        new = review(planner, req)
        assert new.get("preview_token"), new
        ack = planner.handle(dict(command="maneuver.update", request_id="change", body_id=BODY,
                            stream_instance_id=world.session_id, preview_token=new["preview_token"]))
        assert ack["ok"], ack
        world.step(11.)
        np.testing.assert_allclose(world._attitudes[BODY].q, old.at(11.), atol=1.e-12)
        world.step(1.)
        assert world._attitudes[BODY].program is None
        world.point(BODY, goal, sequence=2)
