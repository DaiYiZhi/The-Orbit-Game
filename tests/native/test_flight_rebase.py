"""Boundary changes of the translating inertial frame used by flight IAS15."""
from contextlib import closing
from fractions import Fraction

import numpy as np
import pytest
import rebound

from the_orbit_game.maneuvers.dynamics import FlightDynamics, PAIR_DELTA
from the_orbit_game.maneuvers.model import ManeuverError, Units
from the_orbit_game.maneuvers.native import NativeContext, NativeSampler, SealedTrajectory
from the_orbit_game.streams.rail_table import RailTable
from tests.unit.test_orbital_p4 import fixture


def _frame(t, p, v, revision=1):
    return dict(kind="linear-v1", body_id="origin", epoch_s=t, position_ssb_m=list(p),
                velocity_ssb_m_s=list(v), revision=revision)


def _far():
    return _frame(.37, [4.5e12, -3.1e12, 7.e11], [30123.123, -5432.3287, 65.142857])


def _flight(table):
    sim = rebound.Simulation()
    sim.G = 0
    sim.integrator = "ias15"
    sim.add(x=30.0002, y=.003, vy=.001)  # follower minus anchor
    sim.add(x=107000000.0003, vy=7546.3)
    sim.add(x=108001000.0001, y=132.005, vx=-.325, vy=7234.51)
    core = NativeContext(sim)
    core.configure_rail(table, 6.6743e-11, [(0, 5.972168e24)], 0.)
    flight = FlightDynamics(sim, Units(1.), {}, native=core, external_state=core.external_state)
    for i, key in enumerate(("follower", "anchor", "other")):
        flight.register(key, i)
    flight.bind_pair(("follower", "anchor"))
    return flight


def _compensated(sim, i):
    ri = sim.ri_ias15
    p = sim.particles[i]
    result = []
    for j, value in enumerate((p.x, p.y, p.z, p.vx, p.vy, p.vz)):
        c = (ri._csx if j < 3 else ri._csv)[3*i+j%3] if ri._N_allocated else 0.
        result.append(Fraction(value)-Fraction(c))
    return result


def _history(sim):
    ri = sim.ri_ias15
    series = [tuple(getattr(buf, f"p{i}")[:3*sim.N])
              for buf in (ri._b, ri._br, ri._e, ri._er) for i in range(7)]
    return sim.t, sim.dt, sim.dt_last_done, sim.steps_done, series


@pytest.mark.parametrize("unit,scale", [("m", 1.), ("km", .001)])
def test_explicit_tangent_epoch_on_irregular_interval(tmp_path, unit, scale):
    start = 1.e8
    units = dict(time="s", position=unit, velocity=unit+"/s", mass="kg")
    path = fixture(tmp_path/"epoch.trk", start=start, scale=scale, changes={"units": units})
    with closing(RailTable(path)) as table:
        sim = rebound.Simulation()
        sim.G = 0.
        core = NativeContext(sim)
        frame = _frame(start+6.25, [1.e8, 2., 3.], [-2., .5, 4.])
        core.configure_rail(table, 0., [], 0., frame)
        frame["position_ssb_m"][0] = 0.  # Caller changes cannot alter the registered frame.
        assert core._rail_settings[-1]["position_ssb_m"][0] == 1.e8
        for t in (0., 12.25, 16.5, 17., 2.5):
            dt = t-6.25
            expected = np.array([t**3-12.5, -2.-.5*dt, -3.-4.*dt, 3*t*t, -.5, -4.])*scale
            row = core.rail_sample(start+t)
            np.testing.assert_allclose(row, expected, rtol=0., atol=5.e-11)
            np.testing.assert_array_equal(core.external_state("earth", start+t), row)


@pytest.mark.parametrize("cold", [False, True])
def test_rebase_preserves_compensation_and_predictor(tmp_path, cold):
    with closing(RailTable(fixture(tmp_path/"history.trk"))) as table:
        flight = _flight(table)
        sim, core = flight.sim, flight.native
        if not cold:
            flight.advance_to_boundary(4.21)
            history = _history(sim)
            assert any(any(row) for row in history[-1])
        before = [_compensated(sim, i) for i in range(sim.N)]
        original = _frame(0., [0.]*3, [0.]*3, revision=2)
        frame = _far()
        core.rebase(frame)
        if not cold:
            assert _history(sim) == history
        dt = Fraction(sim.t)-Fraction(frame["epoch_s"])
        velocity = list(map(Fraction, frame["velocity_ssb_m_s"]))
        shift = [Fraction(x)+dt*v for x, v in zip(frame["position_ssb_m"], velocity)] + velocity
        assert _compensated(sim, 0) == before[0]
        for i in (1, 2):
            for old, new, delta in zip(before[i], _compensated(sim, i), shift):
                assert abs(new-(old-delta)) < 5.e-18
        core.rebase(original)
        for i in range(sim.N):
            assert max(abs(x-y) for x, y in zip(before[i], _compensated(sim, i))) < 1.e-17
        if not cold:
            assert _history(sim) == history
        flight.advance(7.)
        assert sim.t == 7. and sim.gravity == "none"


