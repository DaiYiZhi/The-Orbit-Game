"""Exercise host-neutral export code without a Windows CAD runtime."""
import json
from types import SimpleNamespace as NS

import pytest

from tools.cad.Fusion.OrbitShip.OrbitShip import export


class Attributes:
    def __init__(self, **entries):
        self.entries = entries

    def itemByName(self, group, key):
        assert group == "TheOrbitGame"
        return NS(value=self.entries[key]) if key in self.entries else None


def test_fusion_instances_in_metres_and_failed_export_preserves_file(tmp_path):
    mesh = NS(triangleCount=1, nodeIndices=[0, 1, 2],
              nodeCoordinatesAsDouble=[0, 0, 0, 100, 0, 0, 0, 100, 0])
    body = NS(name="前罐", isVisible=True, isSolid=True, attributes=Attributes(id="body"),
              meshManager=NS(createMeshCalculator=lambda: NS(calculate=lambda: mesh)))
    component = NS(entityToken="local", bRepBodies=[body], attributes=Attributes(type="tank"))

    def occurrence(number):
        transform = NS(getCell=lambda i, j: number*100 if (i, j) == (2, 3) else int(i == j))
        return NS(isVisible=True, attributes=Attributes(id=f"occ_{number}"), component=component,
                  fullPathName=f"整船+储罐:{number}", transform2=transform)

    root = NS(bRepBodies=[], name="船", entityToken="root",
              allOccurrences=[occurrence(1), occurrence(2), NS(isVisible=False)])
    target = tmp_path/"空 格.togcad"
    assert export(root, target) == 2
    original = target.read_bytes()
    doc = json.loads(original)
    assert doc["schema"] == "the_orbit_game.cad.v1" and doc["units"] == "m"
    a, b = doc["objects"]
    assert a["definition"] == b["definition"] and a["id"] != b["id"]
    assert a["branch"] == ["整船", "储罐:1"] and a["type"] == "tank"
    assert b["matrix"][14] == 2 and a["positions"][3] == 1
    mesh.triangleCount = 0
    with pytest.raises(ValueError):
        export(root, target)
    assert target.read_bytes() == original
    assert list(tmp_path.iterdir()) == [target]
