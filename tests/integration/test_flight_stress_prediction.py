"""Filter local review columns without reducing the IAS15 world."""
from contextlib import closing
import json
import time
from types import SimpleNamespace

import numpy as np
import pytest

from the_orbit_game.game import flight_planner
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_window import impulse, sample_pair_preview
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.future import ManeuverFuture
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.preview import PredictionCache, calculate
from the_orbit_game.runtime.future_wire import FUTURE_MAGIC_V2, HEADER_PREFIX
from tests.integration.test_flight_burn_fit import BODY, draft, review


PAIR = ("SC-01", "SC-02")


def _plan(world, body):
    return dict(schema="the_orbit_game.maneuver-plan.v1", id="trial", revision=1, body_id=body,
                scene_frame=world.axes, segments=[impulse("start", 3., [.01, 0., 0.], 1200.),
                                                  impulse("end", 19., [-.01, 0., 0.], 1200.)])


def _preview(planner, body, seconds, samples, *, watch="SC-1000", request_id="preview"):
    world = planner.world
    command = dict(command="maneuver.preview", request_id=request_id, stream_instance_id=world.session_id,
                   effective_time_s=0., horizon_s=seconds, samples=samples, body_id=body,
                   reference_body_id="earth", target_body_id=PAIR[1], watch_ids=[watch],
                   plan=_plan(world, body))
    ack = planner.handle(command)
    assert ack.get("queued"), ack
    assert "preview_token" not in ack and not planner.lookup_request(request_id)
    deadline = time.monotonic()+35
    while time.monotonic() < deadline:
        for packet in planner.poll():
            if packet.get("request_id") == request_id and not packet.get("progress"):
                assert packet["ok"], packet.get("error")
                assert packet["review"]["reviewed_bodies"] == len(world.bodies)
                assert PAIR_DELTA not in json.dumps(packet)
                return packet
        time.sleep(.005)
    pytest.fail("No terminal flight preview")


def test_solar_manual_burn_filters_before_review_and_preserves_full_metadata(monkeypatch):
    seen = []
    original = flight_planner.review

    def observe(frozen, preview, command):
        seen.append(set(preview["tracks_m"]))
        return original(frozen, preview, command)

    monkeypatch.setattr(flight_planner, "review", observe)
    with closing(FlightWorld("solar")) as world, closing(FlightPlanner(world)) as planner:
        command = draft(world, thrust=world.bodies[BODY]["thrust_n"])
        command["plan"]["segments"][0]["delta_v_m_s"] = 1.
        command.update(horizon_s=7200., samples=601, view_reference_body_id="SC-64", watch_ids=["SC-24"])
        snapshot = world.service.snapshot()
        result = review(planner, command)
        assert result.get("preview_token"), result.get("error", result.get("review"))
        assert result["review"]["reviewed_bodies"] == len(world.bodies)
        visible = {BODY, "earth", "SC-64", "SC-24"}
        retained, = seen
        assert visible | set(PAIR) | {PAIR_DELTA} <= retained < set(world.bodies) | {PAIR_DELTA}
        preview = result["preview"]
        assert set(preview["burn_fit"]["ideal"]["tracks_m"]) == visible
        # Replay the same powered plan without IPC filtering. All 601 samples,
        # both event sides and the complete ordinary scene metadata must match.
        request = dict(command="maneuver.preview", purpose="confirm", required_body_ids=[*world.bodies, PAIR_DELTA],
                       horizon_s=7200., samples=601, plan=preview["burn_fit"]["plan"])
        with closing(PredictionCache()) as cache:
            full = calculate(snapshot, request, cache=cache)
        for field in ("times_s", "sample_kinds", "nodes", "crafts", "final_states"):
            assert preview[field] == full[field]
        for field in ("tracks_m", "velocities_m_s"):
            assert preview[field] == {key: full[field][key] for key in visible}
        for event, expected in zip(preview["trajectory_events"], full["trajectory_events"], strict=True):
            assert event["time_s"] == expected["time_s"]
            for side in ("left", "right"):
                assert event[side] == {key: expected[side][key] for key in visible}
        assert world.time_s == 0. and not world.flight.executions and not world.events


def test_solar_replay_reselects_watched_tracks_from_full_branch():
    with closing(FlightWorld("solar")) as world, closing(FlightPlanner(world)) as planner:
        first = _preview(planner, BODY, 30., 61, watch="SC-64")
        second = _preview(planner, BODY, 30., 61, watch="SC-24", request_id="replay")
        a, b = first["preview"], second["preview"]
        assert b["trajectory_cache_hit"] and a["trajectory_id"] == b["trajectory_id"]
        assert set(a["tracks_m"]) == {BODY, "earth", PAIR[1], "SC-64"}
        assert set(b["tracks_m"]) == {BODY, "earth", PAIR[1], "SC-24"}
        assert a["nodes"] == b["nodes"] and a["tracks_m"][BODY] == b["tracks_m"][BODY]
        assert first["preview_token"] != second["preview_token"]


