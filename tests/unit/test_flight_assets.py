"""Shape packages use a private window cache, not simulation state or editor imports."""
from __future__ import annotations

import json
import shutil
import struct

import pytest

from the_orbit_game.game.flight_assets import FlightAssets
from the_orbit_game.game.flight_glb import validate_glb
from the_orbit_game.game.flight_levels import _ship_hardware, _ship_templates, scene_index
from the_orbit_game.game.flight_ship import ship_visual
from the_orbit_game.runtime.paths import runtime_paths


@pytest.fixture
def package(tmp_path):
    root = runtime_paths().app_root / "resources/ships"
    ship = tmp_path / "个人 文件" / "ships" / "club"
    shutil.copytree(root / "ferry", ship)
    path = ship/"ship.json"
    doc = json.loads(path.read_text())
    doc["id"] = "club"
    path.write_text(json.dumps(doc))
    return ship


def test_catalogue_and_hardware_are_scoped_to_the_chosen_package(package):
    data = package.parents[1]
    levels = data/"levels"
    levels.mkdir()
    (levels/"index.json").write_text(json.dumps(dict(schema="the_orbit_game.flight-levels.v1", scenes=["x.json"])))
    (levels/"x.json").write_text(json.dumps(dict(extends="ferry.json", id="custom", ship_type="club")))
    trial = scene_index(data_root=data)[-1]
    assert trial["ship_type"] == "personal:club"
    hardware = _ship_hardware(trial["ship_type"], data)
    assert hardware["visual"] == {"model_path": "model.glb"}
    assert hardware["dry_mass_kg"] == 4000
    snapshot = _ship_templates(trial, [("SC-01", None), ("SC-02", None)], data_root=data)
    # Prediction workers have the same templates but no personal root.
    frozen = _ship_templates(trial, [("SC-01", None), ("SC-02", None)], snapshot)
    assert frozen["personal:club"]["thrust_n"] == hardware["thrust_n"]
    with pytest.raises(ValueError):
        _ship_hardware("personal:club")
    (package/"parts.json").write_text("no type here")
    assert _ship_hardware("personal:club", data)["name"] == hardware["name"]
    (package.parent/"club.json").write_text("{}")
    with pytest.raises(ValueError, match="Duplicate"):
        _ship_hardware("personal:club", data)


@pytest.mark.parametrize("path", ["../hull.glb", "/ship.glb", "p/../h.glb", "D:/a.glb", "url://a.glb",
                                  "parts//model.glb", r"parts\hull.glb", "res://art/ships/a.glb", "model.tscn"])
def test_relative_asset_paths(path):
    with pytest.raises(ValueError):
        ship_visual({"model_path": path})


def test_live_cache_recovers_reuses_and_retires_blobs(package, tmp_path):
    live = FlightAssets(package.parents[1])
    live.directory = tmp_path/"cache"
    live.directory.mkdir()
    live.scan()
    assert live._index["choices"] == ["personal:club"]
    key = "ship/personal:club"
    live.active = {"personal:club", "ferry"}
    live.scan()
    previous = live._index["assets"][key]
    assert previous["file"] == live._index["assets"]["ship/ferry"]["file"]
    blob = live.directory/previous["file"]
    assert blob.read_bytes() == (package/"model.glb").read_bytes()
    path = package/"ship.json"
    doc = json.loads(path.read_text())
    doc["visual"].update(model_path="配件 模型/main.glb", scale=0.25)
    path.write_text(json.dumps(doc))
    sub = package/"配件 模型"
    sub.mkdir()
    part = sub/"main.glb"
    part.symlink_to(package/"model.glb")
    live.scan()
    assert key in live._index["errors"] and live._index["assets"][key] == previous
    part.unlink()
    part.write_bytes(b"glTF")
    live.scan()
    assert live._index["assets"][key] == previous
    shutil.copyfile(live.builtin/"ships/ferry-twin/model.glb", part)
    live.scan()
    updated = live._index["assets"][key]
    assert updated["file"] != previous["file"] and updated["scale"] == .25
    assert blob.exists() and key not in live._index["errors"]
    path.write_text('{"visual":')
    live.scan()
    assert live._index["assets"][key] == updated and key in live._index["errors"]
    live.active = set()
    live.scan()
    assert key not in live._index["assets"] and not blob.exists()
    assert live._index["assets"]["body/earth"]["mode"] == "globe"


