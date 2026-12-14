"""Independent SI oracles for the local v2 flight_core batch and its IPC boundary."""
import ctypes as ct
import gc
import math
import pickle

import numpy as np
import pytest

from the_orbit_game.game.flight_attitude import Attitude, axes, product, rotation, unit
from the_orbit_game.game.flight_geometry import SweepLayout
from the_orbit_game.game.flight_levels import _ship_hardware
from the_orbit_game.game.flight_performance import performance, turn_limits
from the_orbit_game.game.flight_ship import MassProfile, Tank
from the_orbit_game.game.flight_steering import Steering
from the_orbit_game.game.ship_native import Control, Mount, core
from the_orbit_game.maneuvers.dynamics import Execution
from the_orbit_game.maneuvers.model import G0, SCHEMA, parse_plan


def _asymmetric():
    hw = _ship_hardware("ferry-twin")
    tanks = (Tank("left", 700., (-2., .75, -4.), (2., 1., 2.)),
             Tank("empty", 0., (1., 0., 0.), (0., 0., 0.)),
             Tank("right", 2100., (3., -.5, 3.), (1., 1., 1.)),
             Tank("aft", 5200., (0., 1., 6.), (3., 2., 4.)))
    dry = 4000., (1., .5, -.75), (60000., 70000., 30000.)
    hw.update(profile=MassProfile.compile(*dry, tanks), max_rate_deg_s=(22., 37., 48.),
              max_torque_nm=(29000.,19000.,9000.), turn_delay_s=.2)
    return hw, dry, tanks


def _reference(dry, tanks, fuel):
    # Sum all bodies about a common centre. Do not depend on the compiled
    # stage order, terminal table values or the native pairwise merge.
    remaining = fuel
    components = [dry]
    loads = {}
    for t in reversed(tanks):
        m = min(t.initial, remaining)
        loads[t.key] = m
        remaining -= m
        components.append((m, t.center, np.multiply(m, t.inertia)))
    com = sum(np.multiply(m, p) for m,p,_ in components)/(dry[0]+fuel)
    tensor = np.zeros((3,3))
    for m,p,i in components:
        d = p-com
        tensor += np.diag(i)+m*((d@d)*np.eye(3)-np.outer(d,d))
    return loads, com, tensor


def test_mass_limits_cross_terms_and_bulk_centers():
    hw, dry, tanks = _asymmetric()
    profile = hw["profile"]
    rng = np.random.default_rng(740)
    fuels = [0., 1e-8, 5200., 7300., 8000., *rng.uniform(0.,8000.,100)]
    for boundary in (5200.,7300.):
        fuels.extend((math.nextafter(boundary,0.),math.nextafter(boundary,8000.)))
    centers = profile.native.centers(fuels)
    for fuel, xyz in zip(fuels, centers, strict=True):
        loads, com, tensor = _reference(dry, tanks, fuel)
        sample = performance(hw, dry[0], fuel)
        assert sample["tank_mass_kg"] == pytest.approx(loads)
        np.testing.assert_allclose(sample["com_body_m"], com, rtol=0., atol=2e-15)
        np.testing.assert_allclose(xyz, com, rtol=0., atol=2e-15)
        np.testing.assert_allclose(sample["inertia_body_kg_m2"], tensor, rtol=2e-14, atol=1e-10)
        rates = np.radians(hw["max_rate_deg_s"])
        scaled = np.diag(1./np.array(hw["max_torque_nm"])) @ tensor
        assert sample["max_angular_acceleration_rad_s2"] == pytest.approx(1./np.linalg.norm(scaled, axis=0))
        n = unit(rng.normal(size=3))
        rate, accel = turn_limits(hw, fuel, n)
        assert rate == pytest.approx(1./np.linalg.norm(n/rates), rel=1e-13)
        assert accel == pytest.approx(1./np.linalg.norm(scaled@n), rel=1e-13)
        assert turn_limits(hw, fuel)[1] == pytest.approx(1./np.linalg.norm(scaled[:,:2], ord=2), rel=1e-13)
        for angle in (0., .01, math.pi):
            _, _, duration, ramp, stop = profile.native.turn(Control.from_hardware(hw),fuel,n,angle,.21)
            peak = min(math.sqrt(accel*angle), rate)
            assert stop == pytest.approx(.21/accel)
            assert ramp == pytest.approx(peak/accel)
            assert duration == pytest.approx(angle/peak+peak/accel if peak else 0.)


