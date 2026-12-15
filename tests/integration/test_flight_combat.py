"""Ship types own the stats, levels own the defaults and sessions own current HP."""

import asyncio
from contextlib import contextmanager
from copy import deepcopy
import json

import numpy as np
import pytest

from the_orbit_game.game.flight_combat import AttackTarget, TURRET_LASERS
from the_orbit_game.game.flight_levels import scene_index
from the_orbit_game.game.flight_session import FlightSession, wire
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.runtime.paths import runtime_paths
from the_orbit_game.ship_feedback import Condition
from tests.integration.test_flight_benchmark import command, session_at


def test_range_defaults_and_duel_in_a_real_session(tmp_path):
    with session_at(tmp_path, "laser") as session:
        init = json.loads(wire(session.catalogue()))
        scene = init["scene"]
        ships = scene["combat"]["ships"]
        player, dummy = scene["pilot"], "SC-02"
        assert not scene["target"]
        assert all(row.keys() == {"default_target"} for row in ships.values())
        types = {b["body_id"]: b["tags"]["ship_type"] for b in init["bodies"] if b["tags"]["dynamic"]}
        assert types == {player: "laser-falcon", dummy: "laser-target"}
        for key, hp, threshold, strength in [(player, 60, 6, 24), (dummy, 120, 2, 16)]:
            spec = init["ship_types"][types[key]]
            assert spec["combat"]["parts"]["hull"] == {"max_hp": hp, "threshold": threshold}
            assert "laser" not in spec["combat"]
            assert spec["extensions"][TURRET_LASERS] == {
                "version": 1, "half_distance_m": 1000,
                "turrets": {"part.turret": {"enabled": True, "strength": strength}}}
        assert ships[player]["default_target"] == {"body_id": dummy, "part_id": "hull"}
        assert ships[dummy]["default_target"] == {"body_id": player, "part_id": "hull"}
        command(session, "flight.roles", pilot=player, target_id="earth")
        world = session.world
        distance = world.proximity(player, dummy)["distance_m"]
        assert distance == pytest.approx(1000)
        rows = world.state_rows().copy()
        frame = world.frame
        initial = command(session, "flight.feedback", body_id=dummy)["feedback"]
        states = {p["part_id"]: (p["status"], p["integrity"]) for p in initial["parts"]}
        assert states.pop("hull") == ("intact", 1.)
        assert states.pop("part.turret") == ("intact", 1.)
        assert "port.bow" in states and set(states.values()) == {("unknown", None)}
        cursor = dict(after=initial["sequence"], catalog_revision=initial["catalog_revision"])
        for source, expected in ((player, 10), (dummy, 2)):
            hit = session.combat.hit(source, distance_m=distance, duration_s=1)
            assert hit.damage == pytest.approx(expected)
        change = command(session, "flight.feedback", body_id=dummy, **cursor)["feedback"]
        assert change["mode"] == "delta" and len(change["changes"]) == 1
        assert change["changes"][0]["condition"] == dict(
            part_id="hull", status="damaged", integrity=pytest.approx(110/120))
        assert session.feedback.capture(player).conditions[0].integrity == pytest.approx(58/60)
        assert session.combat.hit(dummy, distance_m=2000, duration_s=30).damage == 0
        assert session.feedback.capture(player).sequence == 3
        last = session.combat.hit(player, distance_m=distance, duration_s=20)
        assert last.went_offline and last.damage == pytest.approx(110)
        again = session.combat.hit(player, distance_m=distance, duration_s=1)
        assert not again.went_offline and again.damage == 0
        final = session.feedback.capture(dummy)
        assert final.conditions == (Condition("hull", "offline", 0.), Condition("part.turret", "intact", 1.))
        assert final.sequence == 4
        assert session.target == "earth" and world.frame == frame and not world.events
        np.testing.assert_array_equal(world.state_rows(), rows)
        assert session.catalogue()["scene"] == scene
        assert json.loads(wire(session.catalogue()))["ship_types"] == init["ship_types"]
    with session_at(tmp_path, "laser") as new:
        assert new.feedback.capture(dummy).conditions[0] == Condition("hull", "intact", 1.)


