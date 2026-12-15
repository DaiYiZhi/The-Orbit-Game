"""Per-type JSON hardware keeps the seeded Rail deployment independent."""
from contextlib import closing
import json
import math
import shutil

import numpy as np
import pytest

from the_orbit_game.game.flight_levels import _ship_hardware, deploy, level_file, scene_index
from the_orbit_game.game.flight_performance import performance
from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.streams.rail_table import RailTable


def _write(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")


@pytest.fixture
def ships(tmp_path, monkeypatch):
    paths = runtime_paths()
    original = paths.app_root / "resources/ships"
    app = tmp_path / "试飞 实例"
    directory = app / "resources/ships"
    shutil.copytree(original, directory)
    source = paths.app_root / "godot"
    if not source.is_dir():
        source = paths.app_root / "src/frontend/godot"
    (app/"godot/art/ships").mkdir(parents=True)
    for mesh in ("art/ships/utility.tres", "art/ships/courier.tres"):
        (app/"godot"/mesh).write_bytes((source/mesh).read_bytes())
    monkeypatch.setenv("THE_ORBIT_GAME_APP_ROOT", str(app))
    monkeypatch.setenv("THE_ORBIT_GAME_EXAMPLES_ROOT", str(paths.examples_root))
    return directory


def test_default_file_matches_legacy_fallback_and_rejects_malformed_replacement(ships):
    path = ships / "flight.json"
    standalone = _ship_hardware("flight")
    flat = json.loads((ships/"flight/ship.json").read_text())
    del flat["visual"]
    _write(path, flat)
    (ships/"flight").rename(ships/"original")
    assert _ship_hardware("flight") == standalone
    assert standalone == json.loads(path.read_text(encoding="utf-8"))
    path.unlink()
    assert _ship_hardware("flight") == standalone
    path.write_text('{"radius_m":1,"radius_m":2}', encoding="utf-8")
    with pytest.raises(ValueError, match="Duplicate JSON field"):
        _ship_hardware("flight")


def test_per_ship_selection_does_not_alias_hardware_or_change_orbits(ships, tmp_path):
    default = _ship_hardware("flight")
    custom = dict(default, dry_mass_kg=5500., fuel_mass_kg=3100., isp_s=750., thrust_n=27000.,
                  turn_deg_s=8., turn_delay_s=1.25, gimbal_deg=12., gimbal_rate_deg_s=4.,
                  torque_nm=100., dry_inertia_kg_m2=1500., fuel_inertia_m2=0.,
                  radius_m=6., docking_radius_m=12., port=dict(default["port"], position_m=[0., 0., -13.]))
    _write(ships / "试验 船.json", custom)
    levels = tmp_path / "levels"
    levels.mkdir()
    _write(levels / "index.json", dict(schema="the_orbit_game.flight-levels.v1", scenes=["mix.json"]))
    _write(levels / "mix.json", dict(id="mix", extends="solar.json", count=4, ship_type="试验 船",
                                    ship_types={"SC-02": "flight"}))
    scenes = scene_index(data_root=tmp_path)
    scene = scenes[-1]
    assert scene["id"] == "mix"
    with closing(RailTable(level_file(scene["rail"]), verify_all=True)) as table:
        bodies, spacecraft, poses = deploy(scene, table)
        _, originals, _ = deploy(dict(scenes[0], count=4), table)
    assert len(spacecraft) == len(poses) == 4
    for ship, original in zip(spacecraft, originals, strict=True):
        key = ship["body_id"]
        specs = default if key == "SC-02" else custom
        np.testing.assert_array_equal(ship["state"], original["state"])
        body = bodies[key]
        assert body["ship_type"] == ("flight" if key == "SC-02" else "试验 船")
        assert body["hardware"] == specs
        assert body["thrust_n"] == specs["thrust_n"] and body["isp_s"] == specs["isp_s"]
        assert poses[key].rate == pytest.approx(math.radians(specs["turn_deg_s"]))
        assert ship["tags"]["maneuver_dry_mass_kg"] == specs["dry_mass_kg"]
        assert ship["tags"]["maneuver_fuel_mass_kg"] == specs["fuel_mass_kg"]
        assert body["radius"] == specs["docking_radius_m" if body["port"] else "radius_m"]
    assert bodies["SC-01"]["extent"] == 13. and bodies["SC-02"]["extent"] == 14.8
    bodies["SC-01"]["hardware"]["port"]["position_m"][2] = -99.
    assert bodies["SC-03"]["hardware"] == custom == _ship_hardware("试验 船")


def test_untrusted_level_references_are_rejected_during_menu_resolution(ships, tmp_path):
    data = tmp_path/"data"
    levels = data/"levels"
    levels.mkdir(parents=True)
    configs = [dict(ship_type="../escape"), dict(ship_type=r"..\escape"), dict(ship_type="missing"),
               dict(ship_type="linked"), dict(ship_types={"SC-101": "flight"}),
               dict(ship_types={"SC-02": {"thrust_n": 1234.}}), dict(ship_types=["flight"])]
    _write(ships.parent/"escape.json", _ship_hardware("flight"))
    (ships/"linked.json").symlink_to(ships.parent/"escape.json")
    files = [f"bad-{i}.json" for i in range(len(configs))]
    _write(levels/"index.json", dict(schema="the_orbit_game.flight-levels.v1", scenes=files))
    for name, cfg in zip(files, configs, strict=True):
        _write(levels/name, dict(id=name[:-5], extends="solar.json", **cfg))
    errors = []
    assert scene_index(data_root=data, on_error=errors.append) == scene_index()
    assert len(errors) == len(files)


def test_deploy_validates_hardware_again_and_requires_port_only_for_pair(ships):
    scene = dict(scene_index()[0], count=3, ship_types={"SC-03": "test"})
    plain = _ship_hardware("flight")
    del plain["port"], plain["docking_radius_m"]
    _write(ships/"test.json", plain)
    with closing(RailTable(level_file(scene["rail"]), verify_all=True)) as table:
        bodies, _, _ = deploy(scene, table)
        assert bodies["SC-03"]["port"] is None
        with pytest.raises(ValueError, match="requires a port"):
            deploy(dict(scene, ship_types={"SC-01": "test"}), table)
        _write(ships/"test.json", dict(plain, thrust_n=-1.))
        with pytest.raises(ValueError, match="thrust_n"):
            deploy(scene, table)


@pytest.mark.parametrize("override", [
    dict(dry_mass_kg=0), dict(fuel_mass_kg=-1), dict(isp_s=False), dict(radius_m=math.nan),
    dict(turn_deg_s=-1.), dict(turn_delay_s=-.1), dict(gimbal_deg=90., gimbal_rate_deg_s=5.),
    dict(gimbal_deg=-.01), dict(gimbal_deg=1.), dict(gimbal_deg=2., gimbal_rate_deg_s=0.),
    dict(torque_nm=2.), dict(dry_inertia_kg_m2=100., fuel_inertia_m2=0.),
    dict(torque_nm=0., dry_inertia_kg_m2=1., fuel_inertia_m2=0.),
    dict(torque_nm=1., dry_inertia_kg_m2=0., fuel_inertia_m2=1.),
    dict(torque_nm=1., dry_inertia_kg_m2=1., fuel_inertia_m2=-1.),
    dict(torque_nm=1., dry_inertia_kg_m2=1., fuel_inertia_m2=1.e308),
    dict(thrust_n=1.e308, dry_mass_kg=.01), dict(isp_s=1.e308),
    dict(torque_nm=1.e308, dry_inertia_kg_m2=.01, fuel_inertia_m2=1.),
])
def test_hardware_rejects_bad_physical_inputs(ships, override):
    _write(ships/"invalid.json", dict(_ship_hardware("flight"), **override))
    with pytest.raises(ValueError):
        _ship_hardware("invalid")


def test_ferry_endpoints_and_feed_order(ships):
    single = _ship_hardware("ferry")
    twin = _ship_hardware("ferry-twin")
    path = ships/"ferry-twin/ship.json"
    reverse = json.loads(path.read_text(encoding="utf-8"))
    reverse["systems"]["drive"]["feed_order"].reverse()
    _write(path, reverse)
    aft = _ship_hardware("ferry-twin")
    for hw, fuel, z, inertia, duration in [
            (single, 8000., 1., 120000., 6.140), (single, 4000., .5, 106000., 5.775),
            (twin, 8000., 1., 192000., 7.767), (twin, 4000., 2., 160000., 7.090),
            (aft, 4000., -1., 88000., 5.304), (aft, 0., -1., 80000., 5.094)]:
        result = performance(hw, 4000., fuel)
        assert result["com_body_m"] == pytest.approx([0., 0., z])
        assert result["inertia_body_kg_m2"][0][0] == pytest.approx(inertia)
        assert result["pitch_90_s"] == pytest.approx(duration, abs=.00051)
        assert result["max_angular_acceleration_rad_s2"][0] == pytest.approx(20000./inertia)
        assert result["max_acceleration_m_s2"] == (120000./(4000.+fuel) if fuel else 0.)
        assert sum(result["tank_mass_kg"].values()) == fuel
    for fuel in (0., .125, 3999.9999, 4000., 4000.0001, 7999., 8000.):
        for hw in (twin, aft):
            profile = hw["profile"]
            m = profile.balances(fuel)
            assert sum(m.values()) == pytest.approx(fuel)
            z = (-4000.-m["fore"]+5.*m["aft"])/(4000.+fuel)
            assert profile.center(fuel)[2] == pytest.approx(z)
            expected = 80000. + 2.*fuel + (4000.+m["fore"])*(z+1.)**2 + m["aft"]*(z-5.)**2
            assert profile.at(fuel)[1][0] == pytest.approx(expected)


@pytest.mark.parametrize("key,value", [
    ("schema", "unknown"), ("id", "other"), ("name", "  "), ("visual.scale", False),
    ("visual.model_path", "res://art/ships/../utility.tres"),
    ("visual.model_path", "res://art/ships/missing.tres"), ("visual.rotation_xyzw", [1,1,1,1]),
    ("systems.drive.kind", "unknown"), ("systems.drive.feed_order", ["fore","fore"]),
    ("systems.drive.feed_order", ["aft"]), ("systems.control.max_torque_nm", [5,0,5]),
    ("mass.tanks.fore.initial_kg", 4001), ("mass.tanks.aft.center_m", [0,0,50]),
    ("mass.dry_inertia_kg_m2", [1,1,4]), ("mass.initial_com_m", [0,0,0]),
    ("hull.dimensions_m.width", -1), ("hull.collision.kind", "unknown"), ("extensions", {"raw":{}}),
])
def test_bad_v2_inputs_fail_at_load(ships, key, value):
    path = ships/"ferry-twin/ship.json"
    record = current = json.loads(path.read_text(encoding="utf-8"))
    *parents, name = key.split(".")
    for field in parents:
        current = current[field]
    current[name] = value
    _write(path, record)
    with pytest.raises(ValueError):
        _ship_hardware("ferry-twin")


def test_optional_hardware_and_missing_values(ships):
    path = ships/"ferry-twin/ship.json"
    record = json.loads(path.read_text(encoding="utf-8"))
    record.update(systems={}, extensions={"studio.lore":{"name":"例"}})
    del record["visual"]
    record["mass"]["tanks"] = {}
    _write(path, record)
    hw = _ship_hardware("ferry-twin")
    reading = performance(hw, 4000., 0.)
    assert reading["tank_mass_kg"] == {}
    assert reading["com_body_m"] == [0., 0., -1.]
    assert reading["pitch_90_s"] is reading["remaining_delta_v_m_s"] is None


def test_feedback_component_names_are_declarative_only(ships):
    path = ships/"ferry-twin/ship.json"
    record = json.loads(path.read_text(encoding="utf-8"))
    prior = _ship_hardware("ferry-twin")
    record["components"] = {"radiator": {"name":"散热板"}}
    _write(path, record)
    updated = _ship_hardware("ferry-twin")
    assert ("part.radiator","散热板") in updated["part_names"]
    assert performance(prior,4000.,3250.) == performance(updated,4000.,3250.)
    for invalid in ({"a/b":{"name":"散热板"}}, {"panel":{"name":" "}},
                    {"panel":{"name":"散热板","integrity":0}}, ["a"]):
        _write(path, dict(record, components=invalid))
        with pytest.raises(ValueError):
            _ship_hardware("ferry-twin")


def test_combat_profile_uses_real_part_ids_and_has_no_effect_on_flight(ships):
    path = ships / "ferry-twin/ship.json"
    doc = json.loads(path.read_text())
    before = _ship_hardware("ferry-twin")
    doc["components"] = {"left_panel": {"name": "左侧散热板"}}
    stats = dict(max_hp=50, threshold=2)
    doc["combat"] = {"parts": {key: stats for key in ("hull", "part.left_panel", "tank.aft", "system.drive")}}
    _write(path, doc)
    after = _ship_hardware("ferry-twin")
    assert after["combat"].to_dict() == doc["combat"] and after["combat"].turret_lasers is None
    assert performance(before, 4000., 3000.) == performance(after, 4000., 3000.)
    for bad in (None, {}, dict(parts={}), dict(parts={"part.missing": stats}),
                dict(parts={"hull": dict(stats, hp=2)}), dict(parts={"hull": dict(stats, max_hp=0)}),
                dict(parts={"hull": dict(stats, threshold=-1)}), dict(parts={"hull": stats}, default_target={}),
                dict(parts={"hull": stats}, laser=dict(strength=True, half_distance_m=10)),
                dict(parts={"hull": stats}, laser=dict(strength=2, half_distance_m=0))):
        _write(path, dict(doc, combat=bad))
        with pytest.raises(ValueError, match="combat"):
            _ship_hardware("ferry-twin")


def test_turret_extension_validates_full_component_ids_and_values(ships):
    path = ships / "laser-falcon/ship.json"
    doc = json.loads(path.read_text())
    ext = doc["extensions"]["orbit.turret_lasers"]
    assert _ship_hardware("laser-falcon")["combat"].turret_lasers.to_dict() == ext
    row = ext["turrets"]["part.turret"]
    errors = [dict(version=v) for v in (True, 2, 1.5)]
    errors += [dict(half_distance_m=v) for v in (0, -1, True, None)]
    errors += [dict(turrets={key: row}) for key in ("turret", "part.unknown", "hull", "system.drive")]
    errors += [dict(turrets={"part.turret": bad}) for bad in (
        {}, dict(row, enabled=1), dict(row, strength=-1), dict(row, strength=False),
        dict(row, half_distance_m=1), {"strength": 4}, {"enabled": True})]
    for change in errors:
        _write(path, dict(doc, extensions={"orbit.turret_lasers": {**ext, **change}}))
        with pytest.raises(ValueError, match="combat"):
            _ship_hardware("laser-falcon")
