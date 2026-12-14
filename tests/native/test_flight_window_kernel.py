"""The batched SI window must preserve the former per-cell calculations."""
import ctypes as ct
import math

import numpy as np
import pytest

from the_orbit_game.game import flight_review
from the_orbit_game.game.flight_window import estimate_row, minimum_periapsis, scan_rows
from the_orbit_game.maneuvers.model import G0
from the_orbit_game.maneuvers.native import library


MU = 3.986004418e14
P = dict(mu=MU, radius=30., primary_radius=6_371_000., ship_extent=15., mass=12_000.,
         fuel=8000., isp=1200., context_revision=17)


def periapsis_altitude(position, velocity, mu, radius):
    """Independent eccentricity-vector calculation for the conic check."""
    h = np.cross(position, velocity)
    eccentricity = np.cross(velocity, h)/mu - position/np.linalg.norm(position)
    return np.dot(h, h)/(mu*(1.+np.linalg.norm(eccentricity))) - radius


def circular_case():
    r = 7.e6
    v = math.sqrt(MU/r)
    dt = math.pi*.5*r/v
    p = dict(times_s=[0., dt], tracks_m=dict(a=[[r,0.,0.]]*2, b=[[0.,r,0.]]*2, earth=[[0.,0.,0.]]*2),
             velocities_m_s=dict(a=[[0.,v,0.]]*2, b=[[-v,0.,0.]]*2, earth=[[0.,0.,0.]]*2))
    spec = dict(body_id="a", target_body_id="b", reference_body_id="earth", departures_s=[0.],
                arrivals_s=[dt], clearance_m=100., relative_velocity_m_s=[0.,0.,0.],
                budget_m_s=12000., position_tolerance_m=50., speed_tolerance_m_s=.1)
    return p, spec


@pytest.mark.parametrize("velocity", [None, [0.,0.,0.], [1.,200.,-30.]])
@pytest.mark.parametrize("clearance", [0., 5000.])
def test_window_cost_and_conic_against_v1(velocity, clearance):
    preview, spec = circular_case()
    initial = np.array([7.e6, 0., 0., 0., 7546., 0.])
    target = np.array([1.e6, 8.e6, 2000., -6850., 10., 0.])
    durations = np.linspace(1000., 4500., 21)
    departures = (5000.-durations).tolist()
    spec.update(departures_s=departures, arrivals_s=[5000., 5001.], clearance_m=clearance,
                relative_velocity_m_s=velocity, budget_m_s=500.)
    times = sorted([*departures, 5000.])
    preview["times_s"] = times
    for key, values in (("a", initial), ("b", target), ("earth", np.zeros(6))):
        preview["tracks_m"][key] = [values[:3].tolist()]*len(times)
        preview["velocities_m_s"][key] = [values[3:].tolist()]*len(times)
    # Consume both rows before checking the first to catch aliases into scratch.
    first, missing = list(scan_rows(preview, spec, P))
    assert all(c["status"] == "coverage" for c in missing)
    reference = estimate_row([[*initial, *target, t] for t in durations], P, clearance, velocity)
    for departure, cell, (status, values) in zip(departures, first, reference, strict=True):
        assert status == 0 and cell["departure_s"] == departure
        altitude = periapsis_altitude(initial[:3], initial[3:]+values[:3], MU, P["primary_radius"])
        if velocity is not None:
            altitude = min(altitude, periapsis_altitude(target[:3]+values[6:9], target[3:]+velocity,
                                                        MU, P["primary_radius"]))
        assert cell["periapsis_altitude_m"] == pytest.approx(altitude, rel=2e-13, abs=2e-8)
        if altitude <= P["ship_extent"]:
            assert cell["status"] == "surface" and "constraint" not in cell and "segments" not in cell
            continue
        dvs = [values[:3]] if velocity is None else [values[:3], values[3:6]]
        expected = sum(math.hypot(*dv) for dv in dvs)
        fuel = -math.expm1(-expected/(G0*P["isp"]))*P["mass"]
        expected_status = "budget" if expected > spec["budget_m_s"] or fuel > P["fuel"] else "estimate"
        assert cell["status"] == expected_status
        assert cell["fuel_kg"] == pytest.approx(fuel, rel=3e-15)
        assert cell["delta_v_m_s"] == pytest.approx(expected, rel=3e-15)
        assert cell["constraint"]["context_revision"] == 17
        assert cell["constraint"]["offset_m"] == values[6:9].tolist()
        for j, (node, dv) in enumerate(zip(cell["segments"], dvs, strict=True)):
            assert node["id"] == f"N{j+1:02d}" and node["direction"]["vector"] == dv.tolist()
            assert node["delta_v_m_s"] == pytest.approx(math.hypot(*dv), rel=3e-15)


