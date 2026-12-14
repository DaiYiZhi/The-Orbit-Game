"""Algebraic schedule derivatives supplied to the isolated IAS15 propagation."""
import ctypes as ct
import math

import numpy as np
import pytest

from the_orbit_game.maneuvers import burn_fit, native_fit
from the_orbit_game.maneuvers.model import G0, Direction, Plan, Segment


def _engine(first, second):
    plan = Plan("p", "probe", 1, "ship", tuple(
        Segment(str(i), "impulse", at, 0., isp, Direction("vector"), delta_v_m_s=1.)
        for i, (at, isp) in enumerate(((first, 1200.), (second, 830.)))))
    return native_fit.BurnSchedule(plan, 12000., 4000., 120000.)


@pytest.mark.parametrize("first,second", [(0., 900.), (60., 820.)])
def test_parameter_columns_follow_mixed_isp_schedule(monkeypatch, first, second):
    engine = _engine(first, second)
    x = np.array([240., -145., 67., -110., 250., -190.])
    packet = engine.variation_parameters(x, 123., 1023.)
    np.testing.assert_array_equal(packet[:4], [123., 1023., 12000., 120000.])
    burns = packet[4:].reshape(2, 36)
    jac = burns[:, 6:].reshape(2, 5, 6)
    np.testing.assert_array_equal(burns[:, 0], [1200., 830.])
    if first == 0.:
        assert burns[0, 1] == 0. and burns[1, 2] == pytest.approx(900.)
        assert not jac[0, 0].any() and not jac[1, 1].any()

    # Independent reference, including the first burn's effect on the
    # second duration. Use a different probe size from the native routine.
    monkeypatch.setenv("THE_ORBIT_GAME_FLIGHT_BACKEND", "python")

    def parameters(v):
        plan = burn_fit._powered(engine.plan, v.reshape(2, 3), 12000., 4000., 120000., 900., 0.)
        return np.array([[s.start_s, s.end_s, *s.direction.vector] for s in plan.segments])

    np.testing.assert_allclose(burns[:, 1:6], parameters(x), rtol=1.e-13, atol=1.e-11)
    reference = np.stack([(parameters(x+d)-parameters(x-d))/.02 for d in np.eye(6)*.01], axis=-1)
    np.testing.assert_allclose(jac, reference, rtol=1.e-7, atol=1.e-9)
    assert np.linalg.norm(jac[1, 1, :3]-jac[1, 0, :3]) > 1.e-4
    assert not jac[0, :, 3:].any()


def test_parameter_probes_do_not_straddle_start_or_end_clipping():
    x = np.array([200., 0., 0., 0., 100., 0.])
    _, center = native_fit.timing(12000., 1200., 120000., 200.)
    mass = 12000.*math.exp(-200./(1200.*G0))
    duration, last_center = native_fit.timing(mass, 830., 120000., 100.)
    for sign in (-1., 1.):
        near_start = _engine(center+sign*1.e-5, 900.)
        near_end = _engine(60., 900.-duration+last_center+sign*1.e-5)
        assert near_start.variation_parameters(x, 0., 900.) is None
        assert near_end.variation_parameters(x, 0., 900.) is None


def test_parameter_rejection_is_atomic():
    engine = _engine(60., 900.)
    out = (ct.c_double*76)(*([123.]*76))
    fn = native_fit._api().the_orbit_game_fc_burn_parameters

    def reject(schedule, dv=200., epoch=0., arrival=900., capacity=76):
        x = (ct.c_double*6)(dv, 0., 0., 0., 100., 0.)
        assert fn(schedule.nodes, x, 12000., 4000., 120000., epoch, arrival, out, capacity) != 0
        assert list(out) == [123.]*76

    reject(engine, capacity=75)
    reject(engine, dv=math.nan)
    reject(engine, dv=.001)
    reject(engine, dv=1.e6)
    reject(engine, arrival=math.inf)
    reject(engine, epoch=1.e18, arrival=1.e18+1024.)
    reject(_engine(60., 61.))
    reject(_engine(895., 900.))


def test_native_solver_uses_row_major_derivatives_without_probes():
    calls = []
    jac = np.eye(6)
    jac[2, 4], jac[4, 0] = 2., -3.
    goal = np.arange(6, dtype=float)

    def residual(x):
        calls.append(x.copy())
        return jac@x-goal

    solution, _, last, rounds = native_fit.solve(np.zeros(6), lambda x: x, residual, 35., False, True,
                                                 (50., .1), lambda x: jac)
    assert rounds == 1 and len(calls) == 2
    np.testing.assert_allclose(solution, np.linalg.solve(jac, goal), atol=1.e-11)
    assert np.linalg.norm(last) < 1.e-11


def test_unsupported_jacobian_resumes_differences_without_restarting():
    visits, probes = [], []

    def derivative(x):
        visits.append(x.copy())
        return np.diag(2.*x) if len(visits) == 1 else None

    def residual(x):
        probes.append(x.copy())
        return x*x-1.

    solution, _, last, rounds = native_fit.solve(np.full(6, 3.), lambda x: x, residual, 1., False, True,
                                                  (50., .1), derivative)
    assert rounds > 2 and len(visits) == 2
    np.testing.assert_array_equal(visits, probes[:2])
    assert len(probes) == 2+7*(rounds-1)
    np.testing.assert_allclose(solution, 1., atol=1.e-6)
    assert np.linalg.norm(last) < 1.e-5


def test_derivative_cancellation_never_becomes_a_difference_retry():
    evaluations = []

    def residual(x):
        evaluations.append(x)
        return x

    def cancelled(x):
        raise InterruptedError("cancelled Jacobian")

    with pytest.raises(InterruptedError, match="cancelled Jacobian"):
        native_fit.solve(np.ones(6), lambda x: x, residual, 1., False, True, (50., .1), cancelled)
    assert len(evaluations) == 1
