"""Independent elliptic Kepler checks for one-revolution transport windows."""
import ctypes as ct
import math

import numpy as np
import pytest

from the_orbit_game.maneuvers.native import library


MU = 3.986004418e14
R = 42.e6
UNIT_TIME = math.sqrt(R**3/MU)
PARAMS = (MU, 30., 1000., 6371.e3, 15., 1200., 12000., 11000., 60000.)
ESTIMATE, NO_SOLUTION, SURFACE, BUDGET, ORDER, COVERAGE = 0, 1, 3, 4, 5, 6
_Doubles = ct.POINTER(ct.c_double)
_Codes = ct.POINTER(ct.c_int32)


def _case(angle, eccentricity=0., inclined=False):
    # A known ellipse starting at periapsis. The depot is one prescribed
    # radial offset inside the desired endpoint and coasts on a circular orbit.
    if inclined:
        x, y = np.array([2., -2., 1.])/3., np.array([1., 2., 2.])/3.
    else:
        x, y = np.eye(3)[:2]
    e = eccentricity
    k = math.sqrt(1.-e*e)
    r0 = R*(1.-e)*x
    v0 = math.sqrt(MU/np.linalg.norm(r0))*y
    c, s = math.cos(angle), math.sin(angle)
    endpoint = R*((c-e)*x+k*s*y)
    distance = np.linalg.norm(endpoint)
    radial = endpoint/distance
    depot_radius = distance-PARAMS[1]-PARAMS[2]
    depot_v = math.sqrt(MU/depot_radius)*np.cross(np.cross(x, y), radial)
    elapsed = (math.tau+angle-e*s)*UNIT_TIME
    start = np.array([0., 1., *r0, *v0])
    finish = np.array([elapsed, 1., *(depot_radius*radial), *depot_v])
    return start, finish, R/UNIT_TIME*k/(1.-e)*y


def _scan(starts, finish, params=PARAMS):
    departures = np.ascontiguousarray(starts, dtype=np.float64)
    n = len(departures)
    assert departures.shape == (n, 8) and finish.shape == (8,)
    values = np.full((n, 2, 15), math.nan)
    status = np.full((n, 2), -1, dtype=np.int32)
    rc = library().the_orbit_game_fc_window_one_rev(
        departures.ctypes.data_as(_Doubles), n, finish.ctypes.data_as(_Doubles), (ct.c_double*9)(*params),
        values.ctypes.data_as(_Doubles), values.size, status.ctypes.data_as(_Codes), status.size)
    assert not rc
    return status, values


def _propagate(r, v, dt):
    """Solve Kepler's initial-value problem, retaining the unwrapped anomaly."""
    r0 = np.linalg.norm(r)
    a = 1./(2./r0 - v@v/MU)
    assert a > 0.
    time_scale = math.sqrt(a**3/MU)
    # e*cos(E0) and e*sin(E0) stay defined even for the circular solution.
    ec, es = 1.-r0/a, r@v/math.sqrt(MU*a)
    assert math.hypot(ec, es) < 1.
    mean = dt/time_scale
    lo, hi = mean-2., mean+2.
    for _ in range(64):
        u = (lo+hi)/2
        if u-ec*math.sin(u)+es*(1.-math.cos(u)) < mean:
            lo = u
        else:
            hi = u
    u = (lo+hi)/2
    s, c = math.sin(u), 1.-math.cos(u)
    pos = (1.-a*c/r0)*r + (dt-time_scale*(u-s))*v
    r1 = np.linalg.norm(pos)
    vel = -math.sqrt(MU*a)*s/(r0*r1)*r + (1.-a*c/r1)*v
    return u, pos, vel


def _check(start, end, values):
    r, v = start[2:5], start[5:]+values[:3]
    assert np.cross(r, v)@np.cross(r, start[5:]) > 0.
    angle, pos, vel = _propagate(r, v, end[0]-start[0])
    assert math.tau < angle < 2*math.tau
    offset = end[2:5]/np.linalg.norm(end[2:5])*(PARAMS[1]+PARAMS[2])
    np.testing.assert_allclose(values[6:9], offset, rtol=0., atol=1.e-9)
    np.testing.assert_allclose(pos, end[2:5]+offset, rtol=0., atol=.001)
    np.testing.assert_allclose(vel+values[3:6], end[5:], rtol=0., atol=2.e-7)
    first, second = np.linalg.norm(values[:3]), np.linalg.norm(values[3:6])
    np.testing.assert_allclose(values[9:12], [second, first, second], rtol=1.e-13, atol=1.e-10)
    h = np.cross(r, v)
    eccentricity = np.cross(v, h)/MU-r/np.linalg.norm(r)
    periapsis = (h@h)/(MU*(1.+np.linalg.norm(eccentricity)))
    # The matched final orbit departs tangentially just above circular speed.
    expected = min(periapsis, np.linalg.norm(end[2:5]+offset))-PARAMS[3]
    assert values[12] == pytest.approx(expected, abs=.001)
    total = first+second
    assert values[13] == pytest.approx(total, rel=1.e-13, abs=1.e-10)
    fuel = -PARAMS[6]*math.expm1(-total/(PARAMS[5]*9.80665))
    assert values[14] == pytest.approx(fuel, rel=1.e-13, abs=1.e-10)
    return angle