def test_selection_thresholds_order_and_singular_geometry():
    p, s = circular_case()
    cell, = next(scan_rows(p, s, P))
    assert cell["status"] == "estimate"
    limit, fuel = cell["delta_v_m_s"], cell["fuel_kg"]
    s["budget_m_s"] = limit
    assert next(scan_rows(p, s, dict(P, fuel=fuel)))[0]["status"] == "estimate"
    assert next(scan_rows(p, s, dict(P, fuel=math.nextafter(fuel, 0.))))[0]["status"] == "budget"
    s["budget_m_s"] = math.nextafter(limit, 0.)
    assert next(scan_rows(p, s, P))[0]["status"] == "budget"
    assert next(scan_rows(p, s, dict(P, ship_extent=cell["periapsis_altitude_m"])))[0]["status"] == "surface"
    p["tracks_m"]["b"] = p["tracks_m"]["a"]
    s["departures_s"] = [0., p["times_s"][1], p["times_s"][1]+1.]
    assert [c["status"] for c in next(scan_rows(p, s, P))] == ["no_solution", "order", "order"]


def test_budget_only_window_without_surface_geometry():
    p, s = circular_case()
    s["relative_velocity_m_s"] = [7546., 0., 0.]
    assert next(scan_rows(p, s, P))[0]["status"] == "surface"
    legacy = {k: v for k, v in P.items() if k not in ("primary_radius", "ship_extent")}
    cell, = next(scan_rows(p, s, legacy))
    assert cell["status"] == "estimate" and len(cell["segments"]) == 2
    assert "periapsis_altitude_m" not in cell
    with pytest.raises(ValueError, match="Incomplete"):
        next(scan_rows(p, s, dict(legacy, primary_radius=P["primary_radius"])))


def test_window_rejects_bad_buffers_before_writing():
    call = library().the_orbit_game_fc_window_row
    params = (ct.c_double*9)(MU, 10., 1., 6371.e3, 5., 300., 900., 50., 100.)
    start = (ct.c_double*16)(0.,1.,7.e6,0.,0.,0.,7546.,0.,1.,1.,7.e6,0.,0.,0.,7546.,0.)
    end = (ct.c_double*8)(1500.,1.,0.,7.e6,0.,-7546.,0.,0.)
    out = (ct.c_double*30)(*([42.]*30))
    codes = (ct.c_int32*2)(-1,-1)
    assert call(start, 2, end, params, None, out, 29, codes)
    assert call(start, 22, end, params, None, out, 30, codes)
    start[14] = math.nan
    assert call(start, 2, end, params, None, out, 30, codes)
    assert list(out) == [42.]*30 and list(codes) == [-1,-1]


def test_periapsis_batch_matches_scalar_for_all_conics(monkeypatch):
    rng = np.random.default_rng(128)
    states = np.empty((128, 2, 2, 6))[:, :, :, ::2]  # noncontiguous input
    states[:, 1, 0] = rng.normal(size=(128, 3))*4.e12
    states[:, 1, 1] = rng.normal(size=(128, 3))*3.e4
    states[:, 0] = states[:, 1]
    states[:, 0, 0, 0] += 7.e6
    states[:, 0, 1, 1] += np.linspace(.7, 2., len(states))*math.sqrt(MU/7.e6)
    radius = P["primary_radius"]
    expected = min(periapsis_altitude(p, v, MU, radius) for p, v in states[:, 0]-states[:, 1])
    assert minimum_periapsis(states, MU, radius) == pytest.approx(expected, abs=1.e-8)
    monkeypatch.setenv("THE_ORBIT_GAME_FLIGHT_BACKEND", "python")
    assert minimum_periapsis(states, MU, radius) == pytest.approx(expected, abs=1.e-8)


def test_cutoffs_index_exact_right_limits_once_and_preserve_fallback(monkeypatch):
    p, _ = circular_case()
    stop = p["times_s"][-1]
    radius = P["primary_radius"]
    orbit = [[7.e6, 0., 0.], [0., 8000., 0.]]
    radial = [[7.e6, 0., 0.], [100., 0., 0.]]
    primary = [[0., 0., 0.], [0., 0., 0.]]
    p["trajectory_events"] = [
        dict(time_s=10., left=dict(a=radial, earth=primary), right=dict(a=orbit, earth=primary)),
        dict(time_s=stop, left=dict(a=orbit, earth=primary), right=dict(a=radial, earth=primary))]
    peri = flight_review._branch_periapsis
    assert peri(p, [0.], "a", "earth", MU, radius) == pytest.approx(7.e6-radius)
    with pytest.raises(ValueError):
        peri(p, [stop+1.], "a", "earth", MU, radius)
    with pytest.raises(ValueError):
        peri(p, [5.], "a", "missing", MU, radius)
    monkeypatch.setattr(flight_review, "sample_preview", lambda *_: pytest.fail("unexpected event rescan"))
    assert peri(p, [10., 10.], "a", "earth", MU, radius) == pytest.approx(7.e6-radius)
    assert peri(p, [stop, 10.], "a", "earth", MU, radius) == -radius


def test_invalid_periapsis_batch_never_publishes_partial_minimum():
    call = library().the_orbit_game_fc_min_periapsis
    raw = (ct.c_double*24)()
    out = ct.c_double(39.)
    for count, mu, radius in [(0, MU, 0.), (129, MU, 0.), (1, 0., 0.), (1, MU, -1.)]:
        assert call(raw, count, mu, radius, ct.byref(out))
        assert out.value == 39.
    raw[-1] = math.nan
    assert call(raw, 2, MU, 6.e6, ct.byref(out))
    assert out.value == 39.
    assert not call(raw, 1, MU, 6.e6, ct.byref(out))
    assert out.value == -6.e6
