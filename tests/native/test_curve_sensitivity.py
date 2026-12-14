"""Check the nine control columns against the actual two-burn schedule."""
import ctypes as ct
import math

import numpy as np
import pytest

from the_orbit_game.maneuvers import native_fit


BASE = (10., 1010., 500., 350., .6, .8, 0., 0., 0., 1.)


def _parameters(x, *, base=BASE, epoch=52., arrival=1112., mass=12000., thrust=120000.,
                isp=1200., capacity=166, reject=False):
    out = (ct.c_double*167)(*([123.]*167))
    code = native_fit._api().the_orbit_game_fc_curve_parameters(
        (ct.c_double*len(base))(*base), len(base), (ct.c_double*len(x))(*x), len(x),
        epoch, arrival, mass, thrust, isp, out, capacity)
    if reject:
        assert code and list(out) == [123.]*167
        return
    assert code == 0 and out[-1] == 123.
    assert out[:4] == [epoch, arrival, mass, thrust]
    arcs = np.array(out[4:166]).reshape(2, 81)
    np.testing.assert_array_equal(arcs[:, 0], [isp, isp])
    return arcs[:, 1:9], arcs[:, 9:].reshape(2, 8, 9)


def _schedule(x):
    rows = (ct.c_double*16)()
    assert native_fit._api().the_orbit_game_fc_curve_schedule(
        (ct.c_double*10)(*BASE), 10, (ct.c_double*9)(*x), 9, rows, len(rows)) == 0
    values = np.array(rows).reshape(2, 8)
    values[:, 1] += values[:, 0]
    return values


@pytest.mark.parametrize("x", [
    np.zeros(9),
    np.array([.08, .15, -.12, -.05, .1, -.18, .07, .4, -.45]),
])
def test_exact_curve_columns_and_split_sign(x):
    values, jac = _parameters(x)
    np.testing.assert_array_equal(values, _schedule(x))
    # Both inner boundaries shift later when the first burn gets longer.
    np.testing.assert_array_equal(jac[:, :2, 0], [[0., BASE[2]], [BASE[2], 0.]])
    assert not jac[:, :2, 1:].any() and not jac[:, 2:, 0].any()
    h = 1.e-5
    ref = np.stack([(_schedule(x+d)-_schedule(x-d))/(2*h) for d in np.eye(9)*h], axis=-1)
    np.testing.assert_allclose(jac[:, :2], ref[:, :2], rtol=0., atol=2.e-8)
    np.testing.assert_allclose(jac[:, 2:], ref[:, 2:], rtol=1.e-9, atol=2.e-10)
    # Every column of a normalized endpoint must be tangent to the sphere.
    normals = values[:, 2:].reshape(4, 3)
    directions = jac[:, 2:].reshape(4, 3, 9)
    np.testing.assert_allclose(np.einsum("ij,ijk->ik", normals, directions), 0., atol=5.e-16)


def test_rounded_second_ignition_does_not_move_the_anchored_cutoff_derivative():
    end = math.nextafter(1.5, math.inf)
    total = .375+3.*2.**-53
    values, jac = _parameters(np.zeros(9), base=(0., end, total, .25, *BASE[4:]), epoch=0., arrival=end)
    assert values[1, 1] == math.nextafter(end, -math.inf)
    assert jac[1, 0, 0] == total and not jac[1, 1].any()


def test_bad_curve_derivative_inputs_leave_output_untouched():
    x = np.zeros(9)
    for invalid in (dict(base=BASE[:-1]), dict(capacity=165), dict(mass=1.),
                    dict(isp=0.), dict(thrust=math.inf), dict(epoch=-1.),
                    dict(arrival=1061.), dict(arrival=math.nan),
                    dict(epoch=1.e18, arrival=1.e18+1024.),
                    dict(base=(10., 510., *BASE[2:]))):
        _parameters(x, **invalid, reject=True)
    _parameters(x[:-1], reject=True)
    x[8] = math.nan
    _parameters(x, reject=True)
