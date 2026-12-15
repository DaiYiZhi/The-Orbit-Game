"""Independent geometry, limits and polynomial broad-phase checks."""
import math
from types import SimpleNamespace

import numpy as np
import pytest

from the_orbit_game.game.gravity_assist import aim, flyby_state, route_input, turn, unit
from the_orbit_game.game.tour_clock import WINDOW, cruise_is_clear, next_stop
from the_orbit_game.game.tour_review import restore_precision


@pytest.mark.parametrize("angle",[-175.,-90.,0.,33.,123.])
@pytest.mark.parametrize("incoming",[(3500.,-350.,80.),(0.,0.,3800.)])
def test_b_plane_and_unpowered_turn(angle,incoming):
    v = np.array(incoming)
    mu,r = 3.986e14,7.e6
    u,q = aim(v,mu,r,math.radians(angle))
    speed = math.sqrt(v@v+2*mu/r)
    state = flyby_state((r*u,speed*q),mu)
    assert abs(u@q)<1.e-12
    assert state["b_angle_deg"]==pytest.approx(angle,abs=1.e-9)
    assert state["v_inf_m_s"]==pytest.approx(math.hypot(*v))
    assert math.hypot(state["b_t_m"],state["b_r_m"])==pytest.approx(r*speed/math.hypot(*v))
    k = 1/(1+r*(v@v)/mu)
    out = math.hypot(*v)*(unit(v)-2*k*u)
    fit = turn(v,out,mu,r)
    assert fit["turn_deg"]==pytest.approx(fit["limit_deg"])
    assert fit["radius_m"]==pytest.approx(r)
    assert fit["b_angle_deg"]==pytest.approx(angle,abs=1.e-9)
    assert turn(v,out,mu,r+1.e6)["limit_deg"]<fit["turn_deg"]


def test_no_fictitious_b_plane_when_bound():
    with pytest.raises(ValueError,match="双曲线"):
        flyby_state((np.array([7.e6,0.,0.]),np.array([0.,7500.,0.])),3.986e14)


def test_route_validation_and_locked_safety():
    spec = dict(primary="earth",goal=dict(target_body_id="mars",arrival_kind="flyby",altitude_m=100000.),
                bodies={"mars":{},"venus":{}},replan=False)
    venus = dict(id="venus",days=120.)
    mars = dict(id="mars",days=140.)
    route_input(dict(route=[venus,mars]),spec)
    assert spec["route"][-1]["altitude_m"]==100000.
    route_input(dict(route=[mars,venus]*3+[mars]),spec)
    assert len(spec["route"])==7
    for cmd in (dict(route=[]),dict(route=[venus]),dict(route=[mars,mars]),
                dict(route=[dict(venus,b_angle_deg=181.),mars]),
                dict(route=[dict(venus,locked=True),mars],auto_route=True),
                dict(route=[dict(venus,altitude_m=-1.),mars]),
                dict(route=[dict(venus,boost_m_s=1.e5),mars]),
                dict(route=[venus,dict(mars,resonance=[3,1])])):
        with pytest.raises(ValueError):
            route_input(cmd,spec)


def test_integrator_stops_ignore_render_frames():
    events = [842.,WINDOW+900.]
    assert next_stop(10.,40.,2*WINDOW,events)==842.
    assert next_stop(10.,842.,2*WINDOW,events)==WINDOW+10
    assert next_stop(10.,WINDOW+10,2*WINDOW,events)==WINDOW+900.
    assert next_stop(10.,WINDOW+900.,WINDOW+950.,events)==WINDOW+950.


def test_swept_polynomial_can_hide_a_contact_between_safe_endpoints():
    core = SimpleNamespace(trajectory_intervals=lambda: np.array([[0.,200.]]))
    def curve(times):
        rows = np.zeros((len(times),2,6))
        rows[:,1,0] = (times-100.)**2
        return rows
    reader = SimpleNamespace(body_ids=("earth","SC-01"),core=core,sample_trajectory=curve)
    bodies = {"earth":dict(ship=False,radius=30.),"SC-01":dict(port=None,radius=5.,extent=5.)}
    assert not cruise_is_clear(reader,bodies,0.,200.,300.)
    reader.sample_trajectory = lambda ts: curve(ts)+np.array([[0.]*6,[1.e7,0.,0.,0.,0.,0.]])
    assert cruise_is_clear(reader,bodies,0.,200.,300.)


def test_precision_repair_keeps_player_edits():
    draft = dict(constraint=dict(tour_source="a",arrival_s=1.e8),segments=[dict(duration_s=1.)])
    cmd = dict(constraint=dict(tour_source="a",arrival_s=math.nextafter(1.e8,0.)),
               plan=dict(segments=[dict(duration_s=1.01)]))
    restore_precision(cmd,draft)
    assert cmd["constraint"]==draft["constraint"]
    assert cmd["plan"]["segments"][0]["duration_s"]==1.01
