"""REBOUND scene construction and per-particle metadata for both output formats."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
from typing import Any

from the_orbit_game.streams.rebound_gravity import configure_stream_simulation


def load_rebound_module() -> Any:
    try:
        import rebound as rebound_module
    except Exception as exc:
        raise SystemExit(
            "Could not import the vendored REBOUND build. Follow "
            "docs/windows-wsl-install.md and run `.\\the-orbit-game.ps1 doctor`."
        ) from exc
    return rebound_module


def load_input_metadata_packet(input_path: str | None) -> dict[str, Any]:
    if not input_path:
        return {}
    metadata_path = Path(input_path).with_suffix(Path(input_path).suffix + ".json")
    if Path(input_path).suffix.lower() == ".json":
        metadata_path = Path(input_path)
    if not metadata_path.exists():
        return {}
    try:
        packet = json.loads(metadata_path.read_text(encoding="utf-8"))
    except Exception as exc:
        print(f"[rebound] warning: could not read metadata {metadata_path}: {exc}", file=sys.stderr)
        return {}
    return packet if isinstance(packet, dict) else {}


def read_scene_metadata(args: argparse.Namespace) -> None:
    packet = args._input_metadata_packet = load_input_metadata_packet(args.input)
    bodies = packet.get("bodies")
    args._body_metadata = bodies if isinstance(bodies, list) else []
    units = packet.get("units")
    args._input_metadata_units = units if isinstance(units, dict) else {}


def body_metadata(args: argparse.Namespace | None, index: int) -> dict[str, Any]:
    metadata = getattr(args, "_body_metadata", []) if args is not None else []
    if 0 <= index < len(metadata) and isinstance(metadata[index], dict):
        return metadata[index]
    return {}


def particle_name(index: int, particle: Any, args: argparse.Namespace | None = None) -> str:
    """Return the declared ID or the stable REBOUND index/hash fallback."""
    meta = body_metadata(args, index)
    if meta.get("body_id"):
        return str(meta["body_id"])
    return f"rebound_{index}_{particle.hash.value}"


def particle_radius(particle: Any, fallback: float) -> float:
    """
    获取粒子半径。如果粒子设置了 r 属性且 > 0 则使用该值，
    否则使用 fallback 默认半径（粒度为 0 的测试粒子通常 r=0）。
    """
    radius = float(getattr(particle, "r", 0.0))
    return radius if radius > 0.0 else fallback


def metadata_radius(args: argparse.Namespace, index: int) -> float | None:
    meta = body_metadata(args, index)
    for key in ("radius", "radius_cm"):
        if key in meta:
            try:
                radius = float(meta[key])
            except (TypeError, ValueError):
                return None
            return radius if radius > 0.0 else None
    return None


def build_default_simulation(integrator: str | None = None) -> Any:
    sim = load_rebound_module().Simulation()
    sim.G = 1.0
    sim.integrator = "ias15"
    sim.add(m=1.0, hash="star", r=0.08)
    sim.add(m=1.0e-3, a=1.0, e=0.03, hash="planet", r=0.025)
    sim.add(m=0.0, a=1.45, e=0.15, f=0.8, hash="test_0", r=0.012)
    sim.add(m=0.0, a=1.75, e=0.08, f=2.1, hash="test_1", r=0.012)
    sim.move_to_com()
    return configure_stream_simulation(sim, integrator)


def load_simulation(path: Path, snapshot: int, integrator: str | None = None) -> Any:
    """Load a physical scene or a frame of a REBOUND SimulationArchive."""
    rebound_module = load_rebound_module()
    if path.suffix.lower() == ".json":
        from the_orbit_game.maneuvers.model import Units, identifier, number, vec
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict) or data.get("schema") not in ("the_orbit_game.physical-scene.v1", "cde2.physical-scene.v1"):
            raise ValueError("JSON input must use the_orbit_game.physical-scene.v1")
        Units.from_metadata(data)
        bodies = data.get("bodies")
        if not isinstance(bodies, list) or not 1 <= len(bodies) <= 10000:
            raise ValueError("A physical scene requires 1-10000 bodies")
        sim = rebound_module.Simulation()
        sim.integrator = "ias15"
        sim.G = number(data.get("G"), "G", minimum=0)
        ids = set()
        for body in bodies:
            if not isinstance(body, dict):
                raise ValueError("Scene bodies must be objects")
            body_id = identifier(body.get("body_id"), "body_id")
            if body_id in ids:
                raise ValueError("Scene body IDs must be unique")
            ids.add(body_id)
            x, y, z = vec(body.get("position"))
            vx, vy, vz = vec(body.get("velocity"))
            sim.add(m=number(body.get("mass_kg", 0), "mass_kg", minimum=0),
                    r=number(body.get("radius", 0), "radius", minimum=0), x=x, y=y, z=z, vx=vx, vy=vy, vz=vz)
    else:
        sim = rebound_module.Simulation(str(path), snapshot=snapshot)
    return configure_stream_simulation(sim, integrator)