def _arc_sample(guide, t):
    for arc in reversed(guide.arcs):
        if t >= arc.start:
            dt = min(t,arc.end)-arc.start
            angle = arc.speed*dt+.5*arc.acceleration*dt*dt
            q = product(arc.q, rotation(arc.axis,angle))
            omega = arc.axis*(arc.speed+dt*arc.acceleration) if t<arc.end else np.zeros(3)
            return q, omega
    return guide.initial, np.zeros(3)


def test_steering_and_mass_pickle_rebuild_private_views_and_match_manual_arcs():
    hw, dry, tanks = _asymmetric()
    q = unit([.1,.4,.55,.9],4)
    guide = Steering((q,np.array([.1,-.04,.07]),hw,0.),None,6900.,
                     manual_goal=product(q,rotation([1.,2.,3.],2.8)))
    original = ct.addressof(hw["profile"].native.stages.contents)
    restored, copy = pickle.loads(pickle.dumps((hw,guide),protocol=5))
    assert ct.addressof(restored["profile"].native.stages.contents) != original
    assert len(guide.arcs)>=3
    del hw, guide
    gc.collect()
    np.testing.assert_allclose(restored["profile"].center(6900.), _reference(dry,tanks,6900.)[1])
    for t in [*np.linspace(0.,copy.end+1.,91), *(a.start for a in copy.arcs), *(a.end for a in copy.arcs)]:
        actual, omega = copy.sample(t)
        ref, expected = _arc_sample(copy,t)
        np.testing.assert_allclose(actual,ref,rtol=0.,atol=2e-14)
        np.testing.assert_allclose(omega,expected,rtol=0.,atol=2e-14)


def _execution(key, epoch, fuel, thrust, rev=1, kick=0.):
    segments = []
    direction = dict(mode="vector",vector=[0.,1.,0.])
    if kick:
        segments.append(dict(id="before",kind="impulse",start_s=0.,direction=direction,
                             delta_v_m_s=kick, isp_s=1200.))
    segments.append(dict(id="jet",kind="burn",start_s=.1,duration_s=50.,isp_s=1200.,direction=direction,
                         thrust_curve=[dict(t_s=t,thrust_n=thrust) for t in (0.,50.)]))
    return Execution(parse_plan(dict(schema=SCHEMA,body_id=key,id="run",revision=rev,segments=segments)),epoch,fuel)


