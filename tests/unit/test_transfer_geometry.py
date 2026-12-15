"""SI boundary conditions independent of kernels or the local machine."""
import math

import numpy as np
import pytest

from the_orbit_game.game.transfer_geometry import (approach_axes, arrival_spec, asymptotic_velocity,
                                                     elements, orbit_velocity)

MOON = dict(id="moon", radius=1737400., mu=4.90294078e12)


@pytest.mark.parametrize("inc,gamma", [(0.,0.),(90.,2.),(145.,-2.),(180.,0.)])
def test_energy_plane_and_flight_path_are_independent(inc, gamma):
    goal = arrival_spec(dict(altitude_m=100000.,energy_m2_s2=-1.24e6,
                             inclination_deg=inc,path_angle_deg=gamma), MOON, 5.)
    mu, r = MOON["mu"], MOON["radius"]+goal["altitude_m"]
    u, q = approach_axes(np.array([850.,-720.,100.]),mu,r,1)
    velocity = orbit_velocity(goal,u,q,mu,r)
    state = elements((r*u,velocity),mu,MOON["radius"])
    assert state["energy_m2_s2"]==pytest.approx(-1.24e6)
    assert state["inclination_deg"]==pytest.approx(inc)
    assert state["path_angle_deg"]==pytest.approx(gamma)
    assert state["periapsis_m"]>5.
    assert goal["period_s"]==pytest.approx(math.tau*mu/(2.48e6)**1.5)


@pytest.mark.parametrize("invalid", [
    {"energy_m2_s2":+1.}, {"energy_m2_s2":-1.e-50}, {"energy_m2_s2":-9.e6},
    {"inclination_deg":-1}, {"inclination_deg":181}, {"path_angle_deg":60},
    {"path_angle_deg":float("nan")}, {"altitude_m":4.}, {"arrival_kind":"unsupported"}])
def test_invalid_or_underground_insertion_is_rejected(invalid):
    with pytest.raises(ValueError):
        arrival_spec(invalid,MOON,5.)


def test_departure_energy_matches_hyperbolic_excess():
    r = np.array([6791000., 0., 0.])
    excess = np.array([-1570.,2970.,1620.])
    mu = 3.98600408824e14
    v = asymptotic_velocity(r, excess, mu)
    assert (v@v-2*mu/r[0])==pytest.approx(excess@excess)
    assert v@np.cross(r,excess)==pytest.approx(0.,abs=.01)