@pytest.mark.parametrize("seconds,samples", [(30., 61), (7200., 601), (600., 1025)])
def test_complete_stress_preview(seconds, samples):
    with closing(FlightWorld("stress")) as world, closing(FlightPlanner(world)) as planner:
        assert world.flight.sim.N == 2000
        result = _preview(planner, PAIR[0], seconds, samples)
        assert not world.flight.executions and world.time_s == 0.
        assert result.get("preview_token"), result.get("review")
        preview = result["preview"]
        assert preview["times_s"][0] == 0. and preview["times_s"][-1] == seconds
        assert len(preview["times_s"]) == min(samples, 262144//(len(world.bodies)+1)-4)
        assert [event["time_s"] for event in preview["trajectory_events"]] == [3., 19.]
        assert set(preview["tracks_m"]) == {*PAIR, "SC-1000", "earth"}
        assert len(preview["pair_delta"]["states"]) == len(preview["times_s"])
        for t, dv in ((3., .01), (19., -.01)):
            left = sample_pair_preview(preview, t, "left")
            right = sample_pair_preview(preview, t, "right")
            assert right[3]-left[3] == pytest.approx(dv, abs=1e-12)
        if seconds == 30.:
            packet = planner.handle(dict(command="maneuver.commit", request_id="commit",
                stream_instance_id=world.session_id, body_id=PAIR[0], preview_token=result["preview_token"]))
            assert packet["accepted_nodes"] == ["start", "end"]
            world.step(30.)
            np.testing.assert_allclose(world.pair_delta()["state"], sample_pair_preview(preview, 30.),
                                       rtol=0., atol=1e-7)


@pytest.mark.parametrize("scene,hidden", [("stress", "SC-2000"), ("solar", "SC-100")])
def test_unwatched_body_can_block_confirmation(scene, hidden):
    with closing(FlightWorld(scene)) as world, closing(FlightPlanner(world)) as planner:
        # Move an ordinary unselected ship into a crossing path with SC-03.
        # The candidate has no requested display trail and must reach Jolt.
        p, other = (world.flight.sim.particles[world.flight.body_indices[key]] for key in ("SC-03", hidden))
        other.x, other.y, other.z = p.x+30., p.y, p.z
        other.vx, other.vy, other.vz = p.vx-20., p.vy, p.vz
        world.flight.sim.reset_integrator()
        world.flight.bind()
        result = _preview(planner, "SC-03", 30., 61, watch="SC-64")
        assert not result.get("preview_token") and result["review"]["failures"]
        hit = result["review"]["contact"]
        assert set(hit["bodies"]) == {"SC-03", hidden}
        assert hit["shapes"] == ["hull", "hull"]
        assert hidden not in result["preview"]["tracks_m"]
        assert result["preview"]["times_s"][-1] == hit["time_s"]
        assert not world.events and world.time_s == 0.


def test_stress_ft2_keeps_unselected_reference_maneuvers():
    with closing(FlightWorld("stress")) as world, closing(ManeuverFuture()) as future:
        # An undisplayed craft executes both burns. It must still define the
        # RTN frame of a selected craft's subsequent impulse in the worker.
        world.flight.schedule(parse_plan(_plan(world, "SC-37")), 0.)
        own = _plan(world, "SC-1000")
        own["segments"] = [dict(impulse("out", 21., [.25, 0., 0.], 1200.),
                                direction=dict(mode="frame", frame="RTN", reference_body_id="SC-37",
                                               vector=[1., 0., 0.]))]
        world.flight.schedule(parse_plan(own), 0.)
        before = world.state_rows().copy()
        args = SimpleNamespace(future_samples=61, future_max_points=262144, future_horizon=30.,
                               future_body_ids=["SC-1000"], mode="tcp", position_scale=1.)
        assert future.request(world.service, args)
        packet = future.pop_ready(wait=True)
        magic, nbytes, offset = HEADER_PREFIX.unpack_from(packet)
        assert magic == FUTURE_MAGIC_V2
        header = json.loads(packet[HEADER_PREFIX.size:HEADER_PREFIX.size+nbytes])
        tracks = {trail["id"]: trail for trail in header["trails"]}
        assert set(tracks) == {*PAIR, "SC-1000"} | (set(world.bodies)-set(world.flight.crafts))
        assert header["pair_delta"]["ids"] == list(PAIR)
        assert [event["time_s"] for event in header["trajectory_events"]] == [3., 19., 21.]
        assert "SC-37" not in json.dumps(header)
        np.testing.assert_array_equal(world.state_rows(), before)
        assert not world.flight.nodes and world.time_s == 0.
        world.step(30.)
        selected = tracks["SC-1000"]
        end = np.frombuffer(packet, dtype="<f8", offset=offset).reshape(-1, 7)[selected["offset"]+selected["count"]-1]
        assert end[0] == 30.
        np.testing.assert_allclose(end[1:], world.state_rows()[world.bodies["SC-1000"]["index"]],
                                   rtol=0., atol=1e-7)
