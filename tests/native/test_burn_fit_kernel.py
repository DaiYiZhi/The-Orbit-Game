"""Numerical and failure semantics of the bounded finite-burn worker."""
from __future__ import annotations

import ctypes as ct
import math

import numpy as np
import pytest

from cde2.maneuvers import burn_fit, native_fit
from cde2.maneuvers.model import Direction, ManeuverError, Plan, Segment


@pytest.mark.parametrize("dv", [1.e-10, .001, 11.766, 11.768, 100., 2000.])
def test_centroid_and_duration_match_reference(monkeypatch, dv):
    monkeypatch.setenv("CDE2_FLIGHT_BACKEND", "python")
    expected = burn_fit.burn_timing(12000., 1200., 120000., dv)
    monkeypatch.setenv("CDE2_FLIGHT_BACKEND", "native")
    actual = burn_fit.burn_timing(12000., 1200., 120000., dv)
    assert actual == pytest.approx(expected, rel=1.e-14, abs=0.)
    assert 0. < actual[1] < actual[0]


def _plan(starts):
    return Plan("p", "probe", 1, "ship", tuple(
        Segment(str(i), "impulse", t, 0., 300.+i, Direction("vector"), delta_v_m_s=1.)
        for i, t in enumerate(starts)))


@pytest.mark.parametrize("n,limit", [(1, math.inf), (6, 8.), (128, 512.)])
def test_batched_schedule_preserves_suffix_and_masses(monkeypatch, n, limit):
    plan = _plan([2.*i for i in range(n)])
    vectors = np.random.default_rng(26).uniform(-1., 1., size=(n, 3))
    schedule = native_fit.BurnSchedule(plan, 950., 850., 1000.)
    schedule.vectors[:] = vectors
    result = schedule.build(limit, -.5)
    monkeypatch.setenv("CDE2_FLIGHT_BACKEND", "python")
    expected = burn_fit._powered(plan, vectors, 950., 850., 1000., limit, -.5)
    assert result.duration_s <= limit
    for x, y in zip(result.segments, expected.segments, strict=True):
        assert x.id == y.id and x.isp_s == y.isp_s
        assert (x.start_s, x.duration_s) == pytest.approx((y.start_s, y.duration_s), rel=5.e-14)
        assert x.direction.vector == pytest.approx(y.direction.vector, rel=1.e-14)
    assert result.fuel_used(100., 850.) == pytest.approx(expected.fuel_used(100., 850.), abs=1.e-10)
    before = result.to_dict()
    schedule.vectors[:] *= -.5
    nose = schedule.build(limit, 0., lambda t, dt: Direction("vector", vector=(0., 1., 0.)))
    assert all(s.direction.vector == (0., 1., 0.) for s in nose.segments)
    assert result.to_dict() == before


def test_failed_schedule_is_atomic_and_reports_reason():
    schedule = native_fit.BurnSchedule(_plan([2., 4.]), 950., 850., 1000.)
    schedule.vectors.fill(1.)
    schedule.rows.fill(123.)
    for last, limit, code in [(1., 1., "time_coverage"), (1.e5, 10., "insufficient_fuel"),
                              (0., 10., "invalid_plan"), (math.nan, 10., "invalid_plan")]:
        schedule.vectors[1].fill(last)
        with pytest.raises(ManeuverError) as exc:
            schedule.build(limit, 0.)
        assert exc.value.code == code and np.all(schedule.rows == 123.)
    schedule.vectors.fill(1.)
    assert native_fit._api().cde2_fc_burn_schedule(
        schedule.nodes, schedule.values, 2, 950., 850., 1000., 10., 0., 0, schedule.output, 9) != 0
    assert np.all(schedule.rows == 123.)
    assert schedule.build(10., 0.).duration_s < 10.


@pytest.mark.parametrize("width,velocity,rank", [(4, True, 4), (6, True, 6), (6, False, 3), (6, True, 2)])
def test_weighted_minimum_norm_step_against_lstsq(width, velocity, rank):
    rng = np.random.default_rng(117)
    jac = rng.normal(size=(6, rank))@rng.normal(size=(rank, width))
    target = rng.normal(size=6)
    scale = 7.
    weights = np.array([1./scale]*3+[float(velocity)]*3)
    expected = np.linalg.lstsq(weights[:, None]*jac, weights*target, rcond=1.e-9)[0]
    result, initial, last, rounds = native_fit.solve(np.zeros(width), lambda x: x,
        lambda x: jac@x-target, scale, False, velocity)
    assert 1 <= rounds <= 5
    np.testing.assert_allclose(result, expected, atol=1.e-8, rtol=1.e-8)
    np.testing.assert_array_equal(initial, -target)
    np.testing.assert_allclose(last, jac@result-target, atol=1.e-12)


def test_singular_cutoff_and_unavailable_forward_difference():
    probes = []

    def build(x):
        probes.append(x[0])
        if x[0]>0:
            raise ManeuverError("time_coverage", "infeasible")
        return x

    result, _, _, _ = native_fit.solve(np.zeros(6), build,
        lambda x: np.array([x[0]+1., x[1]*1.e-11-1., x[2]-1., 0., 0., 0.]), 1., False, True)
    assert probes[:3] == [0., .001, -.001]
    np.testing.assert_allclose(result, [-1., 0., 1., 0., 0., 0.], atol=1.e-10)


def test_zero_correction_skips_repeated_propagation():
    probes = []

    def constant(x):
        probes.append(x.copy())
        return np.ones(6)

    result, first, last, rounds = native_fit.solve(np.zeros(3), lambda x: x, constant, 1., True, True)
    assert rounds == 0 and len(probes) == 5  # initial plus one forward probe per column
    np.testing.assert_array_equal(result, probes[0])
    np.testing.assert_array_equal(last, first)


def test_abort_crosses_callback_boundary_without_more_probes():
    probes = []

    def residual(x):
        probes.append(x.copy())
        if len(probes) == 2:
            raise InterruptedError("superseded")
        return np.ones(6)

    with pytest.raises(InterruptedError, match="superseded"):
        native_fit.solve(np.zeros(3), lambda x: x, residual, 1., True, True)
    assert len(probes) == 2
    def failed(_):
        raise ManeuverError("prediction_failed", "bad force")

    with pytest.raises(ManeuverError, match="bad force"):
        native_fit.solve(np.zeros(3), lambda x: x, failed, 1., True, True)
    with pytest.raises(ManeuverError, match="有效数值"):
        native_fit.solve(np.zeros(3), lambda x: x, lambda x: np.full(6, np.nan), 1., True, True)


def test_solver_validates_capacity_before_calling_owner():
    probe = (ct.c_double*4)(0., 0., 0., 0.)
    output = (ct.c_double*17)(*([5.]*17))
    calls = []

    @native_fit._Evaluate
    def invalid(x, error):
        calls.append(x[0])
        return -1

    solve = native_fit._api().cde2_fc_burn_solve
    assert solve(probe, 4, 1., 1, 1, invalid, output, 16) == 1 and not calls
    assert solve(probe, 4, 1., 1, 1, invalid, output, 17) == 5 and calls == [0.]
    assert list(output) == [5.]*17
