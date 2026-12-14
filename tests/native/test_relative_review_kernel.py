"""Independent distance and subdivision oracles for the isolated Flight review."""
from types import SimpleNamespace

import numpy as np
import pytest

from the_orbit_game.game import native_review
from the_orbit_game.game.flight_review import _lower_bounds, _sweep, closest
from the_orbit_game.game.native_review import ReviewGrid, chords


def test_control_rows_preserve_both_sides_and_large_origin_subtraction():
    times = [0., 3., 6.]
    sample = dict(times_s=times, tracks_m={"p": [[4.e12, 0., 0.]] * 3},
                  velocities_m_s={"p": [[10., 0., 0.]] * 3}, trajectory_events=[])
    for t in (1.5, 3.):
        sample["trajectory_events"].append(dict(time_s=t,
            left={"p": [[4.e12+1., 0., 0.], [-3., 0., 0.]]},
            right={"p": [[4.e12+1., 0., 0.], [4., 0., 0.]]}))
    grid = ReviewGrid(sample)
    np.testing.assert_array_equal(grid.times, [0., 1.5, 3., 6.])
    path = grid.curves("p")
    np.testing.assert_array_equal(path[:, :, 0]-4.e12,
                                  [[0., 5., 2.5, 1.], [1., 3., 2.5, 1.], [1., 5., -10., 0.]])
    assert not path[:, :, 1:].any()
    sample["trajectory_events"][1]["left"]["p"][1][0] = np.nan
    with pytest.raises(ValueError):
        grid.curves("p")


def _oracle(curves, times, start, stop):
    """Direct squared-norm polynomial and a companion eigensolve."""
    best = (np.inf, np.inf)
    for a, b, curve in zip(times[:-1], times[1:], curves, strict=True):
        if b < start or a > stop:
            continue
        lo, hi = max(0., (start-a)/(b-a)), min(1., (stop-a)/(b-a))
        p, q, r, s = curve
        coeff = np.stack([p, 3*(q-p), 3*(p-2*q+r), s-p+3*(q-r)])
        squared = sum(np.convolve(c, c) for c in coeff.T)
        roots = np.polynomial.polynomial.polyroots(np.polynomial.polynomial.polyder(squared))
        for u in [lo, hi, *(z.real for z in roots if z.imag == 0 and lo < z.real < hi)]:
            x = np.polynomial.polynomial.polyval(u, coeff)
            best = min(best, (np.linalg.norm(x), a+(b-a)*u))
    return best


def test_stationary_distance_clipping_against_polynomial_oracle():
    rng = np.random.default_rng(5720)
    for _ in range(48):
        times = np.cumsum(rng.uniform(.1, 5., 8))
        data = rng.normal(size=(7, 4, 6)) * 50.
        curves = data[:, :, ::2]  # Exercise strided input.
        start, stop = sorted(rng.uniform(times[0], times[-1], 2))
        expected = _oracle(curves, times, start, stop)
        assert closest(curves, times, start, stop) == pytest.approx(expected, rel=1.e-10, abs=1.e-9)


def test_flat_minimum_multiple_extrema_and_large_epoch():
    # x(u) = (2u-1)^3. The stationary distance polynomial has a quintuple root.
    p = np.array([[[-1., 1., 0.], [1., 1., 0.], [-1., 1., 0.], [1., 1., 0.]]])
    epoch = 1.e12
    assert closest(p, [epoch, epoch+8.], epoch, epoch+8.) == (1., epoch+4.)
    assert closest(p, [0., 8.], 6., 7.) == pytest.approx((np.hypot(1., .125), 6.))
    assert closest(p, [0., 8.], 1., 1.) == pytest.approx((np.hypot(1., .75**3), 1.))
    # Five distinct roots of x*x' from x = 3*(4u-1)*(4u-2)*(4u-3).
    p[0, :, 0] = [-18., 26., -26., 18.]
    for t in (2., 4., 6.):
        assert closest(p, [0., 8.], t-1., t+1.) == pytest.approx((1., t), abs=1.e-11)
    p[:] = [3., 4., 0.]
    assert closest(p, [0., 1.], -.1, 2.) == (5., 0.)
    with pytest.raises(ValueError, match="未覆盖"):
        closest(p, [0., 1.], 1.1, 2.)


def _reference_chords(p, start, stop, radius, depth=0):
    if _lower_bounds(p[None])[0] > radius:
        return
    error = p[1:3]-(p[0]+(p[3]-p[0])*np.array([[1/3], [2/3]]))
    if depth < 20 and np.max(np.abs(error)) > .00002 and stop-start > .00001:
        a, b, c = (p[1:]+p[:-1])*.5
        d, e = (a+b)*.5, (b+c)*.5
        m, mid = (d+e)*.5, (start+stop)*.5
        yield from _reference_chords(np.array([p[0], a, d, m]), start, mid, radius, depth+1)
        yield from _reference_chords(np.array([m, e, c, p[3]]), mid, stop, radius, depth+1)
    else:
        yield [start, stop, *p[0], *p[3]]


@pytest.mark.parametrize("batch", [1, 9, 64])
def test_repeated_chord_batches_match_recursive_reference(monkeypatch, batch):
    monkeypatch.setattr(native_review, "_BATCH", batch)
    paths = np.array([[[-3., 0., 0.], [-1., 2., 0.], [1., 2., 0.], [3., 0., 0.]],
                      [[3., 0., 0.], [1., 0., .1], [-1., .1, 0.], [-3., 0., 0.]]])
    grid = [3., 4., 6.]
    ref = [row for i, p in enumerate(paths) for row in _reference_chords(p, grid[i], grid[i+1], 2.)]
    assert len(ref) > 64
    np.testing.assert_array_equal(list(chords(paths, grid, 2.)), ref)
    np.testing.assert_array_equal(list(chords(paths, grid, 2., until=4.)), [row for row in ref if row[0] < 4.])


def test_tangent_candidate_needs_jolt_and_stops_after_first_reply():
    line = np.array([[-3., 1., 0.], [-1., 1., 0.], [1., 1., 0.], [3., 1., 0.]])
    path = np.array([line, line[::-1]])
    times = [0., 2., 4.]
    calls = []

    def query(a, b, start, stop):
        calls.append((a, b))
        np.testing.assert_array_equal(start["second"], np.zeros(3))
        np.testing.assert_array_equal(stop["second"], np.zeros(3))
        return []

    world = SimpleNamespace(query_contacts=query)
    pair = ("first", "second")
    assert _sweep(world, pair, times, path, 1., None) is None
    assert calls == [(0., 2.), (2., 4.)]
    calls.clear()

    def first_hit(*args):
        query(*args)
        return [{"time_s": 1.5}, {"time_s": 1.}]

    world.query_contacts = first_hit
    assert _sweep(world, pair, times, path, 1., None) == {"time_s": 1.}
    assert calls == [(0., 2.)]
    assert not list(chords(path, times, np.nextafter(1., 0.)))


@pytest.mark.parametrize("grid", [[0., 0.], [2., 1.], [0., np.nan], [0., 1., 2.]])
def test_invalid_review_grid(grid):
    controls = np.zeros((1, 4, 3))
    with pytest.raises(ValueError):
        closest(controls, grid, 0., 2.)
    with pytest.raises(ValueError):
        list(chords(controls, grid, 1.))