def test_mixed_sweeps_bulk_revisions_and_edge_buffer_growth():
    hw, dry, tanks = _asymmetric()
    profile = hw["profile"]
    mounts, poses, tracks, fuels = {}, {}, {}, {}
    epoch = 123456.125
    handover = epoch+2.
    for i in range(30):
        key = "S"+str(i)
        mounts[key] = profile, [(2*i,np.array([0.,0.,.2])), (2*i+1,np.array([.3,0.,-5.]))]
        q = rotation([1.,2.,-1.],i*.1)
        pose = poses[key] = Attitude(q,30.)
        if i%3:
            pose.follow(Steering((q,np.zeros(3),hw,0.),None,7400.,
                        manual_goal=product(q,rotation([1.,.5,0.],.3+i*.05))), 0.)
        fuels[key] = 7400.
        old = _execution(key,epoch,7400.,100000.+i*37.)
        tracks[key] = (old,)
        if i%2:
            inherited = old.fuel_at(handover,dry[0],left=True)
            tracks[key] += (_execution(key,handover,inherited,60000.+i*35.,2,45.),)
    layout = SweepLayout([i//2 for i in range(60)],[1.,.1]*30,mounts)
    times = {epoch,epoch+14.}
    layout.prepare(poses,fuels,tracks,times,epoch,epoch,epoch+14.)
    assert len(layout.batch.edges)>16 and handover in times
    assert epoch+.1 in times and handover+.1 in times
    for key,pose in poses.items():
        if pose.program:
            assert all(epoch+t in times for t in pose.edges(0.,14.,layout.spacing[key]))
    # The pinned compiled plans outlive each temporary wrapping Execution.
    gc.collect()
    zeros = np.zeros((30,3))
    for start,end in [(0.,1.),(1.,2.),(2.,2.),(2.,2.5),(4.,7.),(9.,13.)]:
        rows = layout.rows(zeros,zeros,[],poses,start,end)
        for key,(_,parts) in mounts.items():
            pose = poses[key]
            for dt,col,left in ((start,1,False),(end,4,end>start)):
                t = epoch+dt
                track = tracks[key]
                exe = track[0] if t<handover or (left and t==handover) else track[-1]
                fuel = exe.fuel_at(t,dry[0],left=left)
                center = _reference(dry,tanks,fuel)[1]
                q = _arc_sample(pose.program,dt)[0] if pose.program else pose.q
                for slot, p in parts:
                    np.testing.assert_allclose(rows[slot,col:col+3],axes(q)@(p-center),rtol=0.,atol=1e-12)
                    assert rows[slot,0] == (1. if slot%2==0 else .1)


def test_native_invalid_inputs_and_capacity_fail_closed():
    hw, _, _ = _asymmetric()
    native = hw["profile"].native
    out = (ct.c_double*13)(*([123.]*13))
    for bad in (-1., math.nan, math.inf, 8001.):
        with pytest.raises(ValueError):
            native.sample(bad, tanks=True)
    assert core().the_orbit_game_fc_ship_sample(native,400.,None,out,12,None,0)
    assert core().the_orbit_game_fc_ship_sample(native,400.,None,out,13,out,1)
    assert core().the_orbit_game_fc_ship_centers(native,out,5,out,13)
    row = Mount(mass=ct.pointer(native), slot=1)
    assert core().the_orbit_game_fc_ship_sweep(ct.byref(row),1,0.,0.,1.,out,7)
    assert list(out)==[123.]*13


def test_batch_rebind_and_delayed_program_preserve_both_sides():
    hw = _ship_hardware("ferry-twin")
    profile = hw["profile"]
    q = unit([.1,.8,.3,.1],4)
    pose = Attitude(q, 45.)
    mounts = {"S":(profile, [(0,np.zeros(3))])}
    layout = SweepLayout([0],[10.],mounts)
    poses = {"S":pose}
    zeros = np.zeros((1,3))
    old = _execution("S",0.,8000.,18000.)
    from types import SimpleNamespace
    craft = SimpleNamespace(fuel_mass_kg=8000.)
    balances = {"S":craft}

    def prepare(track):
        layout.prepare(poses, balances, {"S":track}, set(), 0., 0., 4., live=True)
        return layout.rows(zeros,zeros,[],poses,0.,4.)[0,4:]

    first = prepare((old,))
    saved = layout.batch.pinned["S"][0][0]
    assert layout.batch.unchanged({"S":(old,)},poses)
    np.testing.assert_array_equal(prepare((old,)), first)
    assert layout.batch.pinned["S"][0][0] is saved
    # Rebinding during a staged change must not reuse the old fuel law.
    revised = _execution("S",1.,old.fuel_at(1.,4000.),60000.,2,10.)
    result = prepare((old,revised))
    assert not np.allclose(result,first)
    np.testing.assert_allclose(result,-axes(q)@profile.center(revised.fuel_at(4.,4000.)),atol=1e-13)
    result = prepare((old,))
    np.testing.assert_array_equal(result,first)
    pose.follow(Steering((q,np.zeros(3),hw,0.),None,8000.,
                         manual_goal=product(q,rotation([1.,0.,0.],.3))),0.)
    at = pose.at(1.)
    pose.follow(Steering((at,np.zeros(3),hw,0.),None,8000.,
                         manual_goal=product(at,rotation([0.,1.,0.],.6))),1.)
    prepare((old,))
    rows = layout.rows(zeros,zeros,[],poses,.25,2.25)
    for dt, col in ((.25,1),(2.25,4)):
        fuel = 8000.-18000.*(dt-.1)/(1200.*G0)
        np.testing.assert_allclose(rows[0,col:col+3],-axes(pose.at(dt))@profile.center(fuel),atol=1e-13)
    pose.advance(20.)
    craft.fuel_mass_kg = 4000.
    layout.prepare(poses,balances,{},set(),20.,20.,21.,live=True)
    assert layout.batch is None and not layout.dirty
    np.testing.assert_allclose(layout.offsets[0], -axes(pose.q)@profile.center(4000.),atol=1e-13)
