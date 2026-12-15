"""Ordered level catalogs, independent deployments and personal JSON overrides."""
from contextlib import closing
import json

import numpy as np
import pytest

from the_orbit_game.game.flight_levels import _orbits, deploy, scene_index, level_file
from the_orbit_game.streams.rail_table import RailTable


def stress():
    return next(scene for scene in scene_index() if scene["id"] == "stress")


def test_personal_timeline_and_practice_validation(tmp_path):
    folder = tmp_path/"levels"
    cases = []
    for change in ({"arm_after": "approach"}, {"stop_s": 28.001}, {"stop_s": 24},
                   {"samples": 1}, {"forecast_s": 0}, {"camera": []}, {"burns": []},
                   {"camera": [{"at_s": 0, "mode": "near", "body": "absent", "label": "测试"}]}):
        cases.append(dict(extends="stress.json", benchmark={**stress()["benchmark"], **change}))
    spec = stress()["benchmark"]
    spec["burns"][0]["at_s"] = 20
    cases.append(dict(extends="stress.json", benchmark=spec))
    cases.append(dict(extends="stress.json", pilot="SC-03"))
    fleet = next(scene["benchmark"] for scene in scene_index() if scene["id"] == "stress-burn")
    for change in ({"duration_s": 0}, {"duration_s": 303}, {"at_s": 1.011}, {"thrust_n": -1}):
        cases.append(dict(extends="stress-burn.json", benchmark={**fleet, "burn": {**fleet["burn"], **change}}))
    cases.append(dict(extends="stress-burn.json", pair=stress()["pair"]))
    cases.append(dict(extends="tutorial.json", practice={"node_s": -1}))
    _index(folder, *(f"trial-{i}.json" for i in range(len(cases))))
    for i, entry in enumerate(cases):
        _write(folder/f"trial-{i}.json", dict(entry, id=f"bad-{i}"))
    errors = []
    assert scene_index(data_root=tmp_path, on_error=errors.append) == scene_index()
    assert len(errors) == len(cases)


def test_stress_levels_have_four_fixed_regions():
    scenes = scene_index()
    assert [scene["id"] for scene in scenes] == [
        "solar", "tutorial", "jupiter", "neptune", "ferry", "journey",
        "expedition", "jovian", "laser", "stress", "stress-burn"]
    scene, burn = scenes[-2:]
    assert burn["count"] == 1000 and burn["fleet"] and "pair" not in burn
    assert [r["count"] for r in burn["regions"]] == [250]*4
    assert burn["benchmark"]["kind"] == "fleet_burn"
    assert burn["benchmark"]["burn"]["duration_s"] == 300
    assert scene["fleet"] is True and isinstance(scene["benchmark"], dict)
    assert scene["count"] == 2000
    assert scene["primary"] == "earth"
    assert (scene["pilot"], scene["target"]) == ("SC-01", "SC-02")
    assert scene["coverage_s"] == scenes[0]["coverage_s"] == 86400.
    assert scene["rail"] == scenes[0]["rail"] and scene["sha256"] == scenes[0]["sha256"]
    assert [(row["primary"], row["count"]) for row in scene["regions"]] == [
        ("earth", 500), ("moon", 500), ("venus", 500), ("mars", 500)]
    assert scene["pair"]["separation_m"] == 200.
    assert scene["pair"]["tilt_deg"] == 0.
    assert len(scene["altitudes_km"]) == 2000


def test_stress_orbits_are_repeatable_and_region_ids_are_contiguous():
    scene = stress()
    first = list(_orbits(scene))
    second = list(_orbits(scene))
    assert first == second
    assert [row[0] for row in first] == [f"SC-{i:02}" for i in range(1, 2001)]
    assert first[2:] != list(_orbits({**scene, "seed": 100}))[2:]
    # Every non-pair shell has a distinct radius inside its region. This keeps
    # identical phase draws from being an immediate collision candidate.
    for start, region in zip((0, 500, 1000, 1500), scene["regions"]):
        region_rows = first[start:start+region["count"]]
        assert all(row[6] == region["primary"] for row in region_rows)
        values = [row[2] for row in region_rows if row[-1] is None]
        assert np.min(np.diff(sorted(values))) >= 2.
        assert min(values) >= region["altitude_range_km"][0]
        assert max(values) <= region["altitude_range_km"][1]
    assert first[0][2] == first[1][2] == scene["pair"]["altitude_km"]