def test_rotation_limits_refresh_by_id_without_replacing_mesh(package, tmp_path):
    live = FlightAssets(package.parents[1])
    live.directory = tmp_path/"cache"
    live.directory.mkdir()
    key = "ship/personal:club"
    live.active = {"personal:club"}
    live.scan()
    digest = live._index["assets"][key]["file"]
    file = package/"ship.json"
    doc = json.loads(file.read_text())
    stop = dict(min_deg=None, max_deg=40, rest_deg=15, enabled=True)
    doc["extensions"] = {"orbit.rotation_constraints": dict(version=1, frame="body", joints={"panel": stop})}
    file.write_text(json.dumps(doc))
    live.scan()
    prior = live._index["assets"][key]
    assert prior["file"] == digest
    assert prior["rotation_limits"]["panel"] == dict(minDeg=None, maxDeg=40, restDeg=15, enabled=True)
    for invalid in (dict(rest_deg=60), dict(enabled=1), dict(min_deg=-340), dict(max_deg=True)):
        doc["extensions"]["orbit.rotation_constraints"]["joints"]["panel"] = {**stop, **invalid}
        file.write_text(json.dumps(doc))
        live.scan()
        assert key in live._index["errors"] and live._index["assets"][key] == prior


def test_glb_rejects_external_resources_and_invalid_structure(package):
    raw = (package/"model.glb").read_bytes()
    validate_glb(raw)
    size = struct.unpack_from("<I", raw, 12)[0]
    binary = raw[20+size:]
    invalid = bytearray(raw)
    struct.pack_into("<f", invalid, 28+size, float("nan"))
    with pytest.raises(ValueError, match="顶点"):
        validate_glb(invalid)
    # A self-contained indexed triangle is the usual Blender export.
    doc = json.loads(raw[20:20+size])
    index = len(doc["accessors"])
    doc["meshes"][0]["primitives"][0]["indices"] = index
    doc["accessors"].append(dict(bufferView=len(doc["bufferViews"]), componentType=5123,
                                 count=3, type="SCALAR"))
    doc["bufferViews"].append(dict(buffer=0, byteOffset=len(binary)-8, byteLength=6))
    doc["buffers"][0]["byteLength"] += 8
    text = json.dumps(doc).encode()
    text += b" "*(-len(text) % 4)
    head = struct.pack("<4sIII4s", b"glTF", 2, 28+len(text)+len(binary), len(text), b"JSON")
    prefix = head+text+struct.pack("<I", len(binary))+binary[4:]
    validate_glb(prefix+struct.pack("<4H", 0, 1, 2, 0))
    with pytest.raises(ValueError, match="索引"):
        validate_glb(prefix+struct.pack("<4H", 0, 1, 65535, 0))
    for change in (lambda d: d["buffers"][0].update(uri="../escape.bin"),
                   lambda d: d.update(images=[{"uri": "https://example.invalid/texture.png"}]),
                   lambda d: d["nodes"][0].update(children=[0]),
                   lambda d: d["bufferViews"][0].update(byteOffset=len(raw)),
                   lambda d: d["accessors"][0].update(count=1000000000),
                   lambda d: d.update(extensionsRequired=["KHR_draco_mesh_compression"]),
                   lambda d: d.update(animations=[{}])):
        doc = json.loads(raw[20:20+size])
        change(doc)
        text = json.dumps(doc).encode()
        text += b" "*(-len(text) % 4)
        head = struct.pack("<4sIII4s", b"glTF", 2, 20+len(text)+len(binary), len(text), b"JSON")
        with pytest.raises(ValueError):
            validate_glb(head+text+binary)
