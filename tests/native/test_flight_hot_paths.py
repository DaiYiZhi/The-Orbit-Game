"""Cross-check the stage, display and review workspaces against independent paths."""
import ctypes as ct
from contextlib import closing
from types import SimpleNamespace

import numpy as np
import pytest
import rebound

from the_orbit_game.game.flight_review import _lower_bounds
from the_orbit_game.maneuvers.dynamics import FlightDynamics
from the_orbit_game.maneuvers.model import Units, parse_plan
from the_orbit_game.maneuvers.native import NativeContext, NativePlan, NativeSampler, SealedTrajectory, review_candidates
from the_orbit_game.maneuvers.preview import restore
from the_orbit_game.runtime.trajectory import sample_header
from tests.native.test_flight_core import rail_fixture
from tests.native.test_orbital_p3 import orbit
from tests.unit.test_native_maneuvers import definition


def test_fleet_balances_require_dense_accepted_changes():
    n = 75
    sim = rebound.Simulation()
    sim.G = 0.
    # Lexicographic session slots deliberately differ from particle indices.
    ids = {f"craft{i}": i for i in range(n)}
    for i in range(n):
        sim.add(x=i*100.)
    f = FlightDynamics(sim, Units(1.), ids)
    for key, i in ids.items():
        f.register(key, i)
        f.schedule(parse_plan(dict(definition(thrust=100.+i), body_id=key)), 0.)
    f.advance(0.)
    read = f.native.lib.the_orbit_game_fc_session_balances
    out = (ct.c_double*n)(*([-1.]*n))
    assert read(ct.byref(sim), out, n) == 0  # ignition carries nodes
    assert read(ct.byref(sim), out, n-1) == -1
    assert f.session.stage(f)
    f.advance_to_boundary(1., event_body_ids=())
    assert read(ct.byref(sim), out, n) == -1
    assert list(out) == [-1.]*n
    f.session.finish_stage(f, False)
    assert sim.t == 0. and all(c.fuel_mass_kg == 100. for c in f.crafts.values())
    assert f.session.stage(f)
    f.advance_to_boundary(1., event_body_ids=())
    f.session.finish_stage(f, True)
    assert read(ct.byref(sim), out, n) == 1
    for key, balance in zip(sorted(ids), out, strict=True):
        assert f.crafts[key].fuel_mass_kg == balance
        assert balance == pytest.approx(100.-(100.+ids[key])/(300.*9.80665))
    f.abort("craft5")
    saved = f.crafts["craft5"].fuel_mass_kg
    f.advance(2.)
    assert read(ct.byref(sim), out, n) == 0
    assert f.crafts["craft5"].fuel_mass_kg == saved and len(f._forces) == n-1
    f.advance(10.)
    assert read(ct.byref(sim), out, n) == 0
    assert len(f.events) == n and not f._forces


def test_review_control_hulls_and_event_sides():
    rng = np.random.default_rng(251)
    grid = [0., 2., 5., 7.]
    n = 513
    right = {t: rng.normal(size=(n, 6)) for t in grid}
    left = {t: rng.normal(size=(n, 6)) for t in grid}
    radii = np.linspace(.001, .35, n)
    for rows in [*right.values(), *left.values()]:
        rows[:, :3] += [1.e12, -1.e10, 1.e7]
        rows[1:4] = rows[0]
        rows[1:4, 0] += [1., 2., 3.]
    radii[1:4] = [1., 1., 1.]
    left[2.][3] = left[2.][0]  # Only the incoming state is near the pilot.
    expected = np.zeros(n, dtype=bool)
    for a, b in zip(grid, grid[1:]):
        u, v, h = right[a], left[b], (b-a)/3.
        curves = np.stack((u[:, :3], u[:, :3]+h*u[:, 3:], v[:, :3]-h*v[:, 3:], v[:, :3]), axis=1)
        expected |= _lower_bounds(curves[0]-curves) <= radii
    np.testing.assert_array_equal(review_candidates(0, radii, grid, right, left), expected)
    assert expected[:4].tolist() == [True, True, False, True]
    left[7.][3, 2] = np.nan
    with pytest.raises(ValueError):
        review_candidates(0, radii, grid, right, left)
    with pytest.raises(ValueError):
        review_candidates(0, radii, grid, {**right, 0.: right[0.][::-1]}, left)


