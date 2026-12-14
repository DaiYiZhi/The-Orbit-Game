"""The new namespace writes only current IDs while reading reviewed older inputs."""
from __future__ import annotations

import json
from pathlib import Path
import struct

import pytest

from the_orbit_game.game.flight_levels import scene_index
from the_orbit_game.game.flight_ship import compile_ship
from the_orbit_game.maneuvers.model import ManeuverError, parse_plan
from the_orbit_game.maneuvers.storage import PlanStore
from the_orbit_game.runtime import future_wire, state_frame
from the_orbit_game.streams.ephemeris import EphemerisTable
from the_orbit_game.streams.rebound_scene import load_simulation

ROOT = Path(__file__).resolve().parents[2]


def read(relative: str) -> dict:
    return json.loads((ROOT / relative).read_text(encoding="utf-8"))


def test_old_plan_is_read_only_until_explicit_save(tmp_path):
    original = read("examples/maneuvers/earth_transfer.json")
    assert original["schema"] == "the_orbit_game.maneuver-plan.v1"
    store = PlanStore(tmp_path)
    store.root.mkdir()
    path = store.root / (original["id"] + ".json")
    legacy = {**original, "schema": "cde2.maneuver-plan.v1"}
    raw = json.dumps(legacy).encode()
    path.write_bytes(raw)
    plan = store.load(original["id"])
    assert path.read_bytes() == raw
    assert plan.to_dict() == parse_plan(original).to_dict()
    store.save(plan)
    assert json.loads(path.read_bytes())["schema"] == "the_orbit_game.maneuver-plan.v1"
    assert store.load(original["id"]) == plan
    assert [s.id for s in plan.segments] == [s["id"] for s in original["segments"]]
    with pytest.raises(ManeuverError, match="Expected"):
        parse_plan({**legacy, "schema": "cde2.maneuver-plan.v2"})


def test_legacy_personal_levels_and_ship_type(tmp_path):
    directory = tmp_path / "levels"
    directory.mkdir()
    index = {"schema": "cde2.flight-levels.v1", "scenes": ["previous.json"]}
    (directory / "index.json").write_text(json.dumps(index), encoding="utf-8")
    level = read("examples/levels/tutorial.json")
    level.update(id="previous", schema="cde2.flight-level.v1")
    (directory / "previous.json").write_text(json.dumps(level), encoding="utf-8")
    loaded = next(scene for scene in scene_index(data_root=tmp_path) if scene["id"] == "previous")
    assert loaded["schema"] == "the_orbit_game.flight-level.v1"
    doc = read("resources/ships/ferry/ship.json")
    doc["schema"] = "cde2.ship-type.v2"
    assert compile_ship(doc["id"], doc)["schema"] == "the_orbit_game.ship-type.v2"


def test_legacy_ephemeris_and_physical_scene(tmp_path):
    doc = read("examples/inputs/maneuver_earth_orbit.json")
    doc["schema"] = "cde2.physical-scene.v1"
    scene = tmp_path / "old.json"
    scene.write_text(json.dumps(doc), encoding="utf-8")
    assert load_simulation(scene, 0).N == len(doc["bodies"])
    header = json.dumps(dict(schema="cde2.rebound.ephemeris.v1", frame_count=1, body_count=1,
                             bodies=[{"body_id": "Earth"}], t_start_seconds=0, t_end_seconds=0,
                             sample_dt_seconds=1)).encode()
    cache = tmp_path / "old.eph"
    cache.write_bytes(b"CDE2EPH1" + struct.pack("<I", len(header)) + header + struct.pack("<6d", *range(6)))
    assert list(EphemerisTable.load(cache).data) == list(range(6))


def test_eight_byte_wire_ids():
    assert state_frame.MAGIC == b"TOG_KIN1"
    assert future_wire.BINARY_HEADER_MAGIC == b"TOG_BIN1"
    assert (future_wire.FUTURE_MAGIC, future_wire.FUTURE_MAGIC_V2, future_wire.RAIL_WINDOW_MAGIC) == (
        b"TOG_FT1\0", b"TOG_FT2\0", b"TOG_FT3\0")
    assert future_wire.binary_payload_length(b"TOG_BIN1 1024\n") == 1024
