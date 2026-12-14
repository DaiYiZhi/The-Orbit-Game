"""Run the real loopback session and a scripted, rendered flight window via WSL exec."""
from __future__ import annotations

import argparse
import asyncio
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def wsl_path(value):
    value = os.fspath(value)
    if not value.startswith("/"):
        value = subprocess.check_output(["wslpath", "-a", value], text=True).strip()
    return Path(value)


async def run(args):
    if args.installation:
        sys.dont_write_bytecode = True
        app = wsl_path(args.installation).resolve(strict=True)
        sys.path.insert(0, str(app / "python"))
        os.environ.update(THE_ORBIT_GAME_APP_ROOT=str(app), THE_ORBIT_GAME_EXAMPLES_ROOT=str(app / "examples"),
                          THE_ORBIT_GAME_JOLT_EXECUTABLE=str(next(app.rglob("JoltConsumer"))),
                          THE_ORBIT_GAME_FLIGHT_CORE=str(next(app.rglob("libthe_orbit_game_flight_core.so"))))
        project = app / "godot"
    else:
        project = Path("src/frontend/godot")
    from the_orbit_game import game
    from the_orbit_game.game.flight_session import LocalFlight
    from the_orbit_game.runtime.paths import runtime_paths
    binary = game.godot_binary()
    if not binary:
        raise RuntimeError("The rendered flight benchmark requires Godot 4.6 in WSL (THE_ORBIT_GAME_GODOT)")
    if args.installation:
        import the_orbit_game.game.flight_world
        assert Path(the_orbit_game.game.flight_world.__file__).resolve().is_relative_to(app)
    directory = wsl_path(args.output)
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="the-orbit-game-flight-") as tmp:
        root = Path(tmp)
        stage = shutil.copytree(project, root/"project", ignore=shutil.ignore_patterns(".godot"))
        mode = ("stress" if args.stress or args.fleet_burn else "manual_burn" if args.manual_burn
                else "controls" if args.controls else "flight")
        script = Path(__file__).with_name(f"godot_{mode}.gd")
        shutil.copyfile(script, stage/"measure.gd")
        host = LocalFlight(root, data_root=root / "personal" if args.controls or args.manual_burn else None)
        # Older comparison installations inherited the environment unchanged.
        render_env = game.godot_environment() if hasattr(game, "godot_environment") else os.environ
        env = {**render_env, **await host.start(), "XDG_DATA_HOME": str(root/"data"),
               "THE_ORBIT_GAME_EXAMPLES_ROOT": str(runtime_paths().examples_root)}
        env["THE_ORBIT_GAME_FLIGHT_REPORTS"] = str(directory)
        command = [binary, "--path", str(stage), "--script", "res://measure.gd", "--", str(directory)]
        if mode == "flight":
            command.append(str(args.seconds))
        if args.no_captures:
            command.append("--no-captures")
        if args.fleet_burn:
            command.append("--fleet-burn")
        process = None
        results = []
        errors = []
        try:
            process = await asyncio.create_subprocess_exec(
                *command, env=env, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
                limit=8 * 1024 * 1024)
            with (directory/"client.log").open("w", encoding="utf-8") as log:
                async with asyncio.timeout(150+args.seconds*11 if mode == "flight" else 540 if args.fleet_burn else 240):
                    async for line in process.stdout:
                        text = line.decode("utf-8", "replace").strip()
                        print(text, file=log, flush=True)
                        if "ERROR:" in text:
                            errors.append(text)
                        if text.startswith("CASE "):
                            results.append(json.loads(text[5:]))
                            (directory/"frames.json").write_text(json.dumps(results, indent=2), encoding="utf-8")
                            if mode == "stress":
                                result = results[-1]
                                print("CASE", json.dumps({k: result.get(k) for k in (
                                    "ok", "gpu", "window", "render_ms", "orbit_ms", "near_ms", "error")}), flush=True)
                            else:
                                print(text, flush=True)
                    code = await process.wait()
                complete = (len(results) == 9 if mode == "flight"
                            else len(results) == 1 and results[0].get("ok") is True)
                if code or errors or not complete:
                    raise RuntimeError(f"Incomplete Godot flight check: {errors[:3]} (see {directory}/client.log)")
        finally:
            if process is not None and process.returncode is None:
                process.terminate()
                await process.wait()
            await host.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, help="External report directory, Windows or Linux")
    parser.add_argument("--seconds", type=float, default=60., help="Duration of each ordinary camera case")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--stress", action="store_true", help="Run the 2,000-ship benchmark through its rendered confirmation dialog")
    modes.add_argument("--fleet-burn", action="store_true", help="Render the 1,000-ship continuous burn through cutoff")
    modes.add_argument("--manual-burn", action="store_true",
                       help="Edit a solar maneuver, confirm in a disposable session and render through cutoff at 10x")
    modes.add_argument("--controls", action="store_true",
                       help="Check rendered planetary depth, Moon track, ship selection, preview and 10x playback")
    parser.add_argument("--no-captures", action="store_true", help="Skip screenshot readbacks during a stress level")
    parser.add_argument("--installation", type=Path, help="Verified WSL Release installation")
    options = parser.parse_args()
    if options.no_captures and not (options.stress or options.fleet_burn):
        parser.error("--no-captures requires --stress or --fleet-burn")
    asyncio.run(run(options))
