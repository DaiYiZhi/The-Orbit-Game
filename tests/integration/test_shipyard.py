"""Validate the offline editor's actual packages with the local flight loaders."""
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import zipfile

import numpy as np
import pytest

from the_orbit_game.game import godot_binary
from the_orbit_game.game.flight_glb import validate_glb
from the_orbit_game.game.flight_levels import _ship_hardware
from the_orbit_game.game.flight_performance import performance


ROOT = Path(__file__).resolve().parents[2]
EDITOR = ROOT / "src/frontend/public/assets/shipyard"


def test_shipyard_geometry():
    subprocess.run(["node", str(ROOT / "tests/frontend/shipyard_geometry.mjs")], check=True, timeout=30)


@pytest.mark.parametrize("name", ["ferry", "ferry-twin"])
def test_shipyard_matches_native_hardware_preview(name):
    source = """
        import "./design.js";
        import "./hardware.js";
        import {readFileSync} from "node:fs";
        const h=Shipyard.hardware;
        const data=h.normalize(JSON.parse(readFileSync(process.argv[1], "utf8")));
        console.log(JSON.stringify([0,.2,.5,.77,1].map(x=>h.sample(data,x))));
    """
    path = ROOT / "resources/ships" / name / "ship.json"
    rows = json.loads(subprocess.check_output(["node", "--input-type=module", "-e", source, str(path)],
                                              cwd=EDITOR, timeout=15))
    hw = _ship_hardware(name)
    for row in rows:
        live = performance(hw, hw["dry_mass_kg"], row["fuel"])
        for key, field in (("total", "mass_kg"), ("flow", "mass_flow_kg_s"), ("pitch", "pitch_90_s"),
                           ("duration", "full_thrust_duration_s"), ("dv", "remaining_delta_v_m_s"),
                           ("accel", "max_acceleration_m_s2"), ("center", "com_body_m")):
            assert row[key] == pytest.approx(live[field], rel=1e-11, abs=1e-11)
        assert row["inertia"] == pytest.approx(np.diag(live["inertia_body_kg_m2"]))
        assert row["angularAcceleration"] == pytest.approx(live["max_angular_acceleration_rad_s2"])
        for i, alpha in enumerate(row["angularAcceleration"]):
            ramp = min(np.radians(hw["max_rate_deg_s"][i]) / alpha, np.sqrt(np.pi / (2 * alpha)))
            assert row["turn90"][i] == pytest.approx(hw["turn_delay_s"] + ramp + np.pi / (2*ramp*alpha))


def _generate(case):
    # Use the exact scripts served by the launcher, without a browser/DOM shim.
    script = """
        import "./design.js";
        import "./hardware.js";
        import "./combat.js";
        import "./joints.js";
        import "./mesh.js";
        import "./export.js";
        const ship = Shipyard.initial(), d = ship.design;
        if (process.argv[1] === "max") {
            d.sides = 12;
            d.sections = Array.from({length: Shipyard.limit}, () => ({
                ...Shipyard.part("engine"), covered:true,
            }));
        } else if (process.argv[1] === "gap") {
            d.sides = 0;
            d.sections = [Shipyard.part("tank"), Shipyard.part("gap"), Shipyard.part("tank")];
            d.sections[1].width = 150;
        } else if (process.argv[1] === "triangle") {
            Shipyard.setSides(d,3);
            d.sections[0].mounts[0].face = 1;
        }
        const mesh = Shipyard.build(d);
        const files = Shipyard.filesFor(ship,mesh);
        Shipyard.read(JSON.parse(new TextDecoder().decode(files["ship.json"])));
        const zip = Shipyard.pack(ship.id,files);
        process.stdout.write(new Uint8Array(await zip.arrayBuffer()));
    """
    data = subprocess.check_output(["node", "--input-type=module", "-e", script, case],
                                   cwd=EDITOR, timeout=30)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        assert sorted(archive.namelist()) == ["tern-01/model.glb", "tern-01/ship.json"]
        return archive.read("tern-01/ship.json"), archive.read("tern-01/model.glb")