def test_stress_deploys_local_states_for_each_primary():
    scene = stress()
    with closing(RailTable(level_file(scene["rail"]), verify_all=True)) as table:
        bodies, ships, attitudes = deploy(scene, table)
        rail = table.sample_array(0.)
        assert table.bodies[bodies["moon"]["index"]]["spice_target"] == "301"
        assert table.bodies[bodies["mars"]["index"]]["spice_target"] == "4"
    assert len(ships) == 2000
    assert len(attitudes) == 2000
    assert sum(body["ship"] for body in bodies.values()) == 2000
    assert [ship["tags"]["primary"] for ship in ships[::500]] == ["earth", "moon", "venus", "mars"]
    assert ships[0]["relative_to"] == "SC-02"
    assert all("relative_to" not in ship for ship in ships[1:])
    assert all(ship["tags"]["maneuver_dry_mass_kg"] > 0 and ship["tags"]["maneuver_fuel_mass_kg"] > 0
               for ship in ships)
    assert [key for key, body in bodies.items() if body["port"]] == ["SC-01", "SC-02"]
    assert [ship["source_index"] for ship in ships] == list(range(len(rail), len(rail)+2000))
    states = np.stack([ship["state"] for ship in ships])
    assert states.shape == (2000, 6) and np.isfinite(states).all()
    assert np.linalg.norm(states[0, :3]) == pytest.approx(200., abs=1.e-7)
    states[0] += states[1]
    earth = rail[bodies["earth"]["index"]]
    for group, region in enumerate(scene["regions"]):
        primary = region["primary"]
        center = bodies[primary]
        block = slice(group*500, (group+1)*500)
        assert all(bodies[ship["body_id"]]["primary"] == ship["tags"]["primary"] == primary
                   for ship in ships[block])
        delta = states[block] - (rail[center["index"]] - earth)
        expected_r = center["radius"] + np.array(scene["altitudes_km"][block])*1000
        expected_v = np.sqrt(center["mu"]/expected_r)
        # The most distant region is represented in the Earth tangent frame.
        np.testing.assert_allclose(np.linalg.norm(delta[:, :3], axis=1), expected_r, atol=1.e-4, rtol=0.)
        np.testing.assert_allclose(np.linalg.norm(delta[:, 3:], axis=1), expected_v, atol=1.e-10, rtol=0.)
        radial_v = np.sum(delta[:, :3]*delta[:, 3:], axis=1)/expected_r
        np.testing.assert_allclose(radial_v, 0., rtol=0., atol=2.e-7)


def test_reject_split_pair_or_inconsistent_regional_counts():
    scene = stress()
    scene["pair"]["indices"] = [1, 501]
    with pytest.raises(ValueError, match="docking ships"):
        list(_orbits(scene))
    scene = stress()
    scene["regions"][-1]["count"] -= 1
    with pytest.raises(ValueError, match="do not cover"):
        list(_orbits(scene))


def _write(path, obj):
    path.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")


def _index(directory, *names):
    directory.mkdir(exist_ok=True, parents=True)
    _write(directory/"index.json", {"schema": "the_orbit_game.flight-levels.v1", "scenes": names})


