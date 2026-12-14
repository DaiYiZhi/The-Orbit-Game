"""A long clock and a moving origin through the actual local flight session."""
import asyncio
from contextlib import closing
from copy import deepcopy
import json
import math
import struct
import time

import numpy as np
import pytest

from the_orbit_game.game import flight_world
from the_orbit_game.game.flight_observation import Sample
from the_orbit_game.game.flight_session import FlightSession
from the_orbit_game.game.flight_window import impulse, sample_pair_preview
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.native import NativeSampler
from the_orbit_game.maneuvers.preview import FrozenSnapshot, rail_identity, restore
from the_orbit_game.runtime.state_frame import KinematicFrame
from the_orbit_game.streams.rail_table import RailTable


A, B = "SC-01", "SC-02"
T = 15*365.25*86400
NEPTUNE = "neptune_barycenter"


@pytest.fixture
def arrival(tmp_path, monkeypatch):
    """Start at a synthetic arrival, with the old tangent several AU away."""
    scene = next(s for s in flight_world.scene_index() if s["id"] == "neptune")
    # An exact 30 m displacement would survive subtraction at this distance.
    scene["pair"].update(tilt_deg=0., separation_m=30.0002)
    with closing(RailTable(flight_world.level_file(scene["rail"]))) as table:
        center = next(b for b in table.bodies if b["body_id"] == NEPTUNE)
        end = T+86400.
        header = dict(table.header, source={"test": "synthetic arrival"}, body_count=1, bodies=[center],
                      frame_count=2, sample_dt_seconds=end, t_end_seconds=end, duration_seconds=end)
    data = json.dumps(header).encode()
    knots = np.array([[4.5e12, 0., 0., 0., v, 0.] for v in (-5400., 5400.)], dtype="<f8")
    path = tmp_path/"arrival.trk"
    path.write_bytes(b"TOG_TRK2"+struct.pack("<I", len(data))+data+knots.tobytes())
    with closing(RailTable(path)) as table:
        scene.update(coverage_s=end, count=2, sha256=table.descriptor.to_dict()["sha256"])
    monkeypatch.setattr(flight_world, "scene_index", lambda: [scene])
    monkeypatch.setattr(flight_world, "level_file", lambda name: path)
    world = flight_world.FlightWorld("neptune")
    session = FlightSession(world, tmp_path/"flight")
    try:
        flight = world.flight
        flight.sim.t = T
        center = world.state_rows()[0]
        anchor = flight.sim.particles[flight.body_indices[B]]
        anchor.xyz = center[:3]+anchor.xyz
        anchor.vxyz = center[3:]+anchor.vxyz
        session.handle(dict(type="command", command="flight.roles", request_id="choose",
                            stream_instance_id=world.session_id, pilot=A, target_id=B))
        yield session
    finally:
        asyncio.run(session.close())


def _header(session):
    return KinematicFrame.read(session.frame(), 1, len(session.world.bodies)).header


def _basis(header):
    return dict(basis_frame_sequence=header["frame_sequence"],
                basis_context_revision=header["context_revision"], origin_revision=header["origin_revision"])


def _preview(session, header):
    w = session.world
    return dict(type="command", command="maneuver.preview", request_id="approach",
                stream_instance_id=w.session_id, body_id=A, target_body_id=B, reference_body_id=NEPTUNE,
                effective_time_s=math.nextafter(w.time_s, -math.inf), horizon_s=600., samples=121,
                plan=dict(schema="the_orbit_game.maneuver-plan.v1", id="trim", revision=1, body_id=A,
                          scene_frame=w.axes, segments=[]),
                port_mm_s=w.proximity(A, B)["suggested_mm_s"], **_basis(header))


def _result(session):
    deadline = time.monotonic()+30
    while time.monotonic() < deadline:
        for result in session.planner.poll():
            if result.get("request_id") == "approach" and not result.get("progress"):
                assert result.get("preview_token"), result.get("error", result.get("review"))
                return result
        time.sleep(.005)
    pytest.fail("No approach preview")


