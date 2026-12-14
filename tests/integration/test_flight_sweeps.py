"""Check the flight shape sweep against isolated two-body Jolt queries."""

from contextlib import closing
from itertools import combinations
import math

import numpy as np
import pytest

from the_orbit_game.game.contacts import JoltContacts


TICK = 0.125


def between(jolt, radii, before, after, start, dt):
    keys = [(name, "hull") for name in radii]
    rows = np.array([(r, *before[k], *after[k]) for k, r in radii.items()], dtype="<f8")
    return jolt.shapes(keys, np.arange(1, len(keys) + 1, dtype="<u4"), rows, start, start + dt)


def cast(jolt, a, b, start, end):
    origin = (0, 0, 0)
    hits = between(jolt, {"a": a, "b": b}, {"a": start, "b": origin}, {"a": end, "b": origin}, 0., 1.)
    return (hits[0]["time_s"], hits[0]["touching"]) if hits else (-1., False)


def test_same_owner_does_not_collide():
    keys = [("ship", "hull"), ("ship", "port"), ("target", "hull")]
    rows = np.array([[1., 0., 0., 0., 0., 0., 0.]] * 3, dtype="<f8")
    with closing(JoltContacts()) as jolt:
        hits = jolt.shapes(keys, np.array([1, 1, 2], dtype="<u4"), rows, 0., 1.)
    assert [hit["bodies"] for hit in hits] == [["ship", "target"]] * 2


def test_noncontiguous_batch_matches_each_jolt_reply_and_drains_pipe():
    n = 128
    keys = [(f"s{i}", "hull") for i in range(n)]
    owners = np.arange(n, dtype="<u4")
    owners[1] = owners[0]
    intervals = [(i*2., i*2.+.5) for i in range(16)]
    rows = np.zeros((len(intervals), n, 7), dtype="<f8")
    rows[:, :, 0] = 1.
    rows[:, :, 1] = rows[:, :, 4] = np.arange(n)*10.
    rows[1::3, 2, 4] = 120.
    rows[2::3, :18, 1:7] = 0.  # Multiple reply reads, many simultaneous overlaps.
    with closing(JoltContacts()) as jolt:
        expected = [jolt.shapes(keys, owners, r, *ts) for r, ts in zip(rows, intervals)]
        assert not expected[0] and expected[1] and len(expected[2]) == 152
        with jolt.batch(keys, owners, intervals, rows) as replies:
            assert list(replies) == expected
        with jolt.batch(keys, owners, intervals, rows) as replies:
            assert next(replies) == [] and next(replies) == expected[1]
            # Early capture discards the rest. Next query must have a clean pipe.
        assert jolt.shapes(keys, owners, rows[1], *intervals[1]) == expected[1]
        with pytest.raises(ValueError), jolt.batch(keys, owners, intervals[::-1], rows):
            pytest.fail("accepted out-of-order batch")
        rows[1, 0, 0] += .1
        with pytest.raises(ValueError), jolt.batch(keys, owners, intervals, rows):
            pytest.fail("accepted a changing radius")


def test_batch_rejects_corrupt_suffix_even_after_early_exit(monkeypatch):
    import struct
    intervals = [(0., 1.), (1., 2.), (2., 3.)]
    keys = [("a", "hull"), ("b", "hull")]
    owners = np.array([1, 2], dtype="<u4")
    rows = np.ones((3, 2, 7), dtype="<f8")
    with closing(JoltContacts()) as jolt:
        # The first two valid hits allow delivery of interval zero. The
        # out-of-range index is seen only when draining the unused suffix.
        records = iter(struct.pack("<IIdI", 0, 1, .5, frame << 1) for frame in (0, 1, 3))
        monkeypatch.setattr(jolt, "_write", lambda _: None)
        monkeypatch.setattr(jolt, "_read_exact", lambda _: np.array(intervals, dtype="<f8").tobytes())
        monkeypatch.setattr(jolt, "_read", lambda _: next(records))
        with pytest.raises(RuntimeError, match="Invalid Jolt Flight contact"):
            with jolt.batch(keys, owners, intervals, rows) as replies:
                assert next(replies)[0]["time_s"] == .5
        assert jolt.process.poll() is not None


def test_swept_contact_with_disjoint_endpoints():
    with closing(JoltContacts()) as jolt:
        hit, overlap = cast(jolt, 5.5, 5.5, (-30, 5, 0), (30, 5, 0))
        assert hit == pytest.approx((30 - math.sqrt(11**2 - 5**2)) / 60, abs=0.001)
        assert not overlap
        assert cast(jolt, 5.5, 5.5, (-30, 8, 8), (30, 8, 8)) == (-1, False)
        assert cast(jolt, 5.5, 5.5, (0, 5, 0), (0, 5, 0)) == (0, True)
        radii = {"one": 5.5, "two": 5.5}
        before = {"one": (-30, 5, 0), "two": (0, 0, 0)}
        after = {"one": (30, 5, 0), "two": (0, 0, 0)}
        event, = between(jolt, radii, before, after, 10, 0.125)
        assert tuple(event["bodies"]) == ("one", "two")
        assert event["time_s"] == pytest.approx(10 + hit*0.125)
        assert set(radii) == set(before) == set(after) == {"one", "two"}


