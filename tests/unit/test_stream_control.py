"""Shared command, timing and prediction behavior of the two live producers."""

from types import SimpleNamespace

import pytest

from the_orbit_game.maneuvers.service import ManeuverService
from the_orbit_game.runtime.timing import RuntimeCommandRequest
from the_orbit_game.streams import binary, rails, rebound
from the_orbit_game.streams.control import StreamControl
from the_orbit_game.streams.output import Sink
from the_orbit_game.streams.prediction import FutureSchedule, apply_future_settings


def command(name, **fields):
    return {"type": "command", "command": name, **fields}


def test_source_defaults_and_retired_options():
    orbit, rail = rebound.parse_args([]), rails.parse_args([])
    assert (orbit.dt_out, orbit.default_radius, orbit.future_every) == (1/60, .02, 60)
    assert (rail.dt_out, rail.default_radius, rail.future_every) == (None, 1, 3600)
    assert binary.parse_args([]).mode == "tcp" and orbit.mode == rail.mode == "stdout"
    assert rails.parse_args(["--future-workers", "4"]).future_workers == 4
    assert rails.parse_args(["--dynamic-backend", "constant"]).dynamic_backend == "constant"
    with pytest.raises(SystemExit):
        rebound.parse_args(["--future-workers", "4"])
    with pytest.raises(SystemExit):
        rails.parse_args(["--no-dynamic-gravity"])


@pytest.mark.parametrize("producer", [rails, rebound])
def test_dynamic_body_and_visual_share_reference_identity(producer):
    args = producer.parse_args(["--position-scale", "2", "--radius-scale", "4"])
    reference = [{"body_id": "first", "display_name": "earth"}, {"body_id": "earth"}]
    rows = [(0.,)*6, (10., 20., 30., 1., 2., 3.)]
    spawn = command("add_body", body_id="飞船 1", frame_mode="reference", frame_body_id="earth",
                    frame_idx=0, x=4., vy=10., radius=8., dry_mass_kg=1300., fuel_mass_kg=42.)
    if producer is rails:
        table = SimpleNamespace(bodies=reference, body_count=2)
        bodies = []
        def add(packet):
            return rails.apply_add_body_command(table, args, packet, 7., rows, bodies)
        def change(packet):
            return rails.apply_set_visual_command(table, args, packet, bodies)
    else:
        sim = rebound.build_default_simulation()
        args._body_metadata = reference
        for i, (x, y, z, vx, vy, vz) in enumerate(rows):
            p = sim.particles[i]
            p.x, p.y, p.z, p.vx, p.vy, p.vz = x, y, z, vx, vy, vz
        def add(packet):
            return rebound.apply_add_body_command(sim, args, packet)
        def change(packet):
            return rebound.apply_set_visual_command(sim, args, packet)
    assert add(spawn) and add(spawn)
    if producer is rails:
        first, second = bodies
        state = first["state"]
    else:
        first, second = args._body_metadata[-2:]
        p = sim.particles[len(sim.particles) - 2]
        assert p.m == 0 and p.r == 2
        state = (p.x, p.y, p.z, p.vx, p.vy, p.vz)
    assert (first["body_id"], second["body_id"]) == ("飞船_1", "飞船_1_2")
    assert state == (12., 20., 30., 1., 7., 3.)
    assert first["radius"] == 2
    tags = first["tags"]
    assert tags["frame_idx"] == 1 and tags["source"] == "runtime"
    assert (tags["maneuver_dry_mass_kg"], tags["maneuver_fuel_mass_kg"]) == (1300., 42.)
    visual = command("set_visual", body_id="missing", idx=0, request_id="edit", visual={"geometry": "box"})
    assert not change(visual)["ok"]
    result = change({**visual, "body_id": "飞船 1"})
    assert result["ok"] and result["request_id"] == "edit"
    assert result["bodies"][0]["body_id"] == first["body_id"]
    assert first["visual"]["geometry"] == "box" and second["visual"]["geometry"] == "sphere"


def test_control_drains_peer_and_listener_seeks_in_order(monkeypatch):
    output = []
    class Feed(Sink):
        def pop_commands(self):
            return [command("runtime_timing", time_scale=10, output_fps=5),
                    command("runtime_seek", delta_seconds=3, pause_after=False),
                    command("runtime_seek", target_time=1),
                    command("future_settings", future_horizon=2400, future_every=0)]
        def write(self, packet):
            output.append(packet)

    args = rebound.parse_args([])
    service = ManeuverService(lambda: None, end_time=20.)
    control = StreamControl(args, service, Feed(), name="test", start=2., end=20.)
    queued = RuntimeCommandRequest(command("runtime_seek", delta_seconds=4, pause_after=True))
    monkeypatch.setattr(control.server, "pop_commands", lambda: [queued])
    try:
        control.start(dict, dict)
        changes = control.drain(2., seek_to=lambda seek: {"type": "snapshot", "time": seek.target_time},
                                add_body=pytest.fail, set_visual=pytest.fail)
        assert changes.seek and changes.timing and changes.prediction
        assert not changes.topology and not changes.maneuver
        assert service.context_revision == 2
        assert (args.time_scale, args.dt_out, args.future_every) == (10., 2., 100.)
        assert control.timing.snapshot().paused
        replies = [p for p in output if p["type"] == "runtime_seek"]
        assert [p["ok"] for p in replies] == [True, False, True]
        assert [p["previous_time"] for p in replies] == [2., 5., 5.]
        assert queued.wait(.01) == replies[-1]
        assert [p["time"] for p in output if p.get("trajectory_break")] == [5., 9.]
    finally:
        control.server.close()
        service.close()


def test_prediction_cadence_resets_and_disables_worker():
    args = rails.parse_args(["--future-horizon", "300", "--future-every", "10", "--dt-out", "1",
                             "--future-priority-indices", "1,3"])
    actions = []
    class Worker:
        def pop_ready(self, wait=False):
            return None
        def invalidate(self):
            actions.append("invalidate")
        def close(self, wait=False):
            actions.append("close")
    def request(worker, now):
        actions.append(now)
        return True

    future = FutureSchedule(args, Sink(), Worker, request)
    future.reset(5.)
    future.publish(64.)
    future.publish(65.)
    assert not apply_future_settings(args, command("future_settings", future_priority_indices=[3, 1, 1]))
    assert apply_future_settings(args, command("future_settings", future_samples=50000, future_max_points=-1))
    assert (args.future_samples, args.future_max_points) == (8192, 0)
    future.reset(66.)
    assert apply_future_settings(args, command("future_settings", future_horizon=0))
    future.reset(67.)
    future.publish(999.)
    future.close()
    assert actions == [5., 65., "invalidate", 66., "close"]