@pytest.mark.parametrize("kind", ["impulse", "burn"])
def test_delayed_target_is_bound_to_scheduling_frame(arrival, kind):
    w = arrival.world
    start = T+1.
    position, velocity = w.flight.state(A, T)
    point = [x+v+dx for x, v, dx in zip(position, velocity, [1.e6, 2.e6, 0.])]
    segment = dict(id="target", kind=kind, start_s=0., isp_s=300., delta_v_m_s=.5,
                   direction=dict(mode="target", point_m=point))
    if kind == "burn":
        segment.update(duration_s=2., thrust_curve=[dict(t_s=t, thrust_n=100.) for t in (0., 2.)])
    w.flight.schedule(parse_plan(dict(schema="the_orbit_game.maneuver-plan.v1", id="target", body_id=A,
                                      scene_frame=w.axes, segments=[segment])), start)
    original, table = restore(w.service.snapshot())
    with closing(table):
        original.advance(start+2.)
        w._maybe_rebase()
        assert w.origin_revision == 1
        moved, shifted = restore(w.service.snapshot())
        with closing(shifted):
            moved.advance(start+2.)
            np.testing.assert_allclose(moved.nodes[0]["direction_inertial"],
                                       original.nodes[0]["direction_inertial"], atol=1.e-8)
            np.testing.assert_allclose(moved.state("@pair_delta", start+2.)[1],
                                       original.state("@pair_delta", start+2.)[1], atol=1.e-8)


def test_origin_identity_live_delta_and_restore(arrival):
    w = arrival.world
    first = _header(arrival)
    assert first["inertial_origin"] == arrival.catalogue()["inertial_origin"]
    old = w.service.snapshot()
    before = FrozenSnapshot.seal(old)
    sample = Sample.current(w)
    direct = first["pair_delta"]["state"]
    assert sample.relative(A, B) == direct
    assert sample.relative(B, A) == [-v for v in direct]
    assert abs(sample.rows[A][1]-sample.rows[B][1]-direct[1]) > 1.e-7
    w.service.previews["obsolete"] = {}
    w.step(.05)
    header = _header(arrival)
    origin = header["inertial_origin"]
    assert origin["body_id"] == NEPTUNE and origin["epoch_s"] == T+.05
    assert header["origin_revision"] == origin["revision"] == 1
    assert w.motion_revision == first["motion_revision"]+1
    assert w.service.context_revision == first["context_revision"]+1 and not w.service.previews
    assert math.hypot(*w.state_rows()[-1, :3]) < 3.e7
    snapshot = w.service.snapshot()
    assert snapshot["context_revision"] == w.service.context_revision == header["context_revision"]
    assert snapshot["rail"]["inertial_origin"] == origin
    assert before.restore()["rail"]["inertial_origin"] == first["inertial_origin"]
    with pytest.raises(ValueError, match="checkpoint"):
        w.rail(old)
    changed = deepcopy(snapshot)
    changed["rail"]["inertial_origin"]["epoch_s"] += .125
    assert len({rail_identity(x) for x in (old, snapshot, changed)}) == 3
    restored, table = restore(FrozenSnapshot.seal(snapshot).restore())
    with closing(table):
        np.testing.assert_array_equal(NativeSampler(restored, w.bodies).sample(), w.state_rows())
        restored.advance(T+.1)
        w.step(.05)
        np.testing.assert_allclose(NativeSampler(restored, w.bodies).sample(), w.state_rows(), rtol=0., atol=1.e-8)
    for tick in range(3, 104):
        w.step(.05)
        assert w.time_s == T+tick/20
    assert w.origin_revision == 1
    w.step(.123)
    epoch = w.time_s
    for tick in range(1, 6):
        w.step(.05)
        assert w.time_s == epoch+tick/20
    ticks = 5
    for batch in (10, 2, 1, 5, 10):
        w.step_ticks(batch)
        ticks += batch
        assert w.time_s == epoch+ticks/20


