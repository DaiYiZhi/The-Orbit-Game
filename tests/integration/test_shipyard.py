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


ROOT = Path(__file__).resolve().parents[2]
EDITOR = ROOT / "src/frontend/public/assets/shipyard"


def test_shipyard_geometry():
    subprocess.run(["node", str(ROOT / "tests/frontend/shipyard_geometry.mjs")], check=True, timeout=30)


def _generate(case):
    # Use the exact scripts served by the launcher, without a browser/DOM shim.
    script = """
        import "./design.js";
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


@pytest.mark.parametrize("case", ["sample", "triangle", "gap", "max"])
def test_shipyard_package(tmp_path, case):
    spec, model = _generate(case)
    folder = tmp_path / "ships" / "tern-01"
    folder.mkdir(parents=True)
    (folder / "ship.json").write_bytes(spec)
    (folder / "model.glb").write_bytes(model)
    ship = _ship_hardware("personal:tern-01", tmp_path)
    assert ship["name"] == "燕鸥 01"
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
        # Exercise the same Godot GLTFDocument and ImporterMesh path used by flight.
        stage = tmp_path / "project"
        stage.mkdir()
        (stage / "project.godot").write_text("config_version=5\n")
        shutil.copyfile(ROOT / "src/frontend/godot/flight/appearance.gd", stage / "appearance.gd")
        shutil.copyfile(ROOT / "tests/godot/shipyard.gd", stage / "verify.gd")
        run = subprocess.run([godot_binary(), "--headless", "--path", str(stage), "--script",
                              "res://verify.gd", "--", str(folder)], timeout=20,
                             env={**os.environ, "XDG_DATA_HOME": str(tmp_path / "godot")},
                             capture_output=True, text=True)
        assert run.returncode == 0 and "SHIPYARD_OK" in run.stdout, run.stdout + run.stderr
