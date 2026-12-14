"""Real native owner, bounded TCP delivery, and the Godot flight client."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import json
import struct
import os
from pathlib import Path
import signal
import shutil
import socket
import subprocess
import sys
import time
from uuid import uuid4
import asyncio

import numpy as np
import pytest

from the_orbit_game.runtime.future_wire import binary_envelope, binary_payload_length
from the_orbit_game.runtime import state_frame
from the_orbit_game.runtime.state_frame import KinematicFrame
from the_orbit_game.runtime.timing import RuntimeTimingState, send_control_command
from the_orbit_game.sim_core import GravitySourceDesc, RailGravitySource, SimConfig, SimCoreWorld, SpawnDesc, DisplayBridge
from the_orbit_game.sim_core.session import SimCoreSession, body_id
from the_orbit_game.streams import rails
from tests.integration.test_rails_future_hermite import decode_ft2, ellipse, moving_earth_rail


def port():
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        return server.getsockname()[1]


@contextmanager
def child(module, *args, env=None):
    proc = subprocess.Popen([sys.executable, "-u", "-m", module, *map(str, args)], env=env)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            pytest.fail(f"{module} failed to shut down")


def request(name, **fields):
    return {"type": "command", "command": name, "command_id": uuid4().hex, **fields}


def test_batch_prediction_resolves_ids_once_and_rejects_recycled_slots(monkeypatch):
    with SimCoreWorld(SimConfig(worker_threads=2)) as world:
        first, other = [world.spawn(SpawnDesc((x, 0, 0), (0, 1, 0))) for x in (1, 2)]
        bridge = DisplayBridge(world)
        host = SimCoreSession(bridge, RuntimeTimingState())
        try:
            def predict(*ids):
                return host.handle(request("sim_core.predict", stream_instance_id=bridge.instance_id,
                    entity_ids=list(ids), horizon_s=1., samples=3))

            world.despawn(first)
            new = world.spawn(SpawnDesc((3, 0, 0), (0, 1, 0)))
            monkeypatch.setattr(world, "view_soa", lambda: pytest.fail("batch request scanned the roster"))
            valid = [body_id(new), body_id(other), body_id(new)]
            result = predict(*valid)
            assert result["ok"] and [p["entity_id"] for p in result["predictions"]] == valid
            for bad in (body_id(first), "ent_0000000000000000", "ent_000000010000000A", "unknown"):
                result = predict(body_id(other), bad)
                assert not result["ok"] and "predictions" not in result
        finally:
            host.close()


def test_rail_spawn_paused_delivery_prediction_and_confirmed_impulse(tmp_path):
    path = moving_earth_rail(tmp_path / "星历 test.trk")
    control = port()
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(10)
        process = stack.enter_context(child("the_orbit_game.streams.sim_core_streamer", "--rails", path, "--entities", 0,
            "--workers", 1, "--display-limit", 3, "--port", listener.getsockname()[1], "--control-port", control,
            "--realtime", "--position-scale", .001))
        sock = stack.enter_context(listener.accept()[0])
        sock.settimeout(8)
        stream = stack.enter_context(sock.makefile("rb"))

        def read():
            line = stream.readline()
            assert line, "stream closed before the requested packet"
            size = binary_payload_length(line.rstrip())
            if not size:
                return json.loads(line)
            packet = stream.read(size)
            if packet.startswith(state_frame.MAGIC):
                start = state_frame.PREFIX.size
                length = state_frame.PREFIX.unpack_from(packet)[3]
                seq = json.loads(packet[start:start+length])["frame_sequence"]
                sock.sendall((json.dumps({"type":"kinematic_received", "frame_sequence":seq})+"\n").encode())
            return packet

        def until(predicate):
            while True:
                packet = read()
                if predicate(packet):
                    return packet

        catalog = read()
        sock.sendall(b'{"type":"display_subscribe","kinematic_format":"the_orbit_game.kinematics.v1"}\n')
        earth, = catalog["bodies"]
        assert earth["tags"]["group"] == "planet" and earth["shape"]["radius"] == 6371
        assert catalog["time_basis"]["epoch_utcgregorian"] == "01 Jan 2026 00:00:00.000"
        assert catalog["G"]*earth["mass"] == pytest.approx(398600.4418)
        instance = catalog["stream_instance_id"]

        def direct(command):
            return send_control_command("127.0.0.1", control, command, timeout=5)

        def cmd(name, **fields):
            return request(name, stream_instance_id=instance, **fields)

        paused = direct(cmd("runtime_timing", paused=True))
        t0 = paused["time_s"]
        spawn = cmd("add_body", body_id="probe_1", display_name="probe_1", group="probe", frame_mode="reference",
                    frame_body_id="Earth", frame_idx=0, x=7200, y=0, z=0, vx=0, vy=(398600.4418*1.6/7200)**.5,
                    vz=0, radius=.01, visual={"geometry":"cone"})
        for invalid in ({"frame_body_id":"missing"}, {"dry_mass_kg":0}, {"fuel_mass_kg":-1}, {"radius":-1}):
            assert not direct({**spawn, **invalid, "command_id":uuid4().hex})["ok"]
        ack = direct(spawn)
        assert ack["ok"] and ack["revision"] == 1 and direct(spawn) == ack
        bid = ack["body_id"]
        assert bid == ack["entity_id"]
        cat = until(lambda p: isinstance(p, dict) and p["type"] == "create_bodies" and len(p["bodies"]) == 2)
        probe = cat["bodies"][1]
        assert (probe["body_id"], probe["display_name"], probe["tags"]["group"]) == (bid, "probe_1", "probe")
        assert probe["visual"]["geometry"] == "cone" and probe["shape"]["radius"] == .01
        frame = KinematicFrame.read(until(lambda p: isinstance(p, bytes) and p.startswith(b"TOG_KIN1")),
                                    cat["metadata_revision"], 2)
        assert frame.header["t"] == t0 and frame.header["sampling_kind"] == "sim-core-dop853-v1"
        np.testing.assert_allclose(frame.rows[1]-frame.rows[0], [7200,0,0,0,spawn["vy"],0], atol=1e-9)
        # A second, body-relative spawn travels over the reverse display TCP channel.
        follower = cmd("add_body", display_name="wing", frame_mode="body", frame_body_id=bid, x=-1)
        sock.sendall((json.dumps(follower)+"\n").encode())
        cat = until(lambda p: isinstance(p, dict) and p["type"] == "create_bodies" and len(p["bodies"]) == 3)
        frame = KinematicFrame.read(until(lambda p: isinstance(p, bytes) and p.startswith(b"TOG_KIN1")),
                                    cat["metadata_revision"], 3)
        np.testing.assert_allclose(frame.rows[2]-frame.rows[1], [-1,0,0,0,0,0], atol=1e-9)
        visual = direct(cmd("set_visual", body_id=bid, visual={"geometry":"box"}))
        assert visual["ok"] and until(lambda p: isinstance(p, dict) and p["type"] == "body_visuals") == visual
        assert direct(cmd("future_settings", future_priority_body_ids=[bid], reference_body_id="Earth",
                          future_horizon=86400, future_mode="adaptive_horizon", future_samples=1024))["ok"]
        _, tracks = decode_ft2(until(lambda p: isinstance(p, bytes) and p.startswith(b"TOG_FT2")))
        track = tracks[bid]
        pos = track[:,1:4] - np.array([1.5e8+track[:,0]*0, 30*track[:,0], track[:,0]*0]).T
        errors = np.linalg.norm(pos - [ellipse(t-t0) for t in track[:,0]], axis=1)
        assert len(track) > 32 and track[-1,0] <= 86400 and max(errors) < .001*7200
        plan = {"schema":"the_orbit_game.maneuver-plan.v1","id":"probe-plan","revision":1,"body_id":bid,
                "segments":[{"id":"pulse","kind":"impulse","start_s":1,"delta_v_m_s":2,"isp_s":300,
                             "direction":{"mode":"frame","frame":"RTN","reference_body_id":"earth","vector":[0,1,0]}}]}
        preview = direct(cmd("maneuver.preview", body_id=bid, plan=plan, samples=16, horizon_s=5))
        assert preview["ok"], preview
        assert direct(cmd("maneuver.commit", body_id=bid, preview_token=preview["preview_token"]))["ok"]
        assert direct(cmd("runtime_timing", paused=False, time_scale=3600))["ok"]
        replay = direct(cmd("sim_core.events", after_sequence=0))
        deadline = time.monotonic()+3
        while not any(e["event"] == "impulse" for e in replay["events"]):
            assert time.monotonic() < deadline
            replay = direct(cmd("sim_core.events", after_sequence=0))
        pulse, = [e for e in replay["events"] if e["event"] == "impulse"]
        assert pulse["body_id"] == bid and pulse["t"] == pytest.approx(t0+1)
        status = direct(cmd("maneuver.status", body_id=bid))["state"]["crafts"][0]
        assert status["fuel_mass_kg"] < 100
        assert direct(cmd("runtime_timing", time_scale=1e9))["ok"]
        end = until(lambda p: isinstance(p, dict) and p["type"] == "end")
        assert end["time"] == 86400
        assert process.wait(timeout=10) == 0


def test_adaptive_future_frame_selection_and_independent_times():
    with SimCoreWorld(SimConfig(worker_threads=2)) as world:
        mu = 3.986004418e14
        earth = GravitySourceDesc((0, 0, 0), mu, velocity_m_s=(0, 4000, 0))
        world.set_analytic_gravity([earth])
        ids = [body_id(world.spawn(SpawnDesc((r, 0, 0), (0, 4000 + (mu*(1+e)/r)**.5, 0))))
               for r, e in [(6.6e6, 0), (7e6, .4)]]
        session = SimCoreSession(DisplayBridge(world, gravity_sources=[("Earth", earth)], position_scale=.001),
                                 RuntimeTimingState())
        try:
            session.snapshot()
            def decode(horizon=86400, **settings):
                result = session.handle(request("future_settings", future_horizon=horizon, future_samples=512,
                    future_priority_body_ids=ids, reference_body_id="Earth", **settings))
                assert result["ok"], result
                frame = session.future_frame()
                magic, size, offset = struct.unpack_from("<8sII", frame)
                uniform = settings.get("future_mode") == "uniform"
                assert magic == (b"TOG_FT1\0" if uniform else b"TOG_FT2\0") and offset % 8 == 0
                header = json.loads(frame[16:16+size])
                data = np.frombuffer(frame, dtype="<f8", offset=offset).reshape(-1, 4 if uniform else 7)
                return header, {t["id"]: data[t["offset"]:t["offset"]+t["count"]] for t in header["trails"]}
            header, tracks = decode(future_turns=1)
            assert header["sampling_kind"] == "sim-core-adaptive-hermite-v2" and set(tracks) == {"Earth", *ids}
            a, b = (tracks[bid] for bid in ids)
            assert len(a) != len(b) and 5000 < a[-1, 0] < 5500 < b[-1, 0] < 86400
            assert np.ptp(np.diff(b[:, 0])) > 1
            assert tracks["Earth"][-1, 0] == b[-1, 0] and tracks["Earth"][-1, 2] == pytest.approx(4*b[-1, 0])
            assert a[0, 1] == 6600
            assert a[0, 5] == pytest.approx(4 + (mu/6.6e6)**.5 * .001)
            np.testing.assert_equal(tracks["Earth"][:, 5], 4)
            _, fixed = decode(future_mode="adaptive_horizon")
            assert fixed["Earth"][-1, 0] == max(fixed[bid][-1, 0] for bid in ids)
            assert all(len(fixed[bid]) == 512 or fixed[bid][-1, 0] == 86400 for bid in ids)
            _, short = decode(horizon=6500, future_mode="adaptive_horizon")
            assert all(row[-1, 0] == 6500 for row in short.values())
            _, uniform = decode(future_mode="uniform")
            assert all(np.array_equal(row[:, 0], np.linspace(0, 86400, 512)) for row in uniform.values())
            fleet = ids + [body_id(world.spawn(SpawnDesc((7e6+i, 0, 0), (0, 8500, 0)))) for i in range(30)]
            session.snapshot()
            assert session.handle(request("future_settings", future_horizon=10, future_samples=128,
                future_priority_body_ids=["Earth", *fleet], reference_body_id="Earth"))["ok"]
            frame = session.future_frame()
            size = struct.unpack_from("<I",frame,8)[0]
            assert {trail["id"] for trail in json.loads(frame[16:16+size])["trails"]} == {"Earth", *fleet}
            assert session.handle(request("future_settings",future_horizon=0))["ok"]
            cleared = session.future_frame()
            size = struct.unpack_from("<I",cleared,8)[0]
            assert json.loads(cleared[16:16+size])["trails"] == [] and session.future_frame() is None
        finally:
            session.close()


def test_reordered_rail_catalog_uses_file_indices_for_states_and_references(tmp_path):
    path = tmp_path/"indices.trk"
    header = {"body_count":3, "frame_count":2, "sample_dt_seconds":10, "duration_seconds":10,
              "units":{"position":"km"}, "bodies":[{"body_id":bid} for bid in ("sun","unused","moon")]}
    encoded = json.dumps(header).encode()
    rows = np.zeros((2,3,6), dtype="<f8")
    rows[:,2,0] = [100.,120.]
    rows[:,2,3] = 2.
    path.write_bytes(b"TOG_TRK1"+struct.pack("<I",len(encoded))+encoded+rows.tobytes())
    gravity = [("moon",RailGravitySource(2,1e6,10)), ("sun",RailGravitySource(0,1e9,20))]
    with SimCoreWorld(SimConfig(worker_threads=1)) as world:
        world.set_rail_gravity(path, [src for _,src in gravity])
        bridge = DisplayBridge(world, gravity_sources=gravity, position_scale=.001,
                                  gravity_metadata={"moon":{"group":"moon","display_name":"Luna"},
                                                    "sun":{"group":"star"}})
        session = SimCoreSession(bridge, RuntimeTimingState(), coverage_end=10)
        try:
            catalog, payload = session.snapshot()
            moon = catalog["bodies"][0]
            assert moon["source_index"] == 0 and moon["tags"] == {"source":"sim_core","group":"moon","rail_body_index":2}
            frame = KinematicFrame.read(payload, catalog["metadata_revision"], 2)
            np.testing.assert_equal(frame.rows[0], [100,0,0,2,0,0])
            assert session.handle(request("future_settings", reference_body_id="luna", future_horizon=30))["ok"]
            _, tracks = decode_ft2(session.future_frame())
            np.testing.assert_equal(tracks["moon"][-1], [10,120,0,0,2,0,0])
        finally:
            session.close()


def test_lod_snapshot_and_confirmed_boundary():
    with SimCoreWorld(SimConfig(worker_threads=2)) as world:
        source = GravitySourceDesc((0, 0, 0), 0, 1, velocity_m_s=(2, 0, 0))
        world.set_analytic_gravity([source])
        ids = [world.spawn(SpawnDesc((100+i*20, 0, 0), (0, 1, 0), bounding_radius_m=1,
                                     faction_id=i % 2, fuel_mass_kg=20)) for i in range(20)]
        bridge = DisplayBridge(world, gravity_sources=[("earth", source)], max_display_entities=4)
        bridge.flagship = ids[18]
        host = SimCoreSession(bridge, RuntimeTimingState())
        try:
            first, frame = host.snapshot()
            assert len(first["bodies"]) == 5 and body_id(ids[18]) in first["maneuver_capabilities"]["target_ids"]
            host.step(1)
            def call(name, **fields):
                return host.handle(request(name, stream_instance_id=bridge.instance_id, **fields))
            assert call("sim_core.focus", body_id=body_id(ids[19]), center_m=[300, 1, 0], radius_m=2)["ok"]
            catalog, frame = host.snapshot()
            assert catalog["metadata_revision"] == first["metadata_revision"]+1
            assert {body_id(ids[i]) for i in (10, 18, 19)} <= set(catalog["maneuver_capabilities"]["target_ids"])
            decoded = KinematicFrame.read(frame, catalog["metadata_revision"], 5)
            assert decoded.rows[0].tolist() == [2, 0, 0, 2, 0, 0]
            assert decoded.header["total_sim_entities"] == 20
            assert len(host.snapshot()) == 1
            bid = body_id(ids[19])
            plan = {"schema": "the_orbit_game.maneuver-plan.v1", "id": "transfer", "name": "Transfer", "revision": 1,
                    "body_id": bid, "segments": [{"id": "node-1", "kind": "impulse", "start_s": 0,
                    "isp_s": 300, "delta_v_m_s": .25, "direction": {"mode": "vector", "vector": [1, 0, 0]}}]}
            preview = call("maneuver.preview", body_id=bid, plan=plan, effective_time_s=1, samples=5, horizon_s=2)
            assert preview["ok"] and preview["preview"]["nodes"][0]["node_id"] == "node-1"
            assert not call("maneuver.preview", body_id=bid, plan=plan, samples=5, horizon_s=2,
                            view_reference_body_id="unknown")["ok"]
            assert not call("maneuver.preview", body_id=bid, plan=plan, samples=5, horizon_s=2,
                            replace_active=True)["ok"]
            assert call("maneuver.reference", body_id=bid, plan=plan, samples=2, horizon_s=2)["ok"]
            assert call("sim_core.coast", entity_id=body_id(ids[0]), expected_revision=1)["ok"]
            confirmation = request("maneuver.commit", body_id=bid, stream_instance_id=bridge.instance_id,
                                   preview_token=preview["preview_token"])
            ack = host.handle(confirmation)
            assert ack["ok"] and ack["revision"] == 2 and ack == host.handle(confirmation)
            for change in (dict(id="wrong", revision=2), dict(revision=3)):
                assert not call("maneuver.preview", body_id=bid, plan={**plan, **change},
                                replace_active=True, samples=5, horizon_s=2)["ok"]
            assert not host.handle({**confirmation, "body_id": body_id(ids[0])})["ok"]
            assert not call("sim_core.coast", entity_id=bid, expected_revision=1)["ok"]
            events = host.step(2)
            assert any(row["event"] == "impulse" for row in events["events"])
            assert host.events_after(0)["events"] == events["events"]
            assert np.allclose(world.pack_kinematics(np.array([19]))[0],
                               np.array(preview["preview"]["final_states"][bid]).reshape(6))
            assert world.view_soa()["fuel_mass_kg"][19] == preview["preview"]["crafts"][0]["fuel_mass_kg"]
            assert len(host.snapshot()) == 1
        finally:
            host.close()


def test_slow_consumer_reconnect_and_concurrent_commands():
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(10)
        display_address = listener.getsockname()
        control_port = port()
        process = stack.enter_context(child("the_orbit_game.streams.sim_core_streamer", "--port", listener.getsockname()[1],
            "--control-port", control_port, "--workers", 4))

        def connect():
            sock, _ = listener.accept()
            sock.settimeout(5)
            wire = sock.makefile("rb")
            catalog = json.loads(wire.readline())
            assert catalog["type"] == "create_bodies"
            sock.sendall(b'{"type":"display_subscribe","kinematic_format":"the_orbit_game.kinematics.v1"}\n')
            return sock, wire, catalog

        def frame(wire, catalog):
            while line := wire.readline():
                size = binary_payload_length(line.rstrip(b"\n"))
                if size:
                    return KinematicFrame.read(wire.read(size), catalog["metadata_revision"], len(catalog["bodies"]))
            pytest.fail("Peer closed before a complete state")

        sock, wire, catalog = connect()
        instance = catalog["stream_instance_id"]
        assert len(catalog["bodies"]) == 512 and catalog["total_sim_entities"] == 10000
        stalled = frame(wire, catalog)
        def direct(name, **fields):
            return send_control_command("127.0.0.1", control_port, request(name, stream_instance_id=instance, **fields),
                                        timeout=5)
        def consume(current):
            received = {"type": "kinematic_received", "frame_sequence": current.header["frame_sequence"]}
            sock.sendall((json.dumps(received)+"\n").encode())
            return frame(wire, catalog)
        normal_start = time.monotonic()
        first_tick = stalled.header["tick"]
        while time.monotonic()-normal_start < 2:
            stalled = consume(stalled)
        normal_rate = (stalled.header["tick"] - first_tick) / (time.monotonic()-normal_start)
        start = time.monotonic()
        ticks = [direct("maneuver.status")["tick"]]
        for _ in range(8):
            time.sleep(.25)
            ticks.append(direct("maneuver.status")["tick"])
        assert time.monotonic()-start >= 2 and min(np.diff(ticks)) > 0, ticks
        paused = direct("runtime_timing", paused=True)
        assert paused["ok"]
        latest = consume(stalled)
        assert latest.header["tick"] == paused["tick"]
        blocked_rate = (ticks[-1]-ticks[0])/(time.monotonic()-start)
        print(f"Slow reader: {normal_rate:.1f} ticks/s reading, {blocked_rate:.1f} ticks/s stalled, "
              f"{ticks[-1]-ticks[0]} ticks in {time.monotonic()-start:.3f}s, resumed at paused tick {paused['tick']}")
        assert blocked_rate >= normal_rate * .75
        # A fragmented command followed immediately by another complete request.
        bid = catalog["bodies"][1]["body_id"]
        mutation = request("sim_core.coast", entity_id=bid, expected_revision=1, stream_instance_id=instance)
        line = json.dumps(mutation).encode()+b"\n"
        with socket.create_connection(("127.0.0.1", control_port), timeout=5) as control:
            control.sendall(line[:5])
            control.sendall(line[5:]+line)
            with control.makefile("rb") as replies:
                ack = json.loads(replies.readline())
                assert ack["ok"] and ack["revision"] == 2 and json.loads(replies.readline()) == ack
        with ThreadPoolExecutor(max_workers=12) as pool:
            acks = list(pool.map(lambda _: direct("sim_core.coast", entity_id=bid, expected_revision=2), range(32)))
        assert sum(a["ok"] for a in acks) == 1
        assert next(a["revision"] for a in acks if a["ok"]) == 3
        plan = {"schema": "the_orbit_game.maneuver-plan.v1", "id": "replay", "revision": 1, "body_id": bid,
                "segments": [{"id": "n", "kind": "impulse", "start_s": 0, "isp_s": 300,
                              "delta_v_m_s": .01, "direction": {"mode": "vector", "vector": [1,0,0]}}]}
        preview = direct("maneuver.preview", body_id=bid, plan=plan, effective_time_s=paused["time_s"],
                         samples=2, horizon_s=1)
        assert preview["ok"]
        assert direct("maneuver.commit", body_id=bid, preview_token=preview["preview_token"])["ok"]
        fd_dir = Path(f"/proc/{process.pid}/fd")
        fd_count = len(list(fd_dir.iterdir()))
        for cycle in range(6):
            if cycle == 0:
                listener.close()  # Keep the gateway offline through execution.
            sock.sendall(b'{"type":"com')
            wire.close()
            sock.close()
            if cycle == 0:
                assert direct("runtime_timing", paused=False)["ok"]
                deadline = time.monotonic() + 3
                while direct("maneuver.status")["tick"] == paused["tick"]:
                    assert time.monotonic() < deadline
                paused = direct("runtime_timing", paused=True)
                listener = stack.enter_context(socket.socket())
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                listener.bind(display_address)
                listener.listen()
                listener.settimeout(10)
            sock, wire, new_catalog = connect()
            assert new_catalog["stream_instance_id"] == instance
            assert new_catalog["metadata_revision"] == catalog["metadata_revision"]
            assert frame(wire, new_catalog).header["tick"] == paused["tick"]
            assert new_catalog["event_sequence"] >= 1
            replay = direct("sim_core.events", after_sequence=0)
            assert sum(e["event"] == "impulse" and e["body_id"] == bid for e in replay["events"]) == 1
        wire.close()
        sock.close()
        assert len(list(fd_dir.iterdir())) <= fd_count + 2
        assert not Path(f"/proc/{process.pid}/task/{process.pid}/children").read_text().strip()


def test_real_godot_client_10000_by_512(tmp_path):
    from the_orbit_game.game import godot_binary

    binary = godot_binary()
    assert binary, "Godot 4.6 required for the live constellation test"
    root = Path(__file__).resolve().parents[2]
    project = shutil.copytree(root / "src/frontend/godot", tmp_path / "flight",
                              ignore=shutil.ignore_patterns(".godot"))
    shutil.copyfile(Path(__file__).with_name("live.gd"), project / "verify.gd")
    with ExitStack() as ports:
        sockets = [ports.enter_context(socket.socket()) for _ in range(3)]
        for sock in sockets:
            sock.bind(("127.0.0.1", 0))
        tcp, ws, control = (sock.getsockname()[1] for sock in sockets)
    with child("the_orbit_game.gateway", "--listen", f"127.0.0.1:{tcp}", "--port", ws,
               "--control-target", f"127.0.0.1:{control}"), child(
            "the_orbit_game.streams.sim_core_streamer", "--port", tcp, "--control-port", control, "--workers", 4):
        run = subprocess.run(
            [binary, "--headless", "--path", str(project), "--script", "res://verify.gd",
             "--", f"ws://127.0.0.1:{ws}/ws"],
            env={**os.environ, "XDG_DATA_HOME": str(tmp_path / "data")},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=50,
        )
        assert run.returncode == 0 and b"LIVE_OK" in run.stdout and b"ERROR:" not in run.stdout, run.stdout.decode()


def test_websocket_credit_releases_only_the_latest_complete_frame():
    from tests.unit.test_gateway_delivery import gateway
    from the_orbit_game.gateway.state_wire import STATE_FORMAT

    async def exercise():
        async with gateway() as (server, http, url), http.ws_connect(url) as ws:
            await ws.send_json({"type": "display_subscribe", "state_format": STATE_FORMAT,
                                "kinematic_format": state_frame.FORMAT, "frame_credit": 1})
            await ws.send_json({"type": "command", "command": "ping"})
            assert (await ws.receive_json())["ok"]
            server.broadcast({"type": "init", "bodies": [], "sim_core_protocol": "the_orbit_game.sim-core.v1",
                              "stream_instance_id": "run", "metadata_revision": 1})
            assert (await ws.receive_json())["type"] == "init"
            def publish(seq):
                payload = state_frame.encode([], 1, 1, {"type": "state", "t": seq, "frame_sequence": seq})
                server.broadcast(KinematicFrame.read(payload, 1, 0))
            publish(1)
            assert KinematicFrame.read(await ws.receive_bytes(), 1, 0).header["frame_sequence"] == 1
            for seq in range(2, 301):
                publish(seq)
            server.broadcast({"type": "sim_core_events", "events": [{"event": "impulse"}]})
            assert (await ws.receive_json())["type"] == "sim_core_events"
            await ws.send_json({"type": "kinematic_received", "stream_instance_id": "run", "frame_sequence": 1})
            assert KinematicFrame.read(await ws.receive_bytes(), 1, 0).header["frame_sequence"] == 300
    asyncio.run(exercise())


def test_split_joined_and_truncated_binary_delivery():
    from the_orbit_game.gateway.feed import _read_jsonl_socket
    catalog = {"type": "create_bodies", "tcp_delivery": "display", "sim_core_protocol": "the_orbit_game.sim-core.v1",
               "metadata_revision": 1, "bodies": []}
    head = json.dumps(catalog).encode()+b"\n"
    data = state_frame.encode([], 1, 1, {"type": "state", "t": 7, "frame_sequence": 1})
    framed = binary_envelope(data)
    for tail in (framed, framed[:-1], framed[:8]):
        packets = []
        with ExitStack() as stack:
            reader, writer = socket.socketpair()
            stack.enter_context(reader)
            stack.enter_context(writer)
            with ThreadPoolExecutor(max_workers=1) as pool:
                done = pool.submit(_read_jsonl_socket, reader, packets.append)
                writer.sendall(head[:7])
                writer.sendall(head[7:]+framed[:12])
                writer.sendall(framed[12:]+b'{"type":"sim_core_events","events":[]}\n'+tail)
                writer.shutdown(socket.SHUT_WR)
                done.result(timeout=3)
        states = [p for p in packets if isinstance(p, KinematicFrame)]
        assert [p.header["t"] for p in states] == ([7, 7] if tail == framed else [7])