@pytest.mark.parametrize("angle,e,inclined", [
    (.5*math.pi, 0., False), (1.5*math.pi, 0., True),
    (.5*math.pi, .25, True), (1.5*math.pi, .25, False),
])
def test_both_ellipses_reproduce_transport_endpoints(angle, e, inclined):
    start, end, known = _case(angle, e, inclined)
    codes, values = _scan([start], end)
    assert codes.tolist() == [[ESTIMATE, ESTIMATE]]
    small, large = (_check(start, end, row) for row in values[0])
    assert small < large
    which = int(abs(large-(math.tau+angle)) < abs(small-(math.tau+angle)))
    np.testing.assert_allclose(start[5:]+values[0, which, :3], known, rtol=0., atol=2.e-7)


def _minimum_quarter_turn():
    # Equal radii place an apsis on the angular bisector. The signed
    # eccentricity selects which apsis. Minimize elapsed Kepler time directly
    # over this one-parameter family of ellipses.
    half = math.pi/4

    def duration(e):
        a = R*(1.+e*math.cos(half))/(1.-e*e)
        anomaly = math.atan2(math.sqrt(1.-e*e)*math.sin(half), e+math.cos(half))
        return (math.tau+2*(anomaly-e*math.sin(anomaly)))*math.sqrt(a**3/MU)

    lo, hi = -.999, .999
    for _ in range(90):
        left, right = (2*lo+hi)/3., (lo+2*hi)/3.
        if duration(left) < duration(right):
            hi = right
        else:
            lo = left
    return duration((lo+hi)/2)


def test_minimum_time_merges_two_branches_and_shorter_time_is_infeasible():
    start, end, _ = _case(math.pi/2)
    start[0] = 1.
    end[0] = start[0]+_minimum_quarter_turn()
    before, after = start.copy(), start.copy()
    before[0] -= .1
    after[0] += .1
    codes, values = _scan([before, start, after], end)
    assert codes.tolist() == [[ESTIMATE, ESTIMATE], [ESTIMATE, NO_SOLUTION], [NO_SOLUTION, NO_SOLUTION]]
    left, right = (_check(before, end, row) for row in values[0])
    assert left < _check(start, end, values[1, 0]) < right


def test_unsafe_zero_turn_does_not_exclude_safe_one_turn_solutions():
    start, end, _ = _case(math.pi/2)
    params = list(PARAMS)
    params[3] = R/3.
    out, code = (ct.c_double*15)(), (ct.c_int32*1)()
    assert not library().the_orbit_game_fc_window_row(
        start.ctypes.data_as(_Doubles), 1, end.ctypes.data_as(_Doubles),
        (ct.c_double*9)(*params), (ct.c_double*3)(), out, 15, code)
    assert code[0] == SURFACE and out[12] < 0.
    codes, values = _scan([start], end, params)
    assert codes.tolist() == [[ESTIMATE, ESTIMATE]]
    assert np.all(values[0, :, 12] > params[4])


def test_order_coverage_singular_and_feasible_rows_stay_separate():
    start, end, _ = _case(math.pi/2)
    rows = np.tile(start, (21, 1))
    rows[0, 0] = end[0]
    rows[1, 1] = 0.
    rows[2, 2:5] = -end[2:5]
    rows[3, 0] = end[0]-30.
    status, values = _scan(rows, end)
    assert status[:4].tolist() == [[ORDER]*2, [COVERAGE]*2, [NO_SOLUTION]*2, [NO_SOLUTION]*2]
    assert (status[4:] == ESTIMATE).all()
    np.testing.assert_array_equal(values[-1], values[4])
    for row in values[-1]:
        _check(start, end, row)


def test_surface_and_budget_filter_each_branch_independently():
    start, end, _ = _case(math.pi/2)
    _, values = _scan([start], end)
    # One branch is circular. The other has a lower periapsis and costs more.
    cheap = int(np.argmin(values[0, :, 13]))
    costly = 1-cheap
    assert values[0, cheap, 12] == pytest.approx(R-PARAMS[3], abs=.001)
    for index, limit, reason in [(8, values[0, :, 13].mean(), BUDGET),
                                 (7, values[0, :, 14].mean(), BUDGET),
                                 (3, PARAMS[3]+values[0, :, 12].mean(), SURFACE)]:
        params = list(PARAMS)
        params[index] = limit
        codes, _ = _scan([start], end, params)
        assert codes[0, cheap] == ESTIMATE and codes[0, costly] == reason


def test_invalid_buffers_and_rows_do_not_publish_partial_results():
    start, end, _ = _case(math.pi/2)
    call = library().the_orbit_game_fc_window_one_rev
    rows = (ct.c_double*16)(*start, *start)
    arrival = (ct.c_double*8)(*end)
    params = (ct.c_double*9)(*PARAMS)
    output = (ct.c_double*60)(*([9.]*60))
    codes = (ct.c_int32*4)(*([-1]*4))
    for count, capacity, statuses in [(0, 60, 4), (22, 60, 4), (2, 59, 4), (2, 60, 3)]:
        assert call(rows, count, arrival, params, output, capacity, codes, statuses)
    assert call(rows, 2, arrival, params, None, 60, codes, 4)
    assert call(rows, 2, arrival, params, output, 60, None, 4)
    params[2] = 0.
    assert call(rows, 2, arrival, params, output, 60, codes, 4)
    params[2] = PARAMS[2]
    rows[-1] = math.nan
    assert call(rows, 2, arrival, params, output, 60, codes, 4)
    assert list(output) == [9.]*60 and list(codes) == [-1]*4