def test_personal_levels_append_in_declared_order_and_copy_bases(tmp_path, monkeypatch):
    data = tmp_path/"个人 部署"
    folder = data/"levels"
    _index(folder, "飞行 2.json", "flotilla.json", "小队.json")
    _write(folder/"飞行 2.json", {"id": "venus", "extends": "小队.json", "title": "金星双船",
                               "primary": "venus", "reference": "SC-01", "focus": "venus",
                               "count": 2, "pilot": "SC-02", "target": "SC-01"})
    _write(folder/"flotilla.json", {"id": "many", "extends": "solar.json", "count": 10000, "fleet": False})
    _write(folder/"小队.json", {"id": "small", "extends": "jupiter.json", "count": 128, "fleet": True,
                             "goals": ["返回轨道"]})
    monkeypatch.setenv("THE_ORBIT_GAME_DATA_ROOT", str(data))
    builtin = scene_index()
    assert len(builtin) == len(json.loads(level_file("index.json").read_text(encoding="utf-8"))["scenes"])
    errors = []
    scenes = scene_index(data_root=data, on_error=errors.append)
    assert not errors and scenes[:len(builtin)] == builtin
    assert [level["id"] for level in scenes[len(builtin):]] == ["venus", "many", "small"]
    venus, many, small = scenes[len(builtin):]
    assert [s["fleet"] for s in (venus, many, small)] == [False, True, False]
    assert small["primary"] == "jupiter_barycenter"
    assert len(many["altitudes_km"]) == 10000
    assert venus["goals"] == ["返回轨道"] and "extends" not in venus
    with closing(RailTable(level_file(venus["rail"]), verify_all=True)) as table:
        bodies, ships, _ = deploy(venus, table)
    assert len(ships) == 2 and bodies["SC-01"]["primary"] == "venus"
    venus["pair"]["names"][0] = "变更"
    assert all(scene["pair"]["names"][0] == "隼" for scene in (small, many, scenes[0], scenes[2]))
    venus["goals"].clear()
    assert small["goals"] == ["返回轨道"]


def test_invalid_personal_documents_leave_other_levels_visible(tmp_path):
    folder = tmp_path/"levels"
    _index(folder, "solar.json", "SOLAR.json", "reused.json", "outside.json", "missing.json", "cycle.json",
           "child.json", "loop.json", "foreign.json", "broken.json", "keys.json", "../bad.json",
           r"child\bad.json", "C:drive.json", "notes.txt", "valid.json", "valid.json")
    _write(folder/"solar.json", {"id": "hijacked"})
    _write(folder/"reused.json", {"id": "solar", "extends": "solar.json"})
    _write(folder/"outside.json", {"id": "outer", "extends": "hidden.json"})
    _write(folder/"hidden.json", {"id": "hidden", "extends": "solar.json"})
    _write(folder/"cycle.json", {"id": "parent", "extends": "child.json"})
    _write(folder/"child.json", {"id": "child", "extends": "cycle.json"})
    _write(folder/"loop.json", {"id": "loop", "extends": "loop.json"})
    _write(folder/"foreign.json", {"id": "foreign", "extends": "../solar.json"})
    (folder/"broken.json").write_text("{", encoding="utf-8")
    (folder/"keys.json").write_text('{"id":"a","id":"b","extends":"solar.json"}', encoding="utf-8")
    _write(folder/"valid.json", {"id": "valid", "extends": "solar.json"})
    errors = []
    builtins = scene_index()
    scenes = scene_index(data_root=tmp_path, on_error=errors.append)
    assert scenes[:-1] == builtins and scenes[-1]["id"] == "valid"
    assert len(errors) == 16
    assert any("cycle.json" in e and "cyclic" in e for e in errors)
    assert any("keys.json" in e and "Duplicate JSON" in e for e in errors)
    assert any("valid.json" in e and "duplicate" in e for e in errors)


