"""Names, dates and spacecraft come from the fixture, never mission templates."""
from types import SimpleNamespace
import math

import numpy as np
import pytest

from the_orbit_game.game.flight_window import lambert
from the_orbit_game.game.gravity_assist import search
from the_orbit_game.game.route_search import constraints, lambert_batch
from the_orbit_game.game.transfer_geometry import DAY


def test_batch_screen_matches_independent_scalar_short_and_long_arcs():
    p = np.array([1.5e11,0.,0.])
    v = np.array([0.,30000.,0.])
    q = np.array([[1.e11,1.1e11,3.e8],[-2.e11,1.e11,1.e9],[-2.e11,-2.e11,3.e9],[3.e11,0.,0.]])
    seconds = DAY*np.array([95.,130.,490.,300.])
    mu = 1.3271244e20
    a,b,valid = lambert_batch(p,v,q,seconds,mu)
    assert valid.tolist()==[True,True,True,False]
    for i in range(3):
        x,y = lambert(p,q[i],np.cross(p,v),seconds[i],mu)
        np.testing.assert_allclose(a[i],x,atol=.001)
        np.testing.assert_allclose(b[i],y,atol=.001)


class SyntheticSystem:
    """Non-solar names, circular moving primaries with no mission-specific timing."""
    sim = SimpleNamespace(t=0.)
    radii = {"base":1.5e11, "inner":1.1e11, "outer":2.3e11, "destination":3.5e11}
    phases = {"base":0., "inner":1., "outer":2.3, "destination":1.2}

    def _orbital_state(self,body,ref,t):
        if body=="ship":
            assert ref=="base"
            return [7.e6,0.,0.],[0.,7500.,0.]
        assert ref=="sun"
        r = self.radii[body]
        n = math.sqrt(1.327e20/r**3)
        phi = self.phases[body]+n*t
        c,s = math.cos(phi),math.sin(phi)
        return [r*c,r*s,0.],[-r*n*s,r*n*c,0.]


def spec_for(system,**inputs):
    bodies = {k:dict(mu=5.e15,radius=6.e6,primary="sun") for k in system.radii}
    bodies["sun"] = dict(mu=1.327e20,radius=7.e8,primary="")
    cfg = dict(primary="base",body_id="ship",bodies=bodies,mass=12000.,fuel=8000.,isp=5000.,
               goal=dict(target_body_id="destination",reserve_kg=0.,budget_m_s=60000.,
                         altitude_m=300000.,arrival_kind="flyby"),end_s=1600*DAY,replan=False)
    request = dict(command="flight.transfer_windows",auto_route=True,min_days=120.,max_days=1000.)
    constraints(dict(request,**inputs),cfg,0.)
    return cfg


def test_auto_search_needs_neither_an_itinerary_nor_familiar_body_ids():
    sys = SyntheticSystem()
    cfg = spec_for(sys,min_assists=1,max_assists=1,allowed_bodies=["inner"])
    a = search(sys,cfg,3000.)
    assert a
    for candidate,_ in a:
        assert [e["id"] for e in candidate["route"]]==["inner","destination"]
        assert 120.<=candidate["days"][-1]<=1000.
        assert candidate["events"][0]["turn_deg"]<=candidate["events"][0]["limit_deg"]+.00001
    b = search(sys,spec_for(sys,max_assists=0),3000.)
    assert b and all(len(c["route"])==1 for c,_ in b)
    c = search(sys,spec_for(sys,min_assists=1,max_assists=1,allowed_bodies=["outer"]),3000.)
    assert c and all(v["route"][0]["id"]=="outer" for v,_ in c)
    assert c[0][0]["days"]!=a[0][0]["days"]


@pytest.mark.parametrize("options",[
    dict(route=[dict(id="inner",days=33.)]),dict(min_assists=-1),dict(min_assists=2,max_assists=1),
    dict(min_assists=1,allowed_bodies=[]),dict(allowed_bodies=["ghost"]),dict(min_days=2000.),
    dict(preference="bogus"),dict(min_altitude_m=-1.),dict(max_assists=.5)])
def test_invalid_automatic_inputs(options):
    with pytest.raises(ValueError):
        spec_for(SyntheticSystem(),**options)


def test_assist_range_above_five():
    cfg = spec_for(SyntheticSystem(),min_assists=6,max_assists=12)
    assert (cfg["assist_min"],cfg["assist_limit"])==(6,12)


def test_no_fuel_means_no_candidate():
    system = SyntheticSystem()
    cfg = spec_for(system)
    cfg["capacity"] = .01
    with pytest.raises(ValueError,match="燃料约束"):
        search(system,cfg,3000.)
