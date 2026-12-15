"""Laser rules work with values alone, without the flight runtime or its clock."""

import ast
from dataclasses import FrozenInstanceError, replace
from pathlib import Path
import pickle
import sys

import pytest

from the_orbit_game import combat
from the_orbit_game.combat import Laser, PartHealth


def test_distance_threshold_and_simulation_seconds():
    laser = Laser(strength=32, half_distance_m=200)
    part = PartHealth.full(max_hp=40, threshold=8)
    assert [laser.density_at(d) for d in (0, 200, 400, 600)] == [32, 16, 8, 4]
    assert laser.density_at(100) == pytest.approx(32 / 2**.5)
    assert laser.density_at(1e300) == 0
    hit = laser.hit(part, distance_m=200, duration_s=1.25)
    assert hit.before == part and hit.density == 16
    assert hit.damage == 10 and hit.after.hp == 30 and hit.after.integrity == .75
    assert not hit.went_offline and part.integrity == 1
    assert pickle.loads(pickle.dumps(hit)) == hit
    with pytest.raises(FrozenInstanceError):
        hit.after.hp = 39
    for distance, seconds in [(400, 10), (401, 10000), (0, 0)]:
        blocked = laser.hit(part, distance_m=distance, duration_s=seconds)
        assert blocked.after == part and blocked.damage == 0 and not blocked.went_offline


def test_fractional_hits_capped_damage_and_one_offline_transition():
    laser = Laser(strength=2, half_distance_m=1)
    part = PartHealth.full(max_hp=1, threshold=0)
    for _ in range(9):
        part = laser.hit(part, distance_m=1, duration_s=.1).after
    assert part.hp == pytest.approx(.1)
    for duration in (.1, 50):
        last = laser.hit(part, distance_m=1, duration_s=duration)
        assert last.damage == part.hp and last.after.hp == 0 and last.went_offline
        again = laser.hit(last.after, distance_m=0, duration_s=1)
        assert again.damage == 0 and not again.went_offline and again.after.integrity == 0


def test_fixed_distance_is_independent_of_frame_rate():
    laser = Laser(strength=12, half_distance_m=500)
    start = PartHealth.full(max_hp=100, threshold=3)
    expected = laser.hit(start, distance_m=300, duration_s=5)
    for hz in (20, 60, 144):
        part = start
        for _ in range(5 * hz):
            part = laser.hit(part, distance_m=300, duration_s=1 / hz).after
        assert part.hp == pytest.approx(expected.after.hp, abs=1e-10)


@pytest.mark.parametrize("bad", [-1, True, "1", None, float("nan"), float("inf"), 10**400])
def test_invalid_stats_or_intervals_are_rejected(bad):
    laser = Laser(strength=0, half_distance_m=1)
    part = PartHealth.full(max_hp=1, threshold=0)
    for obj, fields in [(laser, ("strength", "half_distance_m")), (part, ("hp", "max_hp", "threshold"))]:
        for field in fields:
            with pytest.raises(ValueError):
                replace(obj, **{field: bad})
    with pytest.raises(ValueError):
        laser.hit(part, distance_m=bad, duration_s=0)
    with pytest.raises(ValueError):
        laser.hit(part, distance_m=0, duration_s=bad)
    with pytest.raises(ValueError):
        part.take_damage(bad)


def test_ranges_and_zero_strength():
    with pytest.raises(ValueError):
        Laser(strength=10, half_distance_m=0)
    with pytest.raises(ValueError):
        PartHealth.full(max_hp=0, threshold=0)
    with pytest.raises(ValueError):
        PartHealth(max_hp=1, threshold=0, hp=2)
    part = PartHealth.full(max_hp=10, threshold=0)
    assert Laser(strength=0, half_distance_m=1).hit(part, distance_m=0, duration_s=1).after == part
    assert part.take_damage(12).hp == 0


def test_combat_core_only_imports_siblings_and_standard_library():
    for path in Path(combat.__file__).parent.glob("*.py"):
        for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
            if isinstance(node, ast.ImportFrom):
                assert node.level == 1 or (node.level == 0 and node.module.split(".")[0] in sys.stdlib_module_names)
            elif isinstance(node, ast.Import):
                assert {alias.name.split(".")[0] for alias in node.names} <= sys.stdlib_module_names
