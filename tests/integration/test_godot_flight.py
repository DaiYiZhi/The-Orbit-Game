"""Exercise the native flight window against the live gateway and a fixture producer."""
import asyncio
import dataclasses
import json
import os
from pathlib import Path
import shutil

from aiohttp import web
import numpy as np
import pytest

from the_orbit_game.gateway.server import LiveServer
from the_orbit_game.gateway.state_wire import FIELDS, ORBIT_KEYS
from the_orbit_game.game import godot_binary
from the_orbit_game.operator.commands import CommandFactory
from the_orbit_game.operator.models import default_config
from the_orbit_game.runtime.future_wire import RAIL_WINDOW_MAGIC, pack_future_rows
from the_orbit_game.runtime.state_frame import KinematicFrame, encode


def test_flight_launcher_is_independent_of_gateway_port(tmp_path):
    config = default_config(tmp_path)
    config = dataclasses.replace(config, gateway=dataclasses.replace(config.gateway, port=17331))
    spec = CommandFactory(tmp_path).flight(config)
    assert spec.kind == "flight"
    assert spec.argv[-4:] == ("-m", "the_orbit_game.game.flight", "--operator-port", "8787")


def test_godot_flight(tmp_path):
    binary = godot_binary()
    assert binary, "Godot 4.6 is required in WSL (or set THE_ORBIT_GAME_GODOT)"
    root = Path(__file__).resolve().parents[2]
    stage = shutil.copytree(root / "src/frontend/godot", tmp_path / "project",
                            ignore=shutil.ignore_patterns(".godot"))
    shutil.copyfile(root / "tests/godot/flight_client.gd", stage / "verify.gd")
    asyncio.run(_play(binary, stage))


async def _play(binary, stage):
    ids = ["earth", "a", "b"]
    x = 149597870700.
    rows = [[x, 0., 0., 29000., 0., 0.],
            [x+7e6, 0., 0., 29000., 7500., 0.],
            [x+7e6+11.125, 0., 0., 28999.9998, 7500., 0.]]
    calls = []
    bodies = [dict(idx=i, body_id=k, id=k, m=0 if i else 5.97e24, r=5.5 if i else 6371000,
                   tags={"group": "ship" if i else "planet"}) for i, k in enumerate(ids)]

    def command(cmd):
        calls.append(cmd)
        packet = {**{k: cmd[k] for k in ("request_id", "command", "body_id", "stream_instance_id")},
                  "type": "maneuver_result", "ok": True, "context_revision": 0}
        if cmd["command"] == "maneuver.status":
            packet["state"] = {"type": "maneuver_state", "stream_instance_id": "lab", "context_revision": 0,
                               "crafts": [{"body_id": "a", "status": "idle", "fuel_mass_kg": 100}]}
        if cmd["command"] == "maneuver.preview":
            plan = cmd["plan"]
            nodes = [{"node_id": segment["id"], "body_id": "a", "plan_id": plan["id"],
                      "revision": plan["revision"], "time_s": cmd["effective_time_s"] + segment["start_s"],
                      "duration_s": segment["duration_s"], "position_m": rows[1][:3]}
                     for segment in plan["segments"]]
            packet.update(preview={"complete": True, "times_s": [20., 7220.], "nodes": nodes,
                                   "crafts": [{"body_id": "a", "fuel_mass_kg": 95}],
                                   "tracks_m": {key: [row[:3], row[:3]] for key, row in zip(ids, rows)},
                                   "velocities_m_s": {key: [row[3:], row[3:]] for key, row in zip(ids, rows)}},
                          edit_revision=cmd["edit_revision"], preview_token=f"token-{len(calls)}")
        server.broadcast(packet)
        if cmd["command"] == "maneuver.commit":
            state = []
            for i, meta in enumerate(bodies):
                row = {**meta, **dict.fromkeys(FIELDS, 0.), **dict(zip(FIELDS, rows[i])),
                       "orbit": dict.fromkeys(ORBIT_KEYS, None)}
                if i == 2:
                    row["x"] += .125
                state.append(row)
            server.broadcast({"type": "state", "t": 30., "bodies": state})
        return True

    def rail(first, append, stop):
        trails, data = [], []
        for i, key in enumerate(ids):
            trails.append(dict(idx=i, id=key, kind="rail", offset=len(data), count=stop-append))
            data.extend([[t*10., *rows[i]] for t in range(append, stop)])
        header = dict(type="future_trails", dt=10, horizon=20, t0=first*10,
                      rail_window=dict(first=first, append=append, stop=stop, capacity=4,
                                       generation="test", limit=100), trails=trails)
        return pack_future_rows(header, np.asarray(data, dtype="<f8").tobytes(), RAIL_WINDOW_MAGIC)

    server = LiveServer(command_handler=command)
    server._loop = asyncio.get_running_loop()
    app = server.application()

    async def discover(request):
        return web.json_response({"port": runner.addresses[0][1]})

    app.router.add_get("/flight/live", discover)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    server.broadcast(dict(type="init", bodies=bodies, position_scale=1., metadata_revision=1,
                          sim_core_protocol="the_orbit_game.sim-core.v1", stream_instance_id="lab",
                          maneuver_capabilities=dict(target_ids=ids[1:], meters_per_unit=1,
                                                     scene_frame="simulation_inertial", enabled=True)))
    server.broadcast({"type": "runtime_timing", "paused": True})
    server.broadcast(rail(1, 1, 4))
    child = await asyncio.create_subprocess_exec(
        binary, "--headless", "--path", str(stage), "--script", "res://verify.gd",
        env={**os.environ, "XDG_DATA_HOME": str(stage.parent / "data"),
             "THE_ORBIT_GAME_OPERATOR_PORT": str(runner.addresses[0][1]),
             "THE_ORBIT_GAME_EXAMPLES_ROOT": str(Path(__file__).resolve().parents[2] / "examples")},
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
    )
    try:
        for _ in range(500):
            if any(client.rail_windows for client in server._client_state.values()) or child.returncode is not None:
                break
            await asyncio.sleep(.01)
        raw = encode(rows, 1, 1, {"type": "state", "t": 20., "frame_sequence": 1})
        server.broadcast(KinematicFrame.read(raw, 1, 3))
        server.broadcast(rail(2, 4, 5))
        out, _ = await asyncio.wait_for(child.communicate(), 25)
        assert child.returncode == 0 and b"FLIGHT_CHECK true" in out and b"ERROR:" not in out, out.decode()
        assert [cmd["command"] for cmd in calls] == ["maneuver.status", "maneuver.preview",
                                                    "maneuver.preview", "maneuver.commit"]
        assert calls[-1]["preview_token"] == "token-3"
        assert calls[2]["plan"]["segments"][0]["delta_v_m_s"] == 21
        assert calls[2]["plan"]["segments"][1]["kind"] == "burn"
        assert calls[1]["plan"]["segments"][0]["id"] == calls[2]["plan"]["segments"][0]["id"]
    finally:
        if child.returncode is None:
            child.terminate()
            await child.wait()
        await runner.cleanup()


