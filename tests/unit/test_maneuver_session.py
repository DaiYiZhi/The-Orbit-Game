"""Versioned behavior at accepted IAS15 and prediction delivery boundaries."""
import time

import pytest

from the_orbit_game.maneuvers.delivery import SCHEMA, MANIFEST_SCHEMA
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.preview import restore
from the_orbit_game.maneuvers.service import ManeuverService
from tests.unit.test_native_maneuvers import definition, flight
from tests.unit.test_orbital_p2 import StubJob


def test_default_revision_keeps_original_signature_and_is_confirmable():
    runtime = flight()
    service = ManeuverService(lambda: runtime, end_time=1000)
    plan = definition()
    del plan["revision"]
    command = dict(command="maneuver.preview", request_id="one", plan=plan, body_id="ship",
                   effective_time_s=0., stream_instance_id=service.instance_id, horizon_s=12.)
    try:
        assert service.handle(command, 0)["queued"]
        deadline = time.monotonic()+10
        while time.monotonic() < deadline:
            responses = service.poll()
            if responses:
                break
            time.sleep(.005)
        [result] = responses
        assert result["revision"] == 1
        assert service.handle(command, 0)["preview_token"] == result["preview_token"]
        assert service.handle({**command, "plan": definition()}, 0)["code"] == "request_conflict"
        assert service.handle(dict(command="maneuver.commit", request_id="two", body_id="ship",
            stream_instance_id=service.instance_id, preview_token=result["preview_token"]), 0)["revision"] == 1
    finally:
        service.close(wait=True)


@pytest.mark.parametrize("protocol", [SCHEMA, MANIFEST_SCHEMA])
@pytest.mark.parametrize("action", ["cancel", "context", "timeout", "finish"])
def test_final_suffix_is_pending_until_the_wire_manifest(action, protocol):
    runtime = flight()
    service = ManeuverService(lambda: runtime, end_time=1000)
    command = dict(command="maneuver.preview", request_id="one", plan=definition(), body_id="ship",
                   effective_time_s=0., stream_instance_id=service.instance_id, progress_protocol=protocol)
    job = StubJob(30000)
    job.request.update(command)
    job.message["progress"] = False
    nodes = [{"node_id": "burn"}]
    job.message["preview"].update(complete=True, nodes=nodes)
    service.pending = (job, command, 0)
    packets = service.poll()
    assert len(packets) == 4
    for packet in packets:
        assert packet["trajectory"]["schema"] == protocol
        assert packet["preview"]["nodes"] == (nodes if protocol == SCHEMA else [])
    assert not service.previews
    query = dict(command="maneuver.result", request_id="lookup", target_request_id="one",
                 stream_instance_id=service.instance_id)
    assert not (service.handle(query, 0)["result"] or {}).get("preview_token")
    if action == "cancel":
        assert service.handle(dict(command="maneuver.cancel_preview", request_id="cancel", body_id="ship",
            stream_instance_id=service.instance_id, prediction_request_id="one"), 0)["cancelled"]
    elif action == "context":
        service.invalidate()
    elif action == "timeout":
        job.deadline = time.monotonic()-1
    packets = service.poll()
    if action == "finish":
        assert packets[-1]["preview_token"] in service.previews
        assert packets[-1]["trajectory"]["kind"] == "final"
        assert packets[-1]["preview"]["nodes"] == nodes
    else:
        assert len(packets) == 1 and not packets[0]["ok"] and not service.previews
    assert not service.poll()
    assert service.handle(query, 0)["result"]["ok"] == (action == "finish")


def test_result_budget_charges_nested_status_and_removes_old_receipt():
    service = ManeuverService(lambda: None, end_time=1.)
    command = dict(command="maneuver.status", request_id="ledger")
    service._remember(command, {"ok": True})
    # Distinct rows share a large string. Count each cached row conservatively.
    plan = {"name": "x"*1024}
    service._remember(command, {"state": {"crafts": [dict(plan=plan) for _ in range(32768)]}})
    assert service.result_bytes == 0 and not service.results and not service.result_sizes


def test_no_progress_fails_instead_of_spinning(monkeypatch):
    runtime = flight()
    runtime.advance(0.)
    monkeypatch.setattr(runtime.session, "_step", lambda *args: None)
    with pytest.raises(ValueError, match="no accepted progress"):
        runtime.advance(1.)


@pytest.mark.parametrize("mutual", [False, True])
def test_simultaneous_kicks_v2_read_one_left_limit(mutual):
    def run(order):
        runtime = flight()
        runtime.sim.add(m=0., vx=2., vz=1.)
        runtime.register("other", 1)
        for body in order:
            ref = "ship" if body == "other" else "other"
            direction = {"mode": "frame", "frame": "VNB", "reference_body_id": ref, "vector": [1, 0, 0]}
            raw = definition(kind="impulse", direction=direction if body == "ship" or mutual else None)
            raw["body_id"] = body
            runtime.schedule(parse_plan(raw), 1.)
        runtime.advance(1.)
        return runtime.nodes, [runtime.state(body, 1.) for body in ("ship", "other")]
    nodes, states = run(["ship", "other"])
    assert (nodes, states) == run(["other", "ship"])
    assert nodes[0]["body_id"] == "other"
    assert nodes[1]["direction_inertial"] == pytest.approx(tuple(x/6**.5 for x in (-2., 1., -1.)))


def test_midburn_restore_rebinds_and_same_id_revision_resets():
    runtime = flight()
    runtime.schedule(parse_plan(definition(duration=1000)), 0.)
    runtime.advance(100.)
    runtime.sim.dt = 7.
    other, _ = restore(runtime.snapshot())
    other.advance(100.)
    assert other.sim.dt == runtime.sim.dt
    for f in (runtime, other):
        f.advance(104.)
        f.sim.dt = 8.
        f.schedule(parse_plan(definition(duration=10, thrust=50., revision=2)), 104., replace=True)
        f.advance(104.)
        assert f.sim.dt <= 1.
        f.advance(114.)
        assert f.executions["ship"].status == "completed"
        assert f.history[0]["replaced_at_s"] == 104.
    assert runtime.status() == other.status()
    assert runtime.state("ship", 114.) == other.state("ship", 114.)
