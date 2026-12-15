"""Disposable, digest-pinned long Flight input. Never adopts an Operator Rail."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.streams.rail_table import RailTable


BASE = ("sun", "mercury", "venus", "earth", "moon", "mars", "jupiter_barycenter",
        "saturn_barycenter", "uranus_barycenter", "neptune_barycenter")
GALILEAN = ("io", "europa", "ganymede", "callisto")
RECIPES = {
    "journey": ("journey-730-20260521.trk", 120, BASE, (), ()),
    "expedition": ("expedition-2026-05-22.trk", 1800, BASE+GALILEAN+("titan","pluto","charon"),
                   ("jupiter","saturn"), ("jupiter_moons","saturn_moons","pluto_moons")),
    "jovian": ("jovian-2030.trk", 120, BASE+GALILEAN, ("jupiter",), ("jupiter_moons",)),
}


def _digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def journey_rail(scene) -> Path:
    paths = runtime_paths()
    directory = paths.temp_root / "ephemeris" / "rails"
    if directory.is_symlink() or directory.parent.is_symlink():
        raise ValueError("远航缓存目录不能是符号链接")
    directory.mkdir(parents=True, exist_ok=True)
    name, dt, selected, centers, extras = RECIPES[scene["id"]]
    if scene["rail"] != name:
        raise ValueError("远航星历标识无效")
    target = directory / name
    if target.is_symlink():
        raise ValueError("远航星历不能使用符号链接")
    if target.is_file() and _digest(target) == scene["sha256"]:
        return target

    # The converter validates SPK structure, coverage and every resulting
    # Hermite state. Require the exact release inputs before invoking it.
    root = paths.ephemeris_root
    manifest = json.loads((root / "kernels.manifest.json").read_text("utf-8"))
    filenames = {"de440":"de440.bsp","naif0012":"naif0012.tls","jupiter_moons":"jup365.bsp",
                 "saturn_moons":"sat441.bsp","pluto_moons":"plu060.bsp"}
    for key in ("de440", "naif0012", *extras):
        filename = filenames[key]
        item = next((k for k in manifest["kernels"] if k["key"] == key), None)
        file = root / "kernels" / filename
        if (not item or item["filename"] != filename or file.is_symlink() or not file.is_file()
                or file.stat().st_size != item["bytes"] or _digest(file) != item["sha256"]):
            raise ValueError(f"远航需要已校验的 {filename}，请在启动页星历工具准备原始内核")

    # Separate processes also isolate CSPICE's global kernel pool. A cancelled
    # or failed build leaves the previous cache and any live file handles intact.
    with tempfile.TemporaryDirectory(dir=directory, prefix="journey-") as tmp:
        candidate = Path(tmp) / name
        inputs = [arg for key in ("de440", *extras) for arg in ("--bsp", str(root/"kernels"/filenames[key]))]
        result = subprocess.run([
            sys.executable, str(paths.app_root / "tools/ephemeris/create_solar_system_from_spice.py"),
            *inputs, "--bodies", *selected, "--strict-bodies",
            *(["--planet-centers", *centers] if centers else []),
            "--epoch", scene["epoch"], "--duration-days", str(scene["coverage_s"]/86400), "--rails-units", "m",
            "--sample-dt-hours", str(dt/3600), "--rail-interpolation", "hermite-v1",
            "--snapshot-json", "", "--rebound-output", "", "--progress", "0",
            "--rails-output", str(candidate)], cwd=paths.app_root, capture_output=True, timeout=300)
        if result.returncode:
            raise ValueError("生成远航星历失败 " + result.stderr.decode("utf-8", "replace")[-480:])
        table = RailTable(candidate, verify_all=True)
        try:
            if table.descriptor.to_dict()["sha256"] != scene["sha256"]:
                raise ValueError("远航星历与关卡摘要不符，未采用")
            table.require_coverage(0., scene["coverage_s"])
        finally:
            table.close()
        candidate.replace(target)
    return target