def test_godot_scene(tmp_path):
    """The launcher, Godot, Rail, native predictions and Jolt run together."""
    from the_orbit_game.game.flight_session import LocalFlight

    binary = godot_binary()
    assert binary, "Godot 4.6 is required in WSL (or set THE_ORBIT_GAME_GODOT)"
    root = Path(__file__).resolve().parents[2]
    stage = shutil.copytree(root / "src/frontend/godot", tmp_path / "project",
                            ignore=shutil.ignore_patterns(".godot"))
    shutil.copyfile(root / "tests/godot/flight_scene.gd", stage / "scene.gd")
    package = tmp_path / "ships" / "ferry"
    shutil.copytree(root / "resources/ships/ferry", package)
    shutil.copyfile(root / "resources/ships/ferry-twin/model.glb", package / "替换 模型.glb")
    personal = tmp_path / "levels"
    personal.mkdir()
    (personal/"index.json").write_text(json.dumps(dict(schema="cde2.flight-levels.v1",
        scenes=["local.json", "练习.json", "large.json"])), encoding="utf-8")
    (personal/"local.json").write_text(json.dumps(dict(extends="stress.json", id="local",
        prefix="LAB-", pilot="LAB-01", target="LAB-02")), encoding="utf-8")
    (personal/"练习.json").write_text(json.dumps(dict(extends="tutorial.json", id="practice2")), encoding="utf-8")
    (personal/"large.json").write_text(json.dumps(dict(extends="solar.json", id="many",
        count=10000)), encoding="utf-8")
    menu_file = tmp_path / "ui" / "menu.json"
    menu_file.parent.mkdir()
    menu_file.write_text(json.dumps({"schema": "cde2.flight-menu.v1",
        "scenes": {"first": "practice2", "order": ["practice2"], "hidden": ["many"],
                   "titles": {"practice2": "月球 · 自定义"}},
        "nodes": {"Brand": {"text": "轨道实验室"}, "Body": {"children": ["Card", "Browser"]},
                  "Jump": {"type": "button", "parent": "Footer", "action": "select:solar", "text": "返回地球"}},
        "keys": {"Space": "next"}, "style": {"glass": False}}), encoding="utf-8")

    async def play():
        host = LocalFlight(tmp_path, data_root=tmp_path)
        assert not host.level_errors
        env = {**os.environ, **await host.start(), "XDG_DATA_HOME": str(tmp_path / "data"),
               "TEST_TRIAL_SHIP": str(package),
               "THE_ORBIT_GAME_EXAMPLES_ROOT": str(root / "examples")}
        assert env["THE_ORBIT_GAME_FLIGHT_CATALOG_FILE"] and not env["THE_ORBIT_GAME_FLIGHT_SCENES"]
        assert Path(env["THE_ORBIT_GAME_FLIGHT_MENU_FILE"]) == menu_file
        child = await asyncio.create_subprocess_exec(
            binary, "--headless", "--path", str(stage), "--script", "res://scene.gd", env=env,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        try:
            out, _ = await asyncio.wait_for(child.communicate(), 75)
            assert child.returncode == 0 and b"SCENE_CHECK true" in out and b"ERROR:" not in out, out.decode()
        finally:
            if child.returncode is None:
                child.terminate()
                await child.wait()
            await host.close()
        assert not host.sockets and not host.lock.locked()

    asyncio.run(play())
