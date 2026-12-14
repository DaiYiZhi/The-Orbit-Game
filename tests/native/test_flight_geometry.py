"""Compare the physical sweep inputs and port telemetry to independent FP64 calculations."""
import ctypes as ct
import math

import numpy as np
import pytest

from the_orbit_game.game.flight_attitude import Attitude, axes, rotation
from the_orbit_game.game.flight_geometry import SweepLayout, port_state


def _poses():
    a = Attitude(rotation([2, 3, -1], -.4), 30.)
    b = Attitude(rotation([4, 1, -9], 2.1), 18.)
    a.command(rotation([-1, 4, 1], 1.3), 1)
    return dict(a=a, b=b)


@pytest.mark.parametrize("origin", [0., -9.e12])
def test_window_sweep_bounds_include_flythroughs_arms_and_all_mass_centres(origin):
    from types import SimpleNamespace
    # The port reaches 5 m from body 0. The offset hull on body 1
    # reaches 4 m at the extreme mass centre. Body 2 shares its owner.
    mounts = {"b": (SimpleNamespace(centers=[[0., 0., 0.], [-2., 0., 0.]]),
                    [(2, np.array([1., 0., 0.]))])}
    layout = SweepLayout([0, 0, 1, 2], [1., .5, 1., 1.], mounts)
    layout.bind_bounds(3, [1, 1, 2, 2], [(1, "a", [4.5, 0., 0.])])
    rows = np.zeros((7, 3, 6))
    rows[:, 1:, 0] = np.array([40., -40., -40., -9., -40., -40., -40.])[:, None]
    rows[:, :, :3] += origin
    assert np.flatnonzero(layout.candidates(rows).any(axis=1)).tolist() == [0, 2, 3]
    rows[4, 0, 1] = np.nan
    with pytest.raises(RuntimeError):
        layout.candidates(rows)


def test_window_boxes_cover_interior_extrema_and_prune_planet_box_corners():
    layout = SweepLayout([0, 1], [6371000., 5.])
    layout.bind_bounds(2, [0, 1], [])
    rows = np.zeros((5, 2, 6))
    rows[:, 1, :2] = [[8e6, 8e6], [5e6, 5e6], [4e6, 4e6], [5e6, 5e6], [8e6, 8e6]]
    assert np.flatnonzero(layout.candidates(rows).any(axis=1)).tolist() == [1, 2]


def test_compact_sweep_preserves_omitted_anchor_and_all_simultaneous_pairs():
    poses = _poses()
    ports = [(1, "a", [0., 0., -14.65]), (3, "b", [0., 0., -14.65])]
    layout = SweepLayout([0, 0, 1, 1, 2, 3, 4], [4., .15, 4., .15, 5., 5., 5.])
    layout.bind_bounds(5, [1, 1, 2, 2, 3, 4, 5], ports)
    states = np.zeros((3, 5, 6))
    states[:, :, 0] = 5.e12+np.array([50000., 2., 12., 400., 410.])
    states[1:, :, 0] += 150.
    mask = layout.candidates(states)
    assert mask.tolist() == [[0, 1, 1, 1, 1]]*2
    intervals = [(7., 7.25), (7.25, 8.)]
    slots, compact = layout.compact(states, ports, poses, mask, [0, 1], intervals, 7.)
    assert slots.tolist() == [2, 3, 4, 5, 6]
    for i, (a, b) in enumerate(intervals):
        full = layout.rows(states[i], states[i+1], ports, poses, a-7., b-7.)
        np.testing.assert_array_equal(compact[i], full[slots])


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
