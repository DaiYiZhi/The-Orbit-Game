"""Exercise the Pro UI and the independent attach-only terminal."""
import asyncio
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess

import pytest

from the_orbit_game.game import godot_binary
from the_orbit_game.game.flight_commands import FlightCommands


def test_godot_console(tmp_path):
    binary = godot_binary()
    assert binary, "Godot 4.6 is required in WSL (or set THE_ORBIT_GAME_GODOT)"
    root = Path(__file__).resolve().parents[2]
    stage = tmp_path / "client"
    (stage / "flight").mkdir(parents=True)
    for path in ("project.godot", "flight/console.gd"):
        shutil.copyfile(root / "src/frontend/godot" / path, stage / path)
    shutil.copyfile(root / "tests/godot/flight_console.gd", stage / "verify.gd")
    shutil.copyfile(root / "docs/godot-flight/observation.json", stage / "sample.json")
    test = subprocess.run([binary, "--headless", "--path", str(stage), "--script", "res://verify.gd"],
                          env={**os.environ, "XDG_DATA_HOME": str(tmp_path / "data")},
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=15, check=False)
    assert b"FLIGHT_CONSOLE_OK" in test.stdout and b"ERROR:" not in test.stdout, test.stdout.decode()


def test_flight_subprocess_cli(tmp_path):
    asyncio.run(_attach(tmp_path))


async def _attach(tmp_path):
    from the_orbit_game.game.flight_world import FlightWorld
    from the_orbit_game.game.flight_planner import FlightPlanner
    world = FlightWorld()
    planner = FlightPlanner(world)
    commands = FlightCommands(world, planner, tmp_path / "中文 session")

    def request(key, op, **args):
        return dict(v=1, request_id=key, op=op, args=args)

    async def invoke(*args, inputs=()):
        child = await asyncio.create_subprocess_exec(*command, *args, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        data = b"".join(json.dumps(row).encode()+b"\n" for row in inputs)
        raw, err = await asyncio.wait_for(child.communicate(data), timeout=10)
        assert child.returncode == 0, err.decode()
        return [json.loads(line) for line in raw.splitlines()]

    watcher = None
    try:
        await commands.start()
        assert not commands.endpoint.secret
        answer = commands.handle(request("enable", "access", enabled=True))
        command = shlex.split(answer["data"]["command"])
        assert commands.endpoint.secret not in str(command)
        assert Path(command[-1]).stat().st_mode & 0o077 == 0
        info, = await invoke("--once", "describe")
        assert info["data"]["session_id"] == world.session_id
        assert info["data"]["permissions"]["control"] is False
        query = request("obs", "observe", body_ids=["SC-37", "SC-64"], origin_id="SC-64", primary_id="earth")
        proposal = request("proposal", "maneuver.preview", body_id="SC-37", reference_body_id="earth",
                           node_id="N01", frame="RTN", offset_s=10, dv_m_s=[0., 1., 0.], isp_s=300.)
        proposal.update(basis_frame_seq=world.frame, context_revision=world.service.context_revision)
        roster, frame, denied = await invoke("--jsonl", inputs=[request("l", "list", type="ship"), query, proposal])
        assert roster["data"]["total"] == 100
        assert frame["data"] == json.loads(commands.handle(query)["raw_json"])
        assert frame["data"]["bodies"][1]["state"]["position_m"] == [0, 0, 0]
        assert denied["error"]["code"] == "permission_denied"
        watcher = await asyncio.create_subprocess_exec(*command, "--once", "watch SC-37 --fields energy,attitude --hz 10",
                                                        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        first = json.loads(await asyncio.wait_for(watcher.stdout.readline(), timeout=5))
        assert set(first["data"]["bodies"][0]) == {"body_id", "energy", "attitude", "issues"}
        with pytest.raises(asyncio.TimeoutError):
            await asyncio.wait_for(watcher.stdout.readline(), timeout=.25)
        commands.pilot_id = "SC-37"
        assert commands.handle(request("p", "text", line="point SC-37 --frame RTN --ref earth --az 21.2deg --el 13.8deg"))["ok"]
        second = json.loads(await asyncio.wait_for(watcher.stdout.readline(), timeout=5))
        assert second["data"]["frame_seq"] > first["data"]["frame_seq"]
        assert second["data"]["t_s"] == first["data"]["t_s"]
        assert commands.handle(request("grant", "access", enabled=True, body_id="SC-37", grant=["maneuver.preview"]))["ok"]
        proposal.update(request_id="approved", basis_frame_seq=world.frame)
        receipt, = await invoke("--jsonl", inputs=[proposal])
        assert receipt["status"] == "queued"
        for _ in range(1000):
            for packet in planner.poll():
                commands.track_preview(packet)
            notes = commands.notifications()
            if notes:
                break
            await asyncio.sleep(.02)
        assert notes and notes[0]["status"] == "preview_ready", notes
        assert notes[0]["data"]["ignition_s"] < 10 and notes[0]["data"]["duration_s"] > 0
        assert not world.flight.executions
        result, = await invoke("--once", "result approved")
        assert result["data"]["status"] == "preview_ready" and "preview_token" not in str(result)
        ok = commands.handle(request("confirm", "proposal.accept", proposal_id=notes[0]["data"]["proposal_id"]))
        assert ok["status"] == "accepted", ok
        assert "SC-37" in world.flight.executions
        assert world.flight.executions["SC-37"].plan.segments[0].kind == "burn"
        world.step(10.5)
        for packet in planner.poll():
            commands.track_preview(packet)
        executed, = await invoke("--once", "result approved")
        assert executed["data"]["status"] == "executed"
        assert executed["data"]["data"]["node_id"] == "N01"
        assert commands.handle(request("close", "access", enabled=False))["ok"]
        await asyncio.wait_for(watcher.wait(), timeout=5)
        assert not Path(command[-1]).exists()
        access = commands.handle(request("narrow", "access", enabled=True, body_ids=["earth", "SC-64"]))
        command = shlex.split(access["data"]["command"])
        scoped, revoked, denied = await invoke("--jsonl", inputs=[request("list", "list"),
            request("prior", "result", target_request_id="approved"), query])
        assert scoped["data"]["total"] == 2
        assert revoked["data"]["error"]["code"] == "access_revoked"
        assert denied["error"]["code"] == "unknown_body"
    finally:
        if watcher and watcher.returncode is None:
            watcher.kill()
            await watcher.wait()
        await commands.close()
        planner.close()
        world.close()