def test_explicit_null_removes_inherited_modes_before_validation(tmp_path):
    folder = tmp_path/"levels"
    _index(folder, "free.json", "solo.json")
    _write(folder/"free.json", {"id": "free", "extends": "stress.json", "benchmark": None})
    _write(folder/"solo.json", {"id": "solo", "extends": "free.json", "count": 1,
                                "regions": None, "pair": None, "target": "", "altitude_range_km": [400, 500]})
    errors = []
    original, free, solo = scene_index(data_root=tmp_path, on_error=errors.append)[-3:]
    assert not errors and "benchmark" in original
    assert free["fleet"] and "benchmark" not in free and "pair" in free and "regions" in free
    assert not solo["fleet"] and not {"benchmark", "regions", "pair"}.intersection(solo)
    with closing(RailTable(level_file(solo["rail"]), verify_all=True)) as table:
        bodies, ships, _ = deploy(solo, table)
    assert len(ships) == 1 and bodies["SC-01"]["port"] is None


def test_bad_personal_fields_are_rejected_without_falling_back_to_base_values(tmp_path):
    folder = tmp_path/"levels"
    overrides = [
        {"id": "live"}, {"id": ".."}, {"id": "."}, {"id": "folder/name"}, {"id": ""},
        {"count": True}, {"count": 10001}, {"count": 0}, {"seed": False}, {"source": "other"},
        {"capture": {"offset_m": .01}}, {"reference": "absent"}, {"primary": "absent"},
        {"pilot": "earth"}, {"target": "SC-101"}, {"pilot": "SC-01", "target": "SC-01"},
        {"focus": "SC-999"}, {"pair": {"indices": [2, 1]}}, {"pair": {"indices": [True, 2]}},
        {"regions": [{"primary": "mars", "count": 100, "altitude_range_km": [500, 300]}]},
        {"regions": []}, {"inclination_range_deg": [0, 181]}, {"altitude_range_km": [-100, 10]},
        {"rail": "../local.trk"}, {"rail": "personal.trk"}, {"sha256": "0"*64},
        {"coverage_s": 86401}, {"benchmark": True}, {"source": "tutorial", "practice": None},
    ]
    _index(folder, *(f"{i}.json" for i in range(len(overrides))))
    for i, bad in enumerate(overrides):
        _write(folder/f"{i}.json", {"id": f"bad{i}", "extends": "solar.json", **bad})
    errors = []
    assert scene_index(data_root=tmp_path, on_error=errors.append) == scene_index()
    assert len(errors) == len(overrides)


def test_missing_corrupt_or_linked_personal_index_is_isolated(tmp_path):
    builtins = scene_index()
    errors = []

    def read():
        return scene_index(data_root=tmp_path, on_error=errors.append)

    folder = tmp_path/"levels"
    assert read() == builtins and not errors and not folder.exists()
    folder.mkdir()
    (folder/"index.json").write_bytes(b"\xff")
    assert read() == builtins and len(errors) == 1
    _index(folder, "linked.json")
    _write(tmp_path/"outside.json", {"id": "outside", "extends": "solar.json"})
    (folder/"linked.json").symlink_to(tmp_path/"outside.json")
    assert read() == builtins and len(errors) == 2
    other = tmp_path/"other"
    other.mkdir()
    (other/"levels").symlink_to(folder, target_is_directory=True)
    assert scene_index(data_root=other, on_error=errors.append) == builtins and len(errors) == 3


def test_bundled_catalog_is_strict_and_uses_its_own_order(tmp_path, monkeypatch):
    solar = json.loads(level_file("solar.json").read_text(encoding="utf-8"))
    monkeypatch.setattr("the_orbit_game.game.flight_levels.level_file", lambda name: tmp_path/name)
    _write(tmp_path/"solar.json", solar)
    _write(tmp_path/"first.json", {"id": "first", "extends": "solar.json", "count": 129})
    _index(tmp_path, "first.json", "solar.json")
    assert [(s["id"], s["fleet"]) for s in scene_index()] == [("first", True), ("solar", False)]
    for files in (("first.json",), ("solar.json", "solar.json"), ("../solar.json",)):
        _index(tmp_path, *files)
        with pytest.raises(ValueError):
            scene_index()
    _index(tmp_path, "first.json", "solar.json")
    del solar["title"]
    _write(tmp_path/"solar.json", solar)
    with pytest.raises(ValueError, match="title"):
        scene_index()
