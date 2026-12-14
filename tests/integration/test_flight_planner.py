"""Exercise the local command adapter with isolated IAS15 and real Jolt."""
from contextlib import closing
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner, sample_preview
from the_orbit_game.game.flight_window import impulse
from the_orbit_game.game.flight_world import FlightWorld


def command(planner, key, name, **fields):
    return planner.handle(dict(command=name, request_id=key, stream_instance_id=planner.world.session_id,
                               body_id="SC-37", **fields))


def preview(planner, nodes, *, key="verify", revision=1, delay=0., **fields):
    w = planner.world
    plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="manual", revision=revision, body_id="SC-37",
                scene_frame=w.flight.units.frame, segments=nodes)
    first = command(planner, key, "maneuver.preview", plan=plan, effective_time_s=w.time_s+delay,
                    samples=121, reference_body_id="earth", view_reference_body_id="SC-64",
                    watch_ids=["SC-24", "SC-58"], **fields)
    assert first.get("queued"), first
    deadline = time.monotonic()+30
    while time.monotonic() < deadline:
        for result in planner.poll():
            if result.get("request_id") == key and not result.get("progress"):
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

    monkeypatch.setattr("the_orbit_game.game.flight_planner.review", wait_for_cancel)
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="manual", body_id="SC-37",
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


