"""Operator-owned flight window. The local world is created on menu selection."""
from __future__ import annotations

import argparse
import asyncio
from pathlib import Path
import shutil
import signal
import tempfile

from the_orbit_game.game import godot_binary, godot_environment
from the_orbit_game.runtime.paths import runtime_paths
from .flight_session import LocalFlight


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--operator-port", type=int, required=True)
    port = parser.parse_args().operator_port
    if not 1 <= port <= 65535:
        parser.error("invalid Operator port")
    binary = godot_binary()
    if not binary:
        raise RuntimeError("Install Godot 4.6 in WSL or set THE_ORBIT_GAME_GODOT")
    paths = runtime_paths()
    project = paths.app_root / "godot"
    if not project.is_dir():
        project = paths.app_root / "src/frontend/godot"
    scratch = paths.temp_root / "godot"
    scratch.mkdir(parents=True, exist_ok=True)

    def stop(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)
    try:
        with tempfile.TemporaryDirectory(prefix="flight-", dir=scratch) as tmp:
            staged = shutil.copytree(project, Path(tmp) / "project", ignore=shutil.ignore_patterns(".godot"))
            asyncio.run(run_client(binary, staged, port, paths.examples_root))
    except KeyboardInterrupt:
        pass


async def run_client(binary, staged, operator_port, examples):
    host = LocalFlight(staged.parent, data_root=runtime_paths().data_root)
    try:
        env = {**godot_environment(), **await host.start(), "XDG_DATA_HOME": str(staged.parent / "data"),
               "THE_ORBIT_GAME_FLIGHT_REPORTS": str(runtime_paths().temp_root / "reports" / "godot-flight"),
               "THE_ORBIT_GAME_OPERATOR_PORT": str(operator_port), "THE_ORBIT_GAME_EXAMPLES_ROOT": str(examples)}
        child = await asyncio.create_subprocess_exec(
            binary, "--path", str(staged), "res://flight/main.tscn", env=env)
        try:
            status = await child.wait()
            if status != 0:
                raise SystemExit(status)
        finally:
            if child.returncode is None:
                child.terminate()
                try:
                    await asyncio.wait_for(child.wait(), 4)
                except asyncio.TimeoutError:
                    child.kill()
                    await child.wait()
    finally:
        await host.close()


if __name__ == "__main__":
    main()