@pytest.mark.parametrize("origin", [0.0, 3.8e8, -9.0e12])
def test_spatial_candidates_match_all_pairs_jolt(origin):
    # Initial position, displacement, and radius in metres. Dict order is the
    # roster order, deliberately distinct from both sweep order and ID order.
    still = (0, 0, 0)
    paths = {
        "zulu": ((0, 0, 0), still, 1),
        "middle": ((0, 0, 0), still, 0.25),
        "alpha": ((0, 0, 0), still, 1.5),
        "fast": ((-1_000_000, 100, 0), (2_000_000, 0, 0), 0.5),
        "large": ((0, 100, 0), still, 9),
        "corner-a": ((100, 400, 0), still, 2),
        "corner-b": ((102.5, 402.5, 0), still, 1),
        "touch-a": ((200, 700, 0), (-70, 0, 0), 2),
        "touch-b": ((202.5, 700, 0), (60, 0, 0), 0.5),
        "end-a": ((0, 900, 0), (0, 17, 0), 0.25),
        "end-b": ((0, 918, 0), still, 1),
    }
    radii, before, after = {}, {}, {}
    for key, (position, displacement, radius) in paths.items():
        radii[key] = radius
        before[key] = tuple(origin + value for value in position)
        after[key] = tuple(a + b for a, b in zip(before[key], displacement))
    t0 = 10.0
    with closing(JoltContacts()) as jolt:
        expected = []
        for a, b in combinations(radii, 2):
            start = tuple(x-y for x, y in zip(before[a], before[b]))
            end = tuple(x-y for x, y in zip(after[a], after[b]))
            fraction, _ = cast(jolt, radii[a], radii[b], start, end)
            if fraction >= 0:
                expected.append((t0 + fraction*TICK, (a, b)))
        actual = [(e["time_s"], tuple(e["bodies"])) for e in between(jolt, radii, before, after, t0, TICK)]

    assert actual == sorted(expected)
    tied = {"zulu", "middle", "alpha"}
    assert [pair for time_s, pair in actual if time_s == t0 and set(pair) <= tied] == [
        ("middle", "alpha"), ("zulu", "alpha"), ("zulu", "middle")]
    pairs = {pair for _, pair in actual}
    assert {("fast", "large"), ("end-a", "end-b")} <= pairs
    assert ("corner-a", "corner-b") not in pairs  # Their swept boxes overlap.


@pytest.mark.parametrize("axis", [0, 1, 2])
def test_sparse_fleet_prunes_pair_queries(axis):
    before = {}
    for i in range(1024):
        pos = [0.0, 0.0, 0.0]
        pos[axis] = i * 100.0
        before[f"s{i}"] = tuple(pos)
    after = before.copy()
    moved = list(before["s510"])
    moved[axis] += 115.0  # Cross s511 with disjoint start and end spheres.
    after["s510"] = tuple(moved)
    with closing(JoltContacts()) as jolt:
        event, = between(jolt, dict.fromkeys(before, 2.5), before, after, 0.0, TICK)
        assert tuple(event["bodies"]) == ("s510", "s511")
        assert event["time_s"] == pytest.approx(TICK * 95 / 115, abs=1e-6)
        assert jolt.last_candidate_count == 1


def test_rounded_relative_tangency_reaches_jolt():
    # center + radius cancels at the large sphere's right edge. The old
    # relative-coordinate cast rounds the tiny gap away at this scale.
    radius = float(2**20)
    radii = {"large": radius, "small": 0.125}
    positions = {"large": (-radius, 0, 0), "small": (0.125 + math.ulp(radius)/4, 0, 0)}
    separation = positions["large"][0] - positions["small"][0]
    assert abs(separation) == sum(radii.values())
    with closing(JoltContacts()) as jolt:
        hit, _ = cast(jolt, radius, 0.125, (separation, 0, 0), (separation, 0, 0))
        events = between(jolt, radii, positions, positions, 0.0, TICK)
        assert jolt.last_candidate_count == 1
        assert [(e["time_s"], tuple(e["bodies"])) for e in events] == (
            [(hit*TICK, ("large", "small"))] if hit >= 0 else [])


def test_fast_convoy_culls_in_a_common_translating_frame():
    radii = {str(i): 2.5 for i in range(128)}
    before = {key: (3.8e8 + 100*i, -9e12, 0.0) for i, key in enumerate(radii)}
    drift = (34000.0, -18000.0, 21000.0)
    after = {key: tuple(x + d for x, d in zip(point, drift)) for key, point in before.items()}
    x, y, z = after["62"]
    after["62"] = (x + 115.0, y, z)
    # A distant stationary first body must not dictate the convoy's frame.
    radii = {"outlier": 2.5, **radii}
    before["outlier"] = after["outlier"] = (0.0, 0.0, 1e8)
    with closing(JoltContacts()) as jolt:
        event, = between(jolt, radii, before, after, 10.0, TICK)
        assert jolt.last_candidate_count == 1
        assert tuple(event["bodies"]) == ("62", "63")
        assert event["time_s"] == pytest.approx(10.0 + TICK * 95 / 115, abs=1e-6)
