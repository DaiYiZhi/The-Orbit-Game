"""Read-only transfer boundaries, Hermite sampling and the Godot controls."""
import math
import os
from pathlib import Path
import shutil
import subprocess

import numpy as np
import pytest

from the_orbit_game.game import godot_binary
from the_orbit_game.game.flight_window import boundary, lambert, periapsis_altitude, sample_preview, scan_rows
from the_orbit_game.game.flight_review import closest


def test_endpoint_conditions_are_independent():
    assert boundary(0) == "contact"
    assert boundary(1e-9) == "flyby"
    assert boundary(0., [0,0,0]) == "matched_contact"
    assert boundary(100., [0,0,0]) == "match"
    with pytest.raises(ValueError):
        boundary(-1.)


def test_quarter_orbit_transfer_and_missing_coverage():
    mu = 3.986004418e14
    r = 7000000.
    v = math.sqrt(mu/r)
    dt = math.pi*.5*r/v
    a, b = lambert(np.array([r,0.,0.]), np.array([0.,r,0.]), [0.,0.,1.], dt, mu)
    np.testing.assert_allclose(a, [0.,v,0.], atol=1.e-6)
    np.testing.assert_allclose(b, [-v,0.,0.], atol=1.e-6)
    with pytest.raises(ValueError):
        lambert(np.array([r,0.,0.]), np.array([r,0.,0.]), [0.,0.,1.], dt, mu)
    p = dict(times_s=[0.,dt], tracks_m=dict(a=[[r,0,0],[0,r,0]], b=[[r,0,0],[0,r,0]], earth=[[0.,0.,0.]]*2),
             velocities_m_s=dict(a=[[0,v,0],[-v,0,0]], b=[[0,v,0],[-v,0,0]], earth=[[0.,0.,0.]]*2))
    spec = dict(body_id="a",target_body_id="b",reference_body_id="earth",arrivals_s=[dt,dt+1],
                departures_s=[0.,dt],clearance_m=100.,relative_velocity_m_s=[0.,0.,0.], budget_m_s=0.,
                position_tolerance_m=1.,speed_tolerance_m_s=.1)
    physical = dict(mu=mu,radius=10.,primary_radius=6371000.,ship_extent=5.,mass=10.,fuel=8.,isp=1200.)
    grid = list(scan_rows(p,spec,physical))
    assert grid[0][0]["status"] == "budget"
    assert len(grid[0][0]["segments"]) == 2
    assert grid[0][1]["status"] == "order"
    assert grid[1][0]["status"] == "coverage"
    spec.update(relative_velocity_m_s=None,budget_m_s=12000.)
    assert len(next(scan_rows(p,spec,physical))[0]["segments"]) == 1
    # Both endpoints are in space. A short transfer cuts through the primary.
    p["times_s"][1] = spec["arrivals_s"][0] = dt*.65
    blocked = next(scan_rows(p,spec,physical))[0]
    assert blocked["status"] == "surface" and blocked["periapsis_altitude_m"] < 0.
    assert "segments" not in blocked
    # A circular transfer followed by a near-stationary terminal state is unsafe too.
    p["times_s"][1] = spec["arrivals_s"][0] = dt
    spec["relative_velocity_m_s"] = [v, 0., 0.]
    assert next(scan_rows(p,spec,physical))[0]["status"] == "surface"


def test_periapsis_is_relative_to_the_surface_for_all_conics():
    r, radius, mu = 7000000., 6371000., 3.986004418e14
    v = math.sqrt(mu/r)
    for speed in (v, math.sqrt(2.)*v, 2.*v):
        assert periapsis_altitude([0.,r,0.],[speed,0.,0.],mu,radius) == pytest.approx(r-radius)
    assert periapsis_altitude([0.,r,0.],[0.,-v,0.],mu,radius) == -radius
    grazing = math.sqrt(2*mu*(radius+3.)/(r*(r+radius+3.)))
    assert periapsis_altitude([0.,r,0.],[grazing,0.,0.],mu,radius) == pytest.approx(3.)


@pytest.mark.parametrize("terminal", [None, [0., 0., 0.]])
def test_native_lambert_row_matches_reference(terminal):
    from the_orbit_game.game.flight_window import estimate, estimate_row
    initial = np.array([7.e6, 0., 0., 0., 7546., 0.])
    final = np.array([1.e6, 8.e6, 2000., -6850., 10., 0.])
    physical = dict(mu=3.986004418e14, radius=30.)
    intervals = np.linspace(1000., 4500., 21)
    rows = estimate_row([[*initial, *final, dt] for dt in intervals], physical, 100., terminal)
    for (status, values), dt in zip(rows, intervals, strict=True):
        dvs, offset, speed = estimate(initial, final, physical["mu"], 30., 100., terminal, dt)
        assert status == 0
        np.testing.assert_allclose(values[:3*len(dvs)], np.concatenate(dvs), atol=1.e-8, rtol=1.e-11)
        np.testing.assert_allclose(values[6:], [*offset, speed], atol=1.e-8, rtol=1.e-11)


def test_impulse_sides_and_continuous_closest_approach():
    prediction = dict(times_s=[0.,10.], tracks_m=dict(a=[[0.,0.,0.],[15.,0.,0.]]),
                      velocities_m_s=dict(a=[[1.,0.,0.],[2.,0.,0.]]),
                      trajectory_events=[dict(time_s=5., left=dict(a=[[5.,0.,0.],[1.,0.,0.]]),
                                                          right=dict(a=[[5.,0.,0.],[2.,0.,0.]]))])
    assert sample_preview(prediction, "a", 5., "left")[3] == 1.
    assert sample_preview(prediction, "a", 5., "right")[3] == 2.
    assert sample_preview(prediction, "a", 6.)[0] == pytest.approx(7.)
    assert sample_preview(prediction, "a", 11.) is None
    assert sample_preview(prediction, "missing", 5.) is None
    # At the minimum range rate is zero while relative speed is 30 m/s.
    path = np.array([[[-150.,1.,0.],[-50.,1.,0.],[50.,1.,0.],[150.,1.,0.]]])
    assert closest(path,[0.,10.],0.,10.) == pytest.approx((1.,5.))


def test_godot_flight_planner(tmp_path):
    binary = godot_binary()
    assert binary, "Godot 4.6 is required in WSL (or set THE_ORBIT_GAME_GODOT)"
    root = Path(__file__).resolve().parents[2]
    stage = shutil.copytree(root / "src/frontend/godot", tmp_path / "project",
                            ignore=shutil.ignore_patterns(".godot"))
    shutil.copyfile(root / "tests/godot/flight_planner.gd", stage / "verify.gd")
    proc = subprocess.run([binary, "--headless", "--path", str(stage), "--script", "res://verify.gd",
                          "--quit-after", "50"], env={**os.environ, "XDG_DATA_HOME": str(tmp_path / "data")},
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20, text=True)
    assert proc.returncode == 0 and "WINDOW_TEST_OK" in proc.stdout and "ERROR:" not in proc.stdout, proc.stdout
