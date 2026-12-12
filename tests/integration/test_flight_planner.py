"""Exercise the local command adapter with isolated IAS15 and real Jolt."""
from contextlib import closing
import time

import pytest

from cde2.game.flight_planner import FlightPlanner, sample_preview
from cde2.game.flight_window import impulse
from cde2.game.flight_world import FlightWorld


def command(planner, key, name, **fields):
    return planner.handle(dict(command=name, request_id=key, stream_instance_id=planner.world.session_id,
                               body_id="SC-37", **fields))


def preview(planner, nodes, **fields):
    w = planner.world
    plan = dict(schema="cde2.maneuver-plan.v1", id="manual", revision=1, body_id="SC-37",
                scene_frame=w.flight.units.frame, segments=nodes)
    first = command(planner, "verify", "maneuver.preview", plan=plan, effective_time_s=w.time_s,
                    samples=121, reference_body_id="earth", view_reference_body_id="SC-64",
                    watch_ids=["SC-24", "SC-58"], **fields)
    assert first.get("queued"), first
    deadline = time.monotonic()+30
    while time.monotonic() < deadline:
        for result in planner.poll():
            if result.get("request_id") == "verify" and not result.get("progress"):
                assert result["ok"], result.get("error")
                return result
        time.sleep(.01)
    pytest.fail("complete preview timeout")


def test_two_impulses_review_and_receipts():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        initial = world.flight.crafts["SC-37"].fuel_mass_kg
        nodes = [impulse("launch",1.,[.2,0,0],1200.), impulse("match",3.,[0.,.1,0.],1200.)]
        cmd = dict(target_body_id="SC-64", arrivals_s=[60.,120.], departures_s=[0.,10.], reference_body_id="earth")
        assert command(planner,"start","flight.window",**cmd)["ok"]
        assert command(planner,"cancel","flight.cancel_window")["cancelled"]
        result = preview(planner,nodes,horizon_s=10.)
        assert world.time_s == 0. and world.flight.crafts["SC-37"].fuel_mass_kg == initial
        assert result.get("preview_token"), result.get("review")
        assert set(result["preview"]["tracks_m"]) == {"SC-37", "SC-64", "SC-24", "SC-58", "earth"}
        left = sample_preview(result["preview"], "SC-37", 1., "left")
        right = sample_preview(result["preview"], "SC-37", 1., "right")
        assert left[:3] == right[:3] and right[3]-left[3] == pytest.approx(.2)
        token = result["preview_token"]
        accepted = command(planner,"confirm","maneuver.commit",preview_token=token)
        assert accepted["accepted_nodes"] == ["launch","match"]
        assert not command(planner,"replay","maneuver.commit",preview_token=token)["ok"]
        world.step(4.)
        events = [evt["node_id"] for evt in planner.poll() if evt.get("status") == "executed"]
        assert events == ["launch","match"]
        assert not [evt for evt in planner.poll() if evt.get("status") == "executed"]
        assert initial-world.flight.crafts["SC-37"].fuel_mass_kg == pytest.approx(result["review"]["fuel_kg"])


def test_running_review_cancelled_exactly_once(monkeypatch):
    from threading import Event
    started, resume = Event(), Event()

    def wait_for_cancel(*_):
        started.set()
        assert resume.wait(10)
        return {"failures": []}

    monkeypatch.setattr("cde2.game.flight_planner.review", wait_for_cancel)
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        plan = dict(schema="cde2.maneuver-plan.v1", id="manual", body_id="SC-37",
                    scene_frame=world.flight.units.frame, segments=[impulse("one", 1., [.1, 0., 0.], 1200.)])
        try:
            assert command(planner, "verify", "maneuver.preview", plan=plan, effective_time_s=0.,
                           samples=10, horizon_s=5.)["queued"]
            deadline = time.monotonic()+10.
            while not started.is_set() and time.monotonic() < deadline:
                assert not planner.poll()
                started.wait(.005)
            assert started.is_set() and planner.review_bytes > 0
            assert not planner.service.previews and not planner.ready
            for request_id, expected in (("cancel", True), ("cancel", True), ("again", False)):
                ack = command(planner, request_id, "maneuver.cancel_preview", prediction_request_id="verify")
                assert ack["cancelled"] is expected
            [terminal] = planner.poll()
            assert terminal["code"] == "preview_superseded" and planner.review_bytes > 0
        finally:
            resume.set()
        [held] = planner.reviews.values()
        held.task.result(timeout=10)
        assert not planner.poll() and not planner.ready and not planner.service.previews
        assert not planner.reviews and not planner.review_bytes
        assert command(planner, "query", "maneuver.result", target_request_id="verify")["result"] == terminal


def choose(planner, terminal, clearance):
    cmd = dict(target_body_id="SC-64", arrivals_s=[1560.+300.*i for i in range(11)],
               departures_s=[60.+120.*i for i in range(11)], reference_body_id="earth",
               clearance_m=clearance, relative_velocity_m_s=terminal)
    assert command(planner,"scan","flight.window",**cmd)["ok"]
    cells = []
    deadline = time.monotonic()+20
    while time.monotonic() < deadline:
        for result in planner.poll():
            if result.get("request_id") != "scan":
                continue
            assert result["ok"], result
            if result.get("progress"):
                cells.extend(result["cells"])
            else:
                assert result["complete"] and len(cells) == 121
                return min((c for c in cells if c["status"] == "estimate"), key=lambda c: c["delta_v_m_s"])
        time.sleep(.002)
    pytest.fail("window scan timeout")


@pytest.mark.parametrize("velocity,distance", [([0.,0.,0.],1000.), (None,5000.), (None,0.)])
def test_transfer_review(velocity, distance):
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        chosen = choose(planner, velocity, distance)
        assert world.time_s == 0 and not world.flight.executions
        result = preview(planner, chosen["segments"], constraint=chosen["constraint"],
                         target_body_id="SC-64", horizon_s=chosen["arrival_s"]+120.)
        assert result.get("preview_token"), result.get("review")
        report = result["review"]
        assert not report["failures"] and not world.flight.executions
        if velocity is not None:
            assert report["arrival_speed_m_s"] < .1 and report["position_error_m"] < 50.
            assert len(result["preview"]["nodes"]) == 2
            accepted = command(planner,"match","maneuver.commit",preview_token=result["preview_token"])
            assert accepted["accepted_nodes"] == ["N01","N02"]
            initial = world.flight.crafts["SC-37"].fuel_mass_kg
            world.step(chosen["arrival_s"]+.1)
            assert initial-world.flight.crafts["SC-37"].fuel_mass_kg == pytest.approx(report["fuel_kg"])
            assert [p["node_id"] for p in planner.poll() if p.get("status") == "executed"] == ["N01","N02"]
        elif distance:
            assert abs(report["clearance_m"]-distance) < 50.
            assert report["arrival_speed_m_s"] > 1. and not report["contact"]
        else:
            assert report["contact"]["shapes"] == ["hull","hull"]
            assert result["preview"]["times_s"][-1] == report["contact"]["time_s"]
            assert not world.events and not world.locked