def window(planner, terminal, clearance, target="SC-64"):
    cmd = dict(target_body_id=target, arrivals_s=[1560.+300.*i for i in range(11)],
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
                return cells
        time.sleep(.002)
    pytest.fail("window scan timeout")


def choose(planner, terminal, clearance):
    return min((c for c in window(planner, terminal, clearance) if c["status"] == "estimate"),
               key=lambda c: c["delta_v_m_s"])


def test_quick_window_excludes_buried_earliest_transfer_but_keeps_safe_alternatives():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        cells = window(planner, [0., 0., 0.], 1000., target="SC-58")
        old = next(c for c in cells if c["departure_s"] == 60. and c["arrival_s"] == 1560.)
        assert old["status"] == "surface" and "segments" not in old and "constraint" not in old
        assert old["periapsis_altitude_m"] == pytest.approx(-499472., abs=1.)
        valid = [c for c in cells if c["status"] == "estimate"]
        assert valid and all(c["periapsis_altitude_m"] > world.bodies["SC-37"]["extent"] for c in valid)
        assert not world.events and not world.flight.executions and world.time_s == 0.


@pytest.mark.parametrize("powered", [False, True])
def test_edited_quick_transfer_checks_periapsis_beyond_preview_without_inventing_contact(powered):
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        # The vessel stays far above Earth throughout this short preview.
        # A retrograde burn makes the coast unsafe well after the preview ends.
        node = impulse("N01", 60., [0., -600., 0.], 1200.)
        node["direction"] = dict(mode="frame", frame="RTN", reference_body_id="earth", vector=[0., -1., 0.])
        constraint = dict(mode="match", target_body_id="SC-64", epoch_s=0.,
                          context_revision=world.service.context_revision, departure_s=60., arrival_s=150.,
                          clearance_m=1000., offset_m=[0., 0., 0.], relative_velocity_m_s=[0., 0., 0.],
                          position_tolerance_m=1.e9, speed_tolerance_m_s=1.e6, budget_m_s=12000.)
        fields = {}
        if powered:
            # Give the ideal trajectory a safe prograde impulse but point the ship backwards.
            node["direction"]["vector"] = [0., 1., 0.]
            world.point("SC-37", -world.state_rows()[world.bodies["SC-37"]["index"], 3:], sequence=1)
            fields["burn_fit"] = dict(mode="nose", thrust_n=120000.)
        events = list(world.events)
        result = preview(planner, [node], constraint=constraint, target_body_id="SC-64", horizon_s=160., **fields)
        report = result["review"]
        assert report["min_altitude_m"] > 100000. and report["periapsis_altitude_m"] < 0.
        if powered:
            assert report["ideal_periapsis_altitude_m"] > 0.
        assert report["contact"] is None and world.events == events and not world.flight.executions
        assert len(report["failures"]) == 1 and "近心点" in report["failures"][0]
        assert not result.get("preview_token") and not planner.ready


def test_powered_flyby_reports_ideal_velocity_error_separately_from_arrival_constraints():
    with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
        chosen = choose(planner, None, 5000.)
        arrival = chosen["arrival_s"]
        result = preview(planner, chosen["segments"], constraint=chosen["constraint"],
                         target_body_id="SC-64", horizon_s=arrival+120.,
                         burn_fit=dict(mode="auto", thrust_n=120000.))
        assert result.get("preview_token"), result.get("error", result.get("review"))
        trajectory = result["preview"]
        fitted = trajectory["burn_fit"]
        assert result["review"]["speed_error_m_s"] is None
        assert result["review"]["periapsis_altitude_m"] > 0.
        assert result["review"]["ideal_periapsis_altitude_m"] > 0.
        assert fitted["comparison_s"] == arrival
        difference = np.subtract(sample_preview(trajectory, "SC-37", arrival, "right"),
                                 sample_preview(fitted["ideal"], "SC-37", arrival, "right"))
        assert fitted["velocity_error_m_s"] > 0.
        assert fitted["velocity_error_m_s"] == pytest.approx(np.linalg.norm(difference[3:]), abs=.0001)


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


def test_local_draft_finite_burn_revision_boundary_and_abort(tmp_path):
    from the_orbit_game.maneuvers.storage import PlanStore
    from the_orbit_game.game.flight_session import FlightSession
    import asyncio

    world = FlightWorld()
    world.service.store = PlanStore(tmp_path)
    session = FlightSession(world, tmp_path / "flight")
    planner = session.planner
    pilot = "SC-37"
    try:
        session.handle(dict(type="command", command="flight.roles", request_id="pilot",
                            stream_instance_id=world.session_id, pilot=pilot, target_id="SC-64"))
        worker = world.service.worker
        assert worker is not None and worker.active is None and not world.service.previews

        def request(key, name, **fields):
            return dict(type="command", command="maneuver."+name, request_id=key, body_id=pilot,
                        stream_instance_id=world.session_id, basis_frame_sequence=world.frame,
                        basis_context_revision=world.service.context_revision,
                        origin_revision=world.origin_revision, **fields)

        burn = dict(id="burn", kind="burn", start_s=0., duration_s=12., isp_s=1200.,
                    direction=dict(mode="vector", vector=[0., 1., 0.]),
                    thrust_curve=[dict(t_s=0., thrust_n=100.), dict(t_s=12., thrust_n=150.)])
        plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="manual", revision=1, body_id=pilot,
                    scene_frame=world.flight.units.frame, segments=[burn])
        assert session.handle(request("save", "save", plan=plan))["saved"]["id"] == "manual"
        assert session.handle(request("list", "list"))["plans"][0]["id"] == "manual"
        template = session.handle(request("load", "load", plan_id="manual"))["plan"]
        assert template["segments"][0]["kind"] == "burn"
        assert not world.flight.executions
        assert not command(planner, "cli", "maneuver.save", plan=plan, source="cli")["ok"]
        initial = world.flight.crafts[pilot].fuel_mass_kg
        first = preview(planner, template["segments"], horizon_s=16.)
        assert world.service.worker is worker
        assert first["review"]["fuel_kg"] > 0 and world.flight.crafts[pilot].fuel_mass_kg == initial
        assert session.handle(request("put", "commit", preview_token=first["preview_token"]))["ok"]
        world.step(1.)
        spent = world.flight.crafts[pilot].fuel_mass_kg
        assert spent < initial
        replacement = request("change", "preview", plan=dict(plan, revision=2), replace_active=True,
                              effective_time_s=world.time_s+2., horizon_s=17., samples=121)
        assert session._bound_request(replacement)
        assert not session.handle(dict(replacement, effective_time_s=world.time_s))["ok"]
        assert not session.handle(dict(replacement, basis_frame_sequence=0))["ok"]
        second = preview(planner, [burn], key="second", revision=2, delay=2., replace_active=True, horizon_s=17.)
        token = second["preview_token"]
        assert not session.handle(request("wrong", "commit", preview_token=token))["ok"]
        assert session.handle(request("apply", "update", preview_token=token))["accepted_nodes"] == ["burn"]
        assert world.flight.executions[pilot].plan.revision == 1
        assert world.flight.replacements[pilot][0] == pytest.approx(3.)
        old = request("old", "abort", confirmed=True, plan_id="manual", revision=1)
        world.step(3.)
        assert world.flight.executions[pilot].plan.revision == 2
        assert world.flight.history[-1]["replaced_at_s"] == pytest.approx(3.)
        assert not session.handle(old)["ok"]
        abort = request("stop", "abort", plan_id="manual", revision=2)
        assert not session.handle(abort)["ok"]
        remaining = world.flight.crafts[pilot].fuel_mass_kg
        assert remaining < spent
        assert session.handle(dict(abort, request_id="confirmed", confirmed=True))["ok"]
        assert world.flight.executions[pilot].status == "aborted"
        world.step(1.)
        assert world.flight.crafts[pilot].fuel_mass_kg == pytest.approx(remaining)
        assert not session.handle(request("replay", "update", preview_token=token))["ok"]
    finally:
        asyncio.run(session.close())