@contextmanager
def personal_duel(path, *, turrets=None, legacy=None):
    """Load a pair of actual v2 packages via the normal personal level catalog."""
    folder = path / "levels"
    folder.mkdir()
    ships = runtime_paths().app_root / "resources" / "ships"
    for key in ("source", "target"):
        doc = json.loads((ships / "ferry-twin" / "ship.json").read_text())
        doc["id"] = key
        doc.pop("visual")
        if key == "source":
            doc["components"] = {k: {"name": k} for k in ("a", "b", "off", "unused")}
            doc["combat"] = {"parts": {"hull": {"max_hp": 60, "threshold": 6},
                                      "part.a": {"max_hp": 4, "threshold": 1}}}
            if legacy is not None:
                doc["combat"]["laser"] = legacy
            if turrets is not None:
                doc["extensions"] = {TURRET_LASERS: {"version": 1, "half_distance_m": 100, "turrets": turrets}}
        else:
            doc["combat"] = {"parts": {"hull": {"max_hp": 20, "threshold": 5},
                                      "tank.aft": {"max_hp": 10, "threshold": 1}}}
        package = path / "ships" / key
        package.mkdir(parents=True)
        (package / "ship.json").write_text(json.dumps(doc))
    (folder / "index.json").write_text(json.dumps(dict(schema="the_orbit_game.flight-levels.v1", scenes=["duel.json"])))
    (folder / "duel.json").write_text(json.dumps(dict(id="duel", extends="laser.json", pair=None,
        ship_type="personal:source", ship_types={"SC-02": "personal:target"})))
    levels = scene_index(data_root=path)
    session = FlightSession(FlightWorld("duel", scenes=levels, data_root=path), path)
    try:
        yield session
    finally:
        asyncio.run(session.close())


def test_explicit_target_is_local_and_failed_report_does_not_spend_hp(tmp_path, monkeypatch):
    with personal_duel(tmp_path, turrets={"part.a": {"enabled": True, "strength": 10}}) as session:
        source, target = "SC-01", "SC-02"
        config = session.world.scene["combat"]
        original = deepcopy(config)
        combat = session.combat
        args = dict(distance_m=100, duration_s=1)
        for key, part in [(source, "hull"), ("earth", "hull"), (target, "tank.fore")]:
            with pytest.raises(ValueError, match="target"):
                combat.hit(source, target=AttackTarget(key, part), **args)
        with pytest.raises(ValueError, match="laser"):
            combat.hit(target, **args)

        def reject(sample, changes):
            raise ValueError("Stale ship feedback")

        override = AttackTarget(target, "tank.aft")
        with monkeypatch.context() as patch:
            patch.setattr(session.feedback, "report_conditions", reject)
            with pytest.raises(ValueError, match="Stale"):
                combat.hit(source, target=override, **args)
        assert combat.hit(source, target=override, **args).after.hp == 6
        assert combat.hit(source, **args).after.hp == 20
        assert config == original
        sample = session.feedback.capture(target)
        assert sample.conditions == (Condition("hull", "intact", 1.), Condition("tank.aft", "damaged", .6))
        session.feedback.report_conditions(sample, (Condition("tank.aft", "offline", 0),))
        with pytest.raises(ValueError, match="outside combat"):
            combat.hit(source, target=override, **args)


def test_two_turrets_are_separate_and_never_add_the_legacy_total(tmp_path):
    turrets = {"part.a": dict(enabled=True, strength=10), "part.b": dict(enabled=True, strength=16),
               "part.off": dict(enabled=False, strength=100)}
    with personal_duel(tmp_path, turrets=turrets, legacy=dict(strength=99, half_distance_m=500)) as session:
        combat = session.combat
        source = "SC-01"
        args = dict(distance_m=100, duration_s=1)
        assert combat.available_turrets(source) == ("part.a", "part.b")
        with pytest.raises(ValueError, match="turret_id"):
            combat.hit(source, **args)
        for key in ("part.off", "part.unused", "hull", "part.unknown"):
            with pytest.raises(ValueError, match="Unavailable"):
                combat.hit(source, turret_id=key, **args)
        first = combat.hit(source, turret_id="part.a", **args)
        second = combat.hit(source, turret_id="part.b", **args)
        assert (first.density, first.damage) == (5, 0)
        assert (second.density, second.damage, second.after.hp) == (8, 3, 17)
        initial = session.feedback.capture(source)
        session.feedback.report_conditions(initial, (Condition("part.b", "offline", 0.),))
        assert combat.available_turrets(source) == ("part.a",)


