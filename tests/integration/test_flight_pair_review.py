"""Exercise preview, Jolt review and FT2 where one inertial ULP exceeds a port gap."""
from contextlib import closing
import json
import time
from types import SimpleNamespace

import numpy as np
import pytest

from the_orbit_game.game import flight_world
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_window import impulse, sample_pair_preview
from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.future import ManeuverFuture
from the_orbit_game.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX


PAIR = ("SC-01", "SC-02")


@pytest.fixture
def formation(monkeypatch):
    scene = flight_world.scene_index()[0]
    scene.update(count=3)
    scene["pair"]["tilt_deg"] = 0.
    monkeypatch.setattr(flight_world, "scene_index", lambda: [scene])
    with closing(flight_world.FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        flight = world.flight
        follower, anchor = (flight.sim.particles[flight.body_indices[k]] for k in PAIR)
        anchor.x, anchor.y, anchor.z = 4.5e12, 4.5e12, 0.
        anchor.vx, anchor.vy, anchor.vz = 0., 0., 0.
        follower.x, follower.y, follower.z = 0., -29.6002, 0.
        follower.vx, follower.vy, follower.vz = 0., 0., 0.
        flight.sim.reset_integrator()
        flight.bind()
        yield planner, follower


def _preview(planner, request, body, segments, **fields):
    world = planner.world
    plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="formation", revision=1, body_id=body,
                scene_frame=world.axes, segments=segments)
    ack = planner.handle(dict(command="maneuver.preview", request_id=request, stream_instance_id=world.session_id,
                              effective_time_s=world.time_s, horizon_s=1., samples=3,
                              body_id=body, plan=plan, **fields))
    assert ack.get("queued"), ack
    until = time.monotonic()+30
    while time.monotonic() < until:
        for result in planner.poll():
            if result.get("request_id") == request and not result.get("progress"):
                assert result.get("preview_token"), result.get("error", result.get("review"))
                assert PAIR_DELTA not in json.dumps(result)
                return result
        time.sleep(.005)
    pytest.fail("No completed formation preview")


def _commit(planner, result):
    ack = planner.handle(dict(command="maneuver.commit", request_id="commit", body_id=result["body_id"],
                              stream_instance_id=planner.world.session_id, preview_token=result["preview_token"]))
    assert ack["ok"], ack


def _future(world):
    args = SimpleNamespace(future_samples=3, future_max_points=4096, future_horizon=1., mode="tcp",
                           position_scale=1.)
    with closing(ManeuverFuture()) as future:
        assert future.request(world.service, args)
        packet = future.pop_ready(wait=True)
    magic, nbytes, offset = HEADER_PREFIX.unpack_from(packet)
    assert magic == FUTURE_MAGIC_V2
    header = json.loads(packet[HEADER_PREFIX.size:HEADER_PREFIX.size+nbytes])
    assert PAIR_DELTA not in json.dumps(header)
    assert {t["id"] for t in header["trails"]} == set(world.bodies)
    assert header["origin_revision"] == world.origin_revision
    assert header["motion_revision"] == world.motion_revision
    assert header["context_revision"] == world.service.context_revision
    delta = header["pair_delta"]
    assert delta["ids"] == list(PAIR)
    rows = np.frombuffer(packet, dtype="<f8", offset=offset).reshape(-1, 7)
    assert delta["offset"] == sum(t["count"] for t in header["trails"])
    assert delta["count"] + delta["offset"] == len(rows)
    return header, rows[delta["offset"]:]


@pytest.mark.parametrize("own,target", [PAIR, PAIR[::-1]])
def test_powered_port_translation_carries_both_differential_tracks(formation, own, target):
    planner, _ = formation
    world = planner.world
    result = _preview(planner, "finite", own, [], target_body_id=target, port_mm_s=[0., 0., 1.],
                      burn_fit=dict(mode="auto", thrust_n=1.))
    preview = result["preview"]
    fit = preview["burn_fit"]
    burn, = fit["plan"]["segments"]
    assert burn["kind"] == "burn" and burn["id"] == "translation"
    assert burn["thrust_curve"][0]["thrust_n"] == world.bodies[own]["thrust_n"]
    assert burn["start_s"] == 0 and burn["duration_s"] == pytest.approx(.0001)
    assert sample_pair_preview(fit["ideal"], 0., "right")[4] == pytest.approx(.001)
    assert sample_pair_preview(preview, 0., "right")[4] == 0.
    assert sample_pair_preview(preview, burn["duration_s"], "right")[4] == pytest.approx(.001)
    hit = result["review"]["contact"]
    assert hit["shapes"] == ["A1", "A1"] and hit["time_s"] == pytest.approx(.20005, abs=.0001)
    _commit(planner, result)
    with pytest.raises(ValueError, match="translation"):
        world.arm_lock(own, target)
    world.step(burn["duration_s"])
    world.arm_lock(own, target)
    world.step(.4)
    assert world.locked[own] == target
    assert world.events[0]["time_s"] == pytest.approx(hit["time_s"], abs=.0001)