def test_bound_frame_preview_commit_lock_and_cli(arrival):
    w = arrival.world
    for _ in range(3):
        w.step(.05)
    header = _header(arrival)
    request = _preview(arrival, header)
    assert w.time_s == T+.15
    for key in _basis(header):
        for invalid in (False, float(request[key]), request[key]-1, None):
            stale = dict(request, **{key: invalid})
            assert arrival.handle(stale)["code"] == "stale_preview"
            assert arrival.handle(dict(stale, command="flight.window"))["code"] == "stale_preview"
    assert arrival.handle(dict(request, effective_time_s=w.time_s-.05))["code"] == "stale_preview"
    spec = dict(epoch_s=request["effective_time_s"], context_revision=header["context_revision"],
                target_body_id=B, **_basis(header))
    assert arrival._bound_request(dict(request, constraint=spec))["constraint"]["epoch_s"] == w.time_s
    spec["origin_revision"] -= 1
    assert arrival.handle(dict(request, constraint=spec))["code"] == "stale_preview"
    assert arrival.handle(request)["queued"]
    result = _result(arrival)
    preview = result["preview"]
    assert preview["times_s"][0] == w.time_s
    assert preview["origin_revision"] == header["origin_revision"]
    assert preview["pair_delta"]["ids"] == [A, B]
    arrival.commands.previews["draft"] = dict(token=result["preview_token"], frame=w.frame,
                                              revision=w.service.context_revision, paused=True)
    for side, edge in (("before", "left"), ("after", "right")):
        sample, _ = arrival.commands._predicted(dict(preview_id="draft", node_id="translation", side=side), {A, B})
        assert sample.relative(A, B) == list(sample_pair_preview(preview, w.time_s, edge))
    assert arrival.handle(dict(type="command", command="maneuver.commit", request_id="go",
                               stream_instance_id=w.session_id, body_id=A, preview_token=result["preview_token"]))["ok"]
    w.arm_lock(A, B)
    for _ in range(160):
        w.step(.05)
        if w.locked or w.stopped:
            break
    event, = w.events
    assert event["kind"] == "locked" and event["source"] == "Jolt"
    assert abs(event["time_s"]-result["review"]["contact"]["time_s"]) < .00025
    locked = _header(arrival)["pair_delta"]
    assert locked["state"][3:] == [0.]*3
    # The merged particle now travels far from the last Rail tangent.
    w.flight.sim.particles[0].x += 1.e12
    w.flight.sim.reset_integrator()
    w.flight.bind()
    w.step(.05)
    assert w.origin_revision == 2 and w.inertial_origin["body_id"] == B
    assert math.hypot(*w.flight.sim.particles[0].xyz) < .002
    assert _header(arrival)["pair_delta"] == locked
    assert w.service.snapshot()["rigid_pair"] == (A, B)


def test_rebase_waits_for_thrust_and_preserves_next_impulse(arrival):
    w = arrival.world
    segments = [dict(id="burn", kind="burn", duration_s=.1, start_s=0., isp_s=1200.,
                     thrust_curve=[dict(t_s=t, thrust_n=100.) for t in (0., .1)],
                     direction=dict(mode="vector", vector=[0., 0., 1.])),
                impulse("later", .2, [0., 0., .01], 1200.)]
    plan = parse_plan(dict(schema="the_orbit_game.maneuver-plan.v1", id="move", revision=1, body_id=A,
                           scene_frame=w.axes, segments=segments))
    w.flight.schedule(plan, T)
    initial = w.flight.crafts[A].fuel_mass_kg
    w.step(.05)
    assert w.origin_revision == 0 and w.flight._forces
    w.step(.05)
    assert w.origin_revision == 1 and not w.flight._forces
    after = w.flight.crafts[A].fuel_mass_kg
    w.step(.05)
    assert w.flight.crafts[A].fuel_mass_kg == after < initial
    w.step(.05)
    assert w.flight.crafts[A].fuel_mass_kg < after
    assert w.flight.executions[A].status == "completed"
    assert [(n["node_id"], n["origin_revision"]) for n in w.flight.nodes] == [("burn", 0), ("later", 1)]