def test_old_window_and_raw_pair_survive_switch_and_restore(tmp_path):
    with closing(RailTable(fixture(tmp_path/"sealed.trk"))) as table:
        flight = _flight(table)
        core = flight.native
        core.rebase(_far())
        flight.advance_to_boundary(2.)
        ids = ["earth", PAIR_DELTA, "anchor", "follower", "other", PAIR_DELTA]
        sampler = NativeSampler(flight, ids)
        times = [2., .25, 1.5, 0.]
        expected, kinds = sampler.sample_trajectory(times, with_kinds=True)
        np.testing.assert_array_equal(sampler.sample(), expected[0])
        np.testing.assert_array_equal(expected[:, 1], expected[:, -1])
        relative = sampler.sample_trajectory(times, pair_frame=True)
        np.testing.assert_array_equal(relative[:, 3], expected[:, 1])
        np.testing.assert_array_equal(relative[:, 1], expected[:, 1])
        assert abs(expected[-1, 3, 0]-expected[-1, 2, 0]-expected[-1, 1, 0]) > .0001
        with closing(SealedTrajectory(sampler)) as sealed:
            # Archive restoration omits the IAS15 identity map until the next
            # step. The restored context must support a switch immediately.
            with pytest.warns(RuntimeWarning, match="reset function pointers"):
                restored = rebound.Simulation(flight.snapshot()["simulation"])
            clone = NativeContext(restored)
            clone.configure_rail(*core._rail_settings)
            clone.relative_pair(0, 1)
            target = _frame(2., [1.e8, 2., 3.], [-2., .5, 4.], revision=2)
            for ctx in (core, clone):
                ctx.rebase(target)
                assert not ctx.trajectory_info()["cache_steps"]
            with pytest.raises(RuntimeError):
                sampler.sample_trajectory([1.])
            np.testing.assert_array_equal(sampler.sample()[1], expected[0, 1])
            for ctx in (core, clone):
                assert ctx.advance(5.) == 0
            np.testing.assert_array_equal(core.states([0, 1, 2]), clone.states([0, 1, 2]))
            flight.bind_pair(None)
            with pytest.raises(ManeuverError):
                NativeSampler(flight, [PAIR_DELTA])
            with pytest.raises(RuntimeError):
                sampler.sample()
            result, sampled_kinds = sealed.sample(times)
            np.testing.assert_array_equal(result, expected)
            np.testing.assert_array_equal(sampled_kinds, kinds)


def test_failure_does_not_publish_partial_migration(tmp_path):
    with closing(RailTable(fixture(tmp_path/"atomic.trk"))) as table:
        flight = _flight(table)
        flight.advance_to_boundary(3.)
        core, sim = flight.native, flight.sim
        sample = NativeSampler(flight, ["earth", "anchor", PAIR_DELTA, "other"])
        rows = sample.sample_trajectory([0., 1., 3.])
        history = _history(sim)
        initial = [_compensated(sim, i) for i in range(sim.N)]
        for invalid in (dict(revision=True), dict(epoch_s=float("nan")), dict(position_ssb_m=[0.]),
                        dict(velocity_ssb_m_s=[1., float("inf"), 2.]), dict(kind="rotating")):
            with pytest.raises(ValueError):
                core.rebase({**_far(), **invalid})
        with pytest.raises(RuntimeError):
            core.rebase(_frame(1.e308, [1.]*3, [2.]*3))
        # Invalid last particle after valid anchor staging must leave the
        # whole original window, including its acceleration series, readable.
        sim.particles[2].m = 1.
        with pytest.raises(RuntimeError):
            core.rebase(_far())
        sim.particles[2].m = 0.
        assert core._rail_settings[-1] is None
        assert [_compensated(sim, i) for i in range(sim.N)] == initial
        assert _history(sim) == history
        np.testing.assert_array_equal(sample.sample_trajectory([0., 1., 3.]), rows)


def test_locked_aliases_translate_one_shared_particle(tmp_path):
    with closing(RailTable(fixture(tmp_path/"locked.trk"))) as table:
        sim = rebound.Simulation()
        sim.G = 0.
        sim.add(x=7.e6, vy=7500.)
        core = NativeContext(sim)
        core.configure_rail(table, 6.6743e-11, [(0, 5.972168e24)], 0., "earth")
        flight = FlightDynamics(sim, Units(1.), {"a": 0, "b": 0}, native=core)
        flight.rigid_offsets_m = {"a": (-4., 0., 0.), "b": (6., 0., 0.)}
        reader = NativeSampler(flight, ["a", "b", "earth"])
        flight.advance_to_boundary(2.)
        times = [0., .3, 2.]
        before = reader.sample_trajectory(times)
        with closing(SealedTrajectory(reader)) as sealed:
            core.rebase(_frame(2., [1.e8, 0., 0.], [0., 0., 0.]))
            shift = np.array([-4., 0., 0., -2., 0., 0.])
            np.testing.assert_allclose(reader.sample(), before[-1]+shift, rtol=0., atol=2.e-9)
            np.testing.assert_array_equal(sealed.sample(times)[0], before)