@pytest.mark.parametrize("turrets", [None, {}, {"part.a": {"enabled": False, "strength": 10}}])
def test_legacy_total_cannot_create_a_turret(tmp_path, turrets):
    with personal_duel(tmp_path, turrets=turrets, legacy=dict(strength=24, half_distance_m=100)) as session:
        assert session.combat.available_turrets("SC-01") == ()
        with pytest.raises(ValueError, match="No laser"):
            session.combat.hit("SC-01", distance_m=100, duration_s=1)
        assert session.feedback.capture("SC-02").sequence == 2


def test_shared_type_has_per_ship_hp_and_optional_explicit_selection(tmp_path):
    scene = next(s for s in scene_index() if s["id"] == "laser")
    scene["ship_types"] = {}
    scene["combat"]["ships"]["SC-01"] = {}
    session = FlightSession(FlightWorld("laser", scenes=[scene]), tmp_path)
    try:
        a, b = "SC-01", "SC-02"
        assert session.world.bodies[a]["hardware"] is session.world.bodies[b]["hardware"]
        with pytest.raises(ValueError, match="No attack target"):
            session.combat.hit(a, distance_m=0, duration_s=1)
        hit = session.combat.hit(a, target=AttackTarget(b, "hull"), distance_m=1000, duration_s=1)
        assert hit.after.hp == 54 and session.feedback.capture(b).conditions[0].integrity == .9
        assert session.feedback.capture(a).conditions[0].integrity == 1.
        assert session.combat.hit(b, distance_m=0, duration_s=1).before.hp == 60
        disabled = session.combat.hit(a, target=AttackTarget(b, "part.turret"), distance_m=0, duration_s=2)
        assert disabled.went_offline and session.combat.available_turrets(b) == ()
        assert session.combat.available_turrets(a) == ("part.turret",)
        with pytest.raises(ValueError, match="No laser"):
            session.combat.hit(b, distance_m=0, duration_s=1)
    finally:
        asyncio.run(session.close())


def test_level_validation_rejects_bad_references_and_honors_inheritance(tmp_path):
    directory = tmp_path / "levels"
    directory.mkdir()
    laser = next(s for s in scene_index() if s["id"] == "laser")
    valid = laser["combat"]
    ship = valid["ships"]["SC-01"]
    cases = {
        "self": dict(default_target=dict(body_id="SC-01", part_id="hull")),
        "other": dict(default_target=dict(body_id="earth", part_id="hull")),
        "missing": dict(default_target=dict(body_id="SC-02", part_id="port.bow")),
        "override": dict(parts={"hull": dict(max_hp=100, threshold=1)}),
        "laser_override": dict(laser=dict(strength=1, half_distance_m=100)),
        "typo": dict(default_targt={}),
    }
    levels = {name: {"combat": {"ships": {**valid["ships"], "SC-01": {**ship, **change}}}}
              for name, change in cases.items()}
    levels["extra"] = {"combat": {"ships": {**valid["ships"], "SC-03": ship}}}
    levels["absent"] = {"pair": None, "ship_type": "ferry"}
    levels["inherit"] = {}
    levels["disable"] = {"combat": None}
    for name, fields in levels.items():
        doc = {"id": name, "extends": "laser.json", **fields}
        (directory / f"{name}.json").write_text(json.dumps(doc), encoding="utf-8")
    index = dict(schema="the_orbit_game.flight-levels.v1", scenes=[f"{name}.json" for name in levels])
    (directory / "index.json").write_text(json.dumps(index), encoding="utf-8")
    errors = []
    builtins = scene_index()
    added = scene_index(data_root=tmp_path, on_error=errors.append)[len(builtins):]
    assert len(errors) == len(levels) - 2
    assert [scene["id"] for scene in added] == ["inherit", "disable"]
    assert added[0]["combat"] == valid and "combat" not in added[1]
