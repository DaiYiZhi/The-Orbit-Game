"""Two-keyframe burn geometry and fixed resource allocation."""
import ctypes as ct
from dataclasses import replace
import math

import numpy as np
import pytest

from the_orbit_game.maneuvers import burn_fit, native_fit
from the_orbit_game.maneuvers.model import Direction, G0, Plan, Segment


BASE = (10., 1010., 500., 350., .6, .8, 0., 0., 0., 1.)


def _schedule(base, controls, capacity=16, *, reject=False):
    output = (ct.c_double*17)(*([123.]*17))
    status = native_fit._api().the_orbit_game_fc_curve_schedule(
        (ct.c_double*len(base))(*base), len(base),
        (ct.c_double*len(controls))(*controls), len(controls), output, capacity)
    if reject:
        assert status != 0 and list(output) == [123.]*17
        return
    assert status == 0 and output[16] == 123.
    return np.array(output[:16]).reshape(2, 8)


def test_split_preserves_total_duration_and_fixed_ends():
    rows = _schedule(BASE, [-.1]+[0.]*8)
    np.testing.assert_array_equal(rows[:, :2], [[10., 300.], [810., 200.]])
    np.testing.assert_allclose(rows[:, 2:5], np.array(BASE[4:]).reshape(2, 3), atol=1.e-15)
    np.testing.assert_array_equal(rows[:, 2:5], rows[:, 5:8])


def test_centre_and_bend_in_independent_tangent_planes():
    controls = np.array([.08, .15, -.12, -.05, .1, -.18, .07, .4, -.5])
    rows = _schedule(BASE, controls)
    assert rows[0, 1] == 390. and rows[1, 1] == 110.
    # First axis projects Z into its tangent plane. For the second, X
    # and Y tie and the first coordinate wins.
    bases = np.array([[[0., 0., 1.], [.8, -.6, 0.]], [[1., 0., 0.], [0., 1., 0.]]])
    for i, axis in enumerate(np.array(BASE[4:]).reshape(2, 3)):
        centre = axis + controls[1+2*i:3+2*i]@bases[i]
        bend = controls[5+2*i:7+2*i]@bases[i]
        expected = np.array([centre-bend, centre+bend])
        expected /= np.linalg.norm(expected, axis=1)[:, None]
        np.testing.assert_allclose(rows[i, 2:].reshape(2, 3), expected, rtol=0., atol=1.e-14)


def test_rounded_last_ignition_never_exceeds_cutoff():
    end = math.nextafter(1.5, math.inf)
    total = .375+3.*2.**-53
    second = total-.25
    assert (end-second)+second > end
    rows = _schedule((0., end, total, .25, *BASE[4:]), [0.]*9)
    assert rows[1, 0] == math.nextafter(end-second, -math.inf)
    assert rows[1, 0]+rows[1, 1] == math.nextafter(end, -math.inf)
    assert rows[0, 1]+rows[1, 1] == total


@pytest.mark.parametrize("base,controls", [
    (BASE[:-1], [0.]*9), (BASE, [0.]*8),
    (BASE, [math.nan]+[0.]*8), (BASE, [0.]*8+[math.inf]),
    (BASE, [0., .501]+[0.]*7), (BASE, [0.]*8+[-.501]),
    (BASE, [-.7]+[0.]*8), (BASE, [.3]+[0.]*8),
    ((10., 499., *BASE[2:]), [0.]*9),
    ((1.e18, 1.e18+1024., 500., 1., *BASE[4:]), [0.]*9),
    ((1.e18, 1.e18+1024., 500., 499., *BASE[4:]), [0.]*9),
    ((*BASE[:-1], 0.), [0.]*9), ((*BASE[:-1], math.nan), [0.]*9),
])
def test_invalid_trial_leaves_all_output_untouched(base, controls):
    _schedule(base, controls, reject=True)


def test_short_output_is_rejected():
    _schedule(BASE, [0.]*9, capacity=15, reject=True)


def _straight():
    return Plan("test", "budget", 1, "craft", tuple(
        Segment(str(i), "burn", start, dt, 1200., Direction("vector", vector=vector),
                ((0., 120000.), (dt, 120000.)))
        for i, (start, dt, vector) in enumerate(((10., 350., BASE[4:7]), (860., 150., BASE[7:])))))


def test_curve_duration_uses_tighter_budget_and_does_not_change_mixed_isp():
    plan = _straight()
    exhaust = 1200.*G0
    for reserve, dv_cap_kg, usable in [(4000., 4500., 4000.), (3000., 4000., 4000.)]:
        limits = dict(reserve_kg=reserve, budget_m_s=-exhaust*math.log1p(-dv_cap_kg/12000.))
        seconds = burn_fit._curve_duration(plan, limits, 8000., 4000., 120000.)
        assert seconds*120000./exhaust == pytest.approx(usable, rel=1.e-9)
        assert seconds*120000./exhaust < usable
    first, last = plan.segments
    mixed = replace(plan, segments=(first, replace(last, isp_s=900.)))
    assert burn_fit._curve_duration(mixed, limits, 8000., 4000., 120000.) is None
    assert burn_fit._curve_duration(plan, dict(budget_m_s=12000.), 8000., 4000., 120000.) is None
    assert burn_fit._curve_duration(plan, dict(budget_m_s=0.), 8000., 4000., 120000.) is None


def test_curve_cancellation_crosses_native_callback_without_more_trials():
    calls = 0

    def residual(plan):
        nonlocal calls
        calls += 1
        if calls == 3:
            raise InterruptedError("curve superseded")
        return np.ones(6)

    with pytest.raises(InterruptedError, match="curve superseded"):
        native_fit.solve_curve(_straight(), 450., 120000., 10., (.01, .01), residual)
    assert calls == 3


def test_singular_curve_jacobian_stops_without_publishing_a_failed_trial():
    calls = 0

    def residual(plan):
        nonlocal calls
        calls += 1
        first, last = plan.segments
        assert first.duration_s+last.duration_s == pytest.approx(450.)
        assert first.start_s == 10. and last.end_s == pytest.approx(1010.)
        return np.ones(6)

    assert native_fit.solve_curve(_straight(), 450., 120000., 10., (.01, .01), residual) is None
    assert calls == 10  # one nominal evaluation and nine independent probes


def test_curve_jacobian_fallback_and_cancellation():
    visits = []
    samples = []

    def residual(plan):
        samples.append(plan)
        return np.ones(6)

    def unavailable(base, controls):
        visits.append(controls)
        return None

    assert native_fit.solve_curve(_straight(), 450., 120000., 0., (.01, .01),
                                  residual, jacobian=unavailable) is None
    assert len(samples) == 10 and len(visits) == 1
    np.testing.assert_array_equal(visits[0], np.zeros(9))
    samples.clear()

    def cancelled(base, controls):
        raise InterruptedError("nine columns cancelled")

    with pytest.raises(InterruptedError, match="nine columns cancelled"):
        native_fit.solve_curve(_straight(), 450., 120000., 0., (.01, .01), residual, jacobian=cancelled)
    assert len(samples) == 1