def test_step_assembly_round_trip(tmp_path):
    raw = subprocess.check_output(["node", str(ROOT / "tests/frontend/shipyard_import.mjs")], timeout=45)
    folder = tmp_path / "ships" / "custom-01"
    folder.mkdir(parents=True)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        for name in ("ship.json", "model.glb"):
            (folder / name).write_bytes(archive.read("custom-01/" + name))
    validate_glb((folder / "model.glb").read_bytes())
    ship = _ship_hardware("personal:custom-01", tmp_path)
    assert "前油箱" in dict(ship["part_names"]).values()
    doc = json.loads((folder / "ship.json").read_bytes())
    assert ship["combat"].to_dict()["parts"] == doc["combat"]["parts"]
    bindings = doc["extensions"]["orbit.turret_lasers"]
    assert ship["combat"].turret_lasers.to_dict() == bindings
    turret_id, = bindings["turrets"]
    assert turret_id in dict(ship["part_names"])
    assert doc["combat"]["parts"][turret_id] == {"max_hp": 20, "threshold": 1}
    assert doc["combat"]["laser"] == {"strength": 13, "half_distance_m": 700}
    _check_godot(tmp_path, folder)


@pytest.mark.parametrize("case", ["sample", "triangle", "gap", "max"])
def test_shipyard_package(tmp_path, case):
    spec, model = _generate(case)
    folder = tmp_path / "ships" / "tern-01"
    folder.mkdir(parents=True)
    (folder / "ship.json").write_bytes(spec)
    (folder / "model.glb").write_bytes(model)
    ship = _ship_hardware("personal:tern-01", tmp_path)
    assert ship["name"] == "燕鸥 01"
    assert "combat" not in json.loads(spec)
    assert ship["thrust_n"] == 120000 and ship["fuel_mass_kg"] == 8000
    assert ship["visual"] == {"model_path": "model.glb"}
    validate_glb(model)
    size = int.from_bytes(model[12:16], "little")
    gltf = json.loads(model[20:20+size])
    assert all(view["byteStride"] == 24 for view in gltf["bufferViews"])
    data = np.frombuffer(model, dtype="<f4", offset=28+size).reshape(-1, 6)
    assert np.isfinite(data).all()
    assert np.allclose(np.linalg.norm(data[:, 3:], axis=1), 1.)
    points = data[:, :3]
    dims = ship["dimensions_m"]
    assert np.allclose(np.ptp(points, axis=0), [dims["width"], dims["height"], dims["length"]])
    assert np.allclose(points.min(axis=0), -points.max(axis=0))
    assert np.linalg.norm(points, axis=1).max() == pytest.approx(ship["radius_m"])
    if case == "gap":
        assert dims == pytest.approx({"length": 16.4, "width": 4.8, "height": 4.8})
        assert not (np.abs(points[:, 2]) < 1.199).any()
        assert len(json.loads(spec)["components"]) == 2
    if case == "sample":
        _check_godot(tmp_path, folder)


def _check_godot(tmp_path, folder):
    # Exercise the same Godot GLTFDocument and ImporterMesh path used by flight.
    stage = tmp_path / "project"
    stage.mkdir()
    flight = stage / "flight"
    flight.mkdir()
    (stage / "project.godot").write_text("config_version=5\n")
    for script in ("appearance.gd", "proximity.gd"):
        shutil.copyfile(ROOT / "src/frontend/godot/flight" / script, flight / script)
    shutil.copyfile(ROOT / "tests/godot/shipyard.gd", stage / "verify.gd")
    run = subprocess.run([godot_binary(), "--headless", "--path", str(stage), "--script",
                          "res://verify.gd", "--", str(folder)], timeout=20,
                         env={**os.environ, "XDG_DATA_HOME": str(tmp_path / "godot")},
                         capture_output=True, text=True)
    assert run.returncode == 0 and "SHIPYARD_OK" in run.stdout, run.stdout + run.stderr
    assert "SCRIPT ERROR" not in run.stderr, run.stderr
