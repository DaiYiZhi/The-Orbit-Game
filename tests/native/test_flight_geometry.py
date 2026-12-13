"""Compare the physical sweep inputs and port telemetry to independent FP64 calculations."""
import ctypes as ct
import math

import numpy as np
import pytest

from cde2.game.flight_attitude import Attitude, axes, rotation
from cde2.game.flight_geometry import SweepLayout, port_state


def _poses():
    a = Attitude(rotation([2, 3, -1], -.4), 30.)
    b = Attitude(rotation([4, 1, -9], 2.1), 18.)
    a.command(rotation([-1, 4, 1], 1.3), 1)
    return dict(a=a, b=b)


@pytest.mark.parametrize("start,stop", [(0., 0.), (0., .03), (.4, 1.), (1., 9.)])
def test_port_sweep_retains_local_geometry(start, stop):
    poses = _poses()
    before = np.array([[5.e12, 2., -1.], [5.e12, 2.0002, -31.], [1., 2., 3.]])
    after = before+np.array([2.e5, 9., -6.])
    indices = [2, 0, 0, 1, 1]
    layout = SweepLayout(indices, [1.e6, 14., .15, 14., .15])
    ports = [(2, "a", [0., 0., -14.65]), (4, "b", [0., 0., -14.65])]
    frame = layout.rows(before, after, ports, poses, start, stop)
    for t, states, columns in [(start, before, slice(1, 4)), (stop, after, slice(4, 7))]:
        reference = states[indices]-states[0]
        for i, key, arm in ports:
            reference[i] += axes(poses[key].at(t)) @ arm
        np.testing.assert_allclose(frame[:, columns], reference, rtol=0, atol=2.e-14)
    assert frame[3, 2] == pytest.approx(.0002, abs=1.e-15)
    assert not np.shares_memory(frame, layout.rows(before, after, ports, poses, start, stop))


def test_invalid_shape_mapping_and_isolated_rows():
    for indices in ([0], [1, 2**32], [-1, 0]):
        with pytest.raises(ValueError):
            SweepLayout(indices, [5., 7.])
    layout = SweepLayout([1, 0], [5., 7.])
    a = np.arange(12.).reshape(2, 6)
    b = a+2.
    np.testing.assert_array_equal(layout.rows(a, b, [], {}, 0., 1.),
        [[5., 6., 7., 8., 8., 9., 10.], [7., 0., 1., 2., 2., 3., 4.]])
    with pytest.raises(RuntimeError):
        layout.rows(a[:1], b[:1], [], {}, 0., 1.)
    bad = [(2, "a", np.zeros(3))]
    with pytest.raises(RuntimeError):
        layout.rows(a, b, bad, _poses(), 0., 1.)
    output = (ct.c_double*14)(*([33.]*14))
    data = a.ctypes.data_as(ct.POINTER(ct.c_double))
    assert layout.fill(data, data, 2, 6, layout.indices, layout.radii, 2, None, 0, 0., 1., output, 13)
    assert list(output) == [33.]*14


def test_port_frame_approach_includes_both_arm_velocities():
    poses = _poses()
    a, b = poses.values()
    b.command(rotation([3, -1, 4], 1.8), 1)
    delta = np.array([7., 12., -38., .2, .4, -.9])
    port = {"position_m": [.1, -.2, -14.8]}
    x, y = axes(a.q), axes(b.q)
    left, right = x @ port["position_m"], y @ port["position_m"]
    p = y.T @ (delta[:3]+left-right)
    v = y.T @ (delta[3:]+np.cross(x @ a.omega, left)-np.cross(y @ b.omega, right))
    speed = .06
    suggestion = -p/max(.1, -p[2]/speed)-v
    suggestion[2] = speed-v[2]
    reading = port_state(delta, port, a, port, b, speed)
    np.testing.assert_allclose([*reading["offset_m"], -reading["gap_m"]], p, atol=1.e-13)
    np.testing.assert_allclose([*reading["drift_m_s"], reading["closing_m_s"]], v, atol=1.e-13)
    np.testing.assert_allclose(reading["suggested_mm_s"], suggestion*1000, rtol=1.e-13)
    np.testing.assert_allclose(reading["align_direction"], y[:, 2], atol=1.e-15)
    rel = y.T @ x
    assert reading["angle_deg"] == pytest.approx(math.degrees(math.acos(-rel[2, 2])))
    assert reading["roll_deg"] == pytest.approx(math.degrees(math.atan2(rel[0, 1], rel[1, 1])))