def test_direct_fill_and_atomic_parallel_failure():
    f = orbit()
    f.advance_to_boundary(300.)
    reader = NativeSampler(f, ["ship", "earth"])
    ends = f.native.trajectory_intervals()[:, 1]
    ts = np.r_[0., ends, ends[::-1], 3., 3., 175., 300.]
    rows = np.full((len(ts)+2, 2, 6), -1.)
    out, kinds = reader.sample_trajectory(ts, with_kinds=True, workspace=rows[1:-1])
    assert np.shares_memory(out, rows) and np.all(rows[[0, -1]] == -1.)
    assert np.all(kinds[:1+2*len(ends)] == 0)
    with pytest.raises(ValueError):
        reader.sample_trajectory(ts, workspace=rows[-2:0:-1])
    with closing(SealedTrajectory(reader)) as sealed:
        f.advance_to_boundary(400.)
        for lanes in (1, 2, 4):
            data, flags = sealed.sample(ts, workers=lanes)
            np.testing.assert_array_equal(data, out)
            np.testing.assert_array_equal(flags, kinds)
        values = (ct.c_double*48)(*([11.]*48))
        flags = (ct.c_uint8*4)(8, 8, 8, 8)
        code = f.native.lib.the_orbit_game_fc_trajectory_read_parallel(sealed.handle, (ct.c_double*4)(0, 1, 2, 301),
            4, reader.ids, 2, 1., values, 48, flags, 4)
        assert code == 13 and list(values) == [11.]*48 and list(flags) == [8]*4


@pytest.mark.parametrize("frame", ["RTN", "VNB"])
def test_rail_velocity_switch_and_display_window_revision(tmp_path, frame):
    with closing(rail_fixture(tmp_path)) as table:
        sim = rebound.Simulation()
        sim.G = 0.
        sim.add(x=7.e6, vy=7546.)
        core = NativeContext(sim)
        core.configure_rail(table, 6.6743e-11, [(0, 5.972168e24)], 0.)
        f = FlightDynamics(sim, Units(1.), {"ship": 0}, native=core, external_state=core.external_state)
        f.register("ship", 0)
        reader = NativeSampler(f, ["ship"])
        service = SimpleNamespace(instance_id="test", context_revision=0)
        assert sim.force_is_velocity_dependent == 0
        core.bind(lambda ptr: None)
        assert sim.force_is_velocity_dependent == 1
        f.bind()
        direction = dict(mode="frame", frame=frame, vector=[0., 1., 0.], reference_body_id="earth")
        f.schedule(parse_plan(definition(direction=direction)), 1.)
        f.advance_to_boundary(1.)
        assert sim.force_is_velocity_dependent == 1
        f.schedule(parse_plan(definition(duration=2., thrust=20., direction=direction, revision=2)), 3., replace=True)
        f.advance_to_boundary(3.)
        assert f.executions["ship"].plan.revision == 2
        for t in (1.25, 2.5, 3.):
            rows = reader.sample_trajectory([t])[0]
            def state(key):
                return (rows[0, :3], rows[0, 3:]) if key == "ship" else f.state(key, t)
            expected = f.thrust_accelerations(t, state, .001)
            packet = sample_header(service, reader, rows, t, 3., 1, 0, None, .001)
            assert packet["thrust_acceleration"]["ship"] == pytest.approx(expected["ship"], rel=1e-13, abs=1e-16)
        snapshot = dict(f.snapshot(), rail=dict(path=str(table.path), softening=0.))
        copy, copied_table = restore(snapshot)
        with closing(copied_table):
            copy.advance(4.)
            assert copy.sim.force_is_velocity_dependent == 1
            copy.abort("ship")
            assert copy.sim.force_is_velocity_dependent == 0
        assert f.session.stage(f)
        f.advance_to_boundary(5.)
        f.session.finish_stage(f, False)
        assert sim.t == 3. and sim.force_is_velocity_dependent == 1
        f.advance_to_boundary(5.)
        assert sim.force_is_velocity_dependent == 0
        assert reader.sample_thrust(reader.sample(), 5., 1.) == {}


@pytest.mark.parametrize("adaptive", ["prs23", "individual", "aarseth85", "global"])
@pytest.mark.parametrize("direction,particle", [
    (dict(mode="vector", vector=[2., -3., 1.]), 0),
    (dict(mode="target", point_m=[1.e7, 2.e6, 8.e5]), 1),
    (dict(mode="curve", keys=[dict(t_s=0., vector=[1., 0., 0.]),
                              dict(t_s=10., vector=[0., 1., 0.])]), 2),
])
def test_inertial_rail_burn_matches_full_velocity_predictor(tmp_path, adaptive, direction, particle):
    def propagate(table, force_predict):
        sim = rebound.Simulation()
        sim.G = 0.
        sim.ri_ias15.adaptive_mode = adaptive
        sim.add(x=200., y=3., z=-1., vx=.1)  # raw follower minus anchor
        sim.add(x=7.e6, vy=7546.)
        sim.add(x=8.e6, vy=7010.)
        core = NativeContext(sim)
        core.configure_rail(table, 6.6743e-11, [(0, 5.972168e24)], 0.)
        core.relative_pair(0, 1)
        plan = NativePlan(parse_plan(definition(direction=direction)), 100., 850., {})
        core.set_burns([(plan, particle, "node1", 0.)], 1.)
        assert sim.force_is_velocity_dependent == (adaptive == "global")
        # Integrate directly to keep the forced reference flag across all
        # trial substeps. The session interface would rebind it on entry.
        if force_predict:
            sim.force_is_velocity_dependent = 1
        path = []
        for t in (1., 4., 9.75):
            sim.integrate(t)
            assert not core.error()
            path.append((sim.steps_done, sim.dt, core.calls, bytes(core.states([0, 1, 2]))))
        return path

    with closing(rail_fixture(tmp_path)) as table:
        assert propagate(table, False) == propagate(table, True)


