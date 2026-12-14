"""Verify the sorted frontier against independent pairwise dominance checks."""
from concurrent.futures import ThreadPoolExecutor
import ctypes as ct
from fractions import Fraction
import math
import random
import sys

import numpy as np
import pytest

from the_orbit_game.maneuvers.tradeoff import _kernel, select


def oracle(costs, weight):
    unique = {}
    for i, pair in enumerate(costs):
        unique.setdefault(tuple(pair), i)
    front = [(x, y, i) for (x, y), i in unique.items()
             if not any(a <= x and b <= y and (a < x or b < y) for a, b in unique)]
    w = Fraction(weight)
    chosen = min(front, key=lambda p: ((1-w)*Fraction(p[0])+w*Fraction(p[1]), *p))
    earliest = min(front, key=lambda p: (p[1], p[0], p[2]))
    return chosen[2], min(front)[2], earliest[2], len(front)


def test_random_frontiers_against_quadratic_oracle():
    rng = random.Random(551)
    for n in (1, 2, 7, 37, 113):
        for _ in range(10):
            costs = [(rng.randrange(31)/8, rng.randrange(31)/16) for _ in range(n)]
            for weight in (0., .125, .5, .875, 1., rng.random()):
                assert select(costs, weight) == oracle(costs, weight)


def test_equal_scores_duplicates_and_unsupported_frontier_points():
    costs = [(6., 0.), (3., 5.), (2., 4.), (0., 8.), (0., 6.), (0., 6.), (4., 3.), (6., 0.)]
    # (4,3) is nondominated even though it cannot win any weighted sum.
    assert select(costs, .5) == (4, 4, 0, 4)
    assert select(costs, 1.) == (0, 4, 0, 4)
    assert select(costs, 0.) == (4, 4, 0, 4)
    assert select([(3., 3.)]*1024, .75) == (0, 0, 0, 1)
    assert select([(0., -0.), (-0., 0.)], 1.) == (0, 0, 0, 1)
    assert select([(4, 6), (0, 8), (3, 3), (6, 0)], .5) == (2, 1, 3, 3)


def test_binary64_extremes_and_adjacent_values():
    largest = sys.float_info.max
    small = math.ulp(0.)
    prior = math.nextafter(largest, 0.)
    sets = [
        [(largest, prior), (prior, largest)],
        [(0., largest), (largest, 0.), (prior, prior)],
        [(0., 3*small), (small, small), (3*small, 0.)],
        [(0., largest), (1., 0.)],
    ]
    for costs in sets:
        for weight in (0., small, .25, math.nextafter(.5, 0.), .5, math.nextafter(.5, 1.), 1.):
            assert select(costs, weight) == oracle(costs, weight)


def test_full_strided_frontier_is_read_only_and_call_local():
    data = np.arange(1024, dtype=np.int64)
    rows = np.column_stack((data, -data, data[::-1]))[:, ::2]
    rows.flags.writeable = False
    original = rows.copy()
    weights = [0., .25, .5, .75, 1.]*16
    with ThreadPoolExecutor(max_workers=4) as pool:
        answers = list(pool.map(lambda w: select(rows, w), weights))
    assert answers == [(1023 if w > .5 else 0, 0, 1023, 1024) for w in weights]
    np.testing.assert_array_equal(rows, original)


@pytest.mark.parametrize("weight", [None, "0.5", True, math.nan, math.inf, -.1, 1.01, 10**400])
def test_invalid_weight(weight):
    with pytest.raises(ValueError):
        select([(1., 1.)], weight)


@pytest.mark.parametrize("costs", [
    None, [], [(0, 0)]*1025, [1., 2.], [(1.,)], [(1., 2., 3.)], [(False, 1.)], [("2", 1.)],
    [(1., 2.), (-1., 2.)], [(1., math.inf)], [(math.nan, 0.)], [(10**400, 0.)], np.array(3.),
    np.zeros((2, 2, 1)), np.array([[1., 1.j]]), np.ma.array([[1., 2.]], mask=[[False, True]]),
])
def test_invalid_costs(costs):
    with pytest.raises(ValueError):
        select(costs, .5)


def test_native_buffer_validation_is_atomic():
    fn = _kernel()
    rows = (ct.c_double*4)(2., 0., 0., 2.)
    result = (ct.c_size_t*5)(*[19]*5)
    for count, weight, capacity in [(0, .5, 4), (1025, .5, 4), (2, .5, 3),
                                    (2, math.nan, 4), (2, -1., 4), (2, 2., 4)]:
        assert fn(rows, count, weight, result, capacity)
        assert list(result) == [19]*5
    assert fn(None, 1, .5, result, 4) and fn(rows, 1, .5, None, 4)
    for value in (math.inf, math.nan, -1.):
        rows[-1] = value
        assert fn(rows, 2, .5, result, 4)
        assert list(result) == [19]*5
    rows[-1] = 2.
    assert fn(rows, 2, .5, result, 5) == 0
    assert list(result) == [1, 1, 0, 2, 19]