@pytest.mark.parametrize("own,target", [PAIR, PAIR[::-1]])
def test_submillimetre_preview_contact_and_locked_tracks(formation, own, target):
    planner, _ = formation
    world = planner.world
    result = _preview(planner, "close", own, [], target_body_id=target, port_mm_s=[0., 0., 1.])
    preview = result["preview"]
    hit = result["review"]["contact"]
    assert not world.events and hit["shapes"] == ["A1", "A1"]
    assert hit["time_s"] == pytest.approx(.2, abs=.0001)
    assert preview["times_s"] == [0., hit["time_s"]]
    assert len(preview["pair_delta"]["states"]) == len(preview["times_s"])
    assert sample_pair_preview(preview, 0., "left")[4] == 0.
    assert sample_pair_preview(preview, 0., "right")[4] == pytest.approx(.001)
    assert sample_pair_preview(preview, .1)[1] == pytest.approx(-29.6001, abs=1e-10)
    assert sample_pair_preview(preview, .4) is None
    _commit(planner, result)
    world.arm_lock(own, target)
    world.step(.4)
    assert world.locked[own] == target
    assert world.events[0]["time_s"] == pytest.approx(hit["time_s"], abs=.0001)
    assert world.flight.nodes[0]["origin_revision"] == preview["origin_revision"]
    expected = world.pair_delta()["state"]
    _, rows = _future(world)
    np.testing.assert_array_equal(rows[:, 1:], np.tile(expected, (len(rows), 1)))
    other = _preview(planner, "after", "SC-03", [impulse("tiny", .5, [.01, 0, 0], 1200.)],
                     source="cli", watch_ids=list(PAIR))
    assert sample_pair_preview(other["preview"], world.time_s+.5, "right") == expected


@pytest.mark.parametrize("own,target,sign", [(*PAIR, 1.), (*PAIR[::-1], -1.)])
def test_relative_rtn_constraint_and_future_event(formation, own, target, sign):
    planner, follower = formation
    world = planner.world
    follower.x, follower.y, follower.vx = .01995, -30.0002, .001
    world.flight.sim.reset_integrator()
    world.flight.bind()
    offset = sign*np.array([.02045, -30.0002, 0.])
    radial = offset/np.linalg.norm(offset)
    terminal = sign*np.array([.001, 0., 0.])+.001*radial
    constraint = dict(target_body_id=target, epoch_s=0., context_revision=world.service.context_revision,
                      arrival_s=.5, departure_s=0., clearance_m=float(np.linalg.norm(offset))-29.,
                      position_tolerance_m=1e-9, speed_tolerance_m_s=1e-11, offset_m=offset.tolist(),
                      relative_velocity_m_s=terminal.tolist(), budget_m_s=.002)
    node = impulse("radial", .5, [.001, 0., 0.], 1200.)
    node["direction"] = dict(mode="frame", reference_body_id=target, frame="RTN", vector=[1., 0., 0.])
    result = _preview(planner, "first", own, [node], target_body_id=target, constraint=constraint)
    preview = result["preview"]
    assert preview["pair_delta"]["ids"] == list(PAIR)
    np.testing.assert_allclose(preview["nodes"][0]["direction_inertial"], radial, rtol=0, atol=1e-12)
    assert preview["nodes"][0]["inertial_origin"] == world.inertial_origin
    assert preview["trajectory_events"][0]["sample_index"] == 1
    assert result["review"]["position_error_m"] < 1e-9
    assert result["review"]["speed_error_m_s"] < 1e-11
    repeat = _preview(planner, "repeat", own, [node])
    assert "pair_delta" not in repeat["preview"]
    _commit(planner, result)
    header, rows = _future(world)
    event, = header["trajectory_events"]
    # FT2 may refine the grid around a change in direction. Compare the same
    # physical knots and keep the exact event on the refined grid.
    indices = np.searchsorted(rows[:, 0], preview["times_s"])
    np.testing.assert_array_equal(rows[indices, 0], preview["times_s"])
    assert event["sample_index"] == indices[1] and rows[indices[1], 0] == .5
    for side in ("left", "right"):
        np.testing.assert_allclose(np.ravel(event["pair_delta"][side]),
                                   sample_pair_preview(preview, .5, side), rtol=0., atol=1e-12)
    np.testing.assert_allclose(rows[indices, 1:], preview["pair_delta"]["states"], rtol=0., atol=1e-12)
    for row in rows:
        np.testing.assert_allclose(row[1:], sample_pair_preview(preview, row[0], "right"), rtol=0., atol=1e-12)