def test_mixed_rail_burn_stage_rollback_and_replacement(tmp_path):
    with closing(rail_fixture(tmp_path)) as table:
        sim = rebound.Simulation()
        sim.G = 0.
        sim.add(x=7.e6, vy=7546.)
        sim.add(x=8.e6, vy=7010.)
        core = NativeContext(sim)
        core.configure_rail(table, 6.6743e-11, [(0, 5.972168e24)], 0.)
        f = FlightDynamics(sim, Units(1.), {"ship": 0, "other": 1}, native=core, external_state=core.external_state)
        f.register("ship", 0)
        f.register("other", 1)
        curve = dict(mode="curve", frame="RTN", reference_body_id="ship",
                     keys=[dict(t_s=0., vector=[1., 0., 0.]), dict(t_s=10., vector=[0., 1., 0.])])
        f.schedule(parse_plan(definition()), 0.)
        f.schedule(parse_plan(dict(definition(direction=curve), body_id="other")), 2.)
        f.schedule(parse_plan(dict(definition(revision=2), body_id="other")), 4., replace=True)
        f.advance(1.)
        assert sim.force_is_velocity_dependent == 0
        core.bind(lambda ptr: None)
        assert sim.force_is_velocity_dependent == 1
        f.bind()
        assert sim.force_is_velocity_dependent == 0
        assert f.session.stage(f)
        f.advance_to_boundary(2.)
        assert sim.force_is_velocity_dependent == 1
        f.session.finish_stage(f, False)
        assert sim.t == 1. and sim.force_is_velocity_dependent == 0
        f.advance(3.)
        assert sim.force_is_velocity_dependent == 1
        f.advance(4.)
        assert f.executions["other"].plan.revision == 2
        assert sim.force_is_velocity_dependent == 0


@pytest.mark.parametrize("count", [1, 3, 4, 5, 63, 64, 257])
def test_rail_gravity_matches_scalar_source_order_at_block_edges(tmp_path, count):
    with closing(rail_fixture(tmp_path)) as table:
        sim = rebound.Simulation()
        sim.G = 0
        for i in range(count):
            sim.add(x=i*731293., y=i*22., z=-i*8.)
        core = NativeContext(sim)
        sources = [(0, 5.972168e24), (1, 7.342e22)]
        g = 6.6743e-11
        core.configure_rail(table, g, sources, 0.)
        expected = []
        states = table.sample(0.)
        for p in sim.particles:
            a = [0., 0., 0.]
            for j, m in sources:
                d = [float(v)-k for v, k in zip(states[j], p.xyz)]
                r2 = d[0]*d[0]+d[1]*d[1]+d[2]*d[2]
                if r2 > 0:
                    inv = 1./float(np.sqrt(r2))
                    factor = g*m*inv*inv*inv
                    a = [x+dx*factor for x, dx in zip(a, d)]
            expected.append(a)
        for lanes in (1, 4):
            core.force_lanes(lanes)
            for p in sim.particles:
                p.ax = p.ay = p.az = 0.
            sim._additional_forces(ct.byref(sim))
            np.testing.assert_array_equal([[p.ax, p.ay, p.az] for p in sim.particles], expected)


def test_dense_queue_cancellation_and_stable_ties():
    sim = rebound.Simulation()
    sim.G = 0
    sim.gravity = "none"
    ids = [f"ship-{i:03}" for i in range(127)]
    for i in range(len(ids)):
        sim.add(x=i+1., y=i*100.)
    f = FlightDynamics(sim, Units(1.), {k: i for i, k in enumerate(ids)})
    times = {}
    for i, key in enumerate(ids):
        f.register(key, i)
        t = (i*37 % 13)+1
        raw = definition(kind="impulse")
        raw["segments"][0]["start_s"] = t
        f.schedule(parse_plan(dict(raw, body_id=key)), 0.)
        times[key] = t
    f.advance(0.)
    for key in ids[::5]:
        f.abort(key)
        del times[key]
    f.advance(14.)
    assert [(n["time_s"], n["body_id"]) for n in f.nodes] == sorted((v, k) for k, v in times.items())
