"""Long burns through explicit tangent changes and dynamic reference transitions."""
from contextlib import ExitStack
import math

import numpy as np
import pytest

from the_orbit_game.maneuvers.model import parse_plan, G0
from the_orbit_game.maneuvers.native import NativeSampler, SealedTrajectory
from the_orbit_game.maneuvers.preview import calculate, restore
from tests.native.test_orbital_p5 import scene
from tests.unit.test_native_maneuvers import definition


def _burns(mode):
    directions = {
        "target": dict(mode="target", point_m=[-4.e7, 1.8e7, 3.e6]),
        "RTN": dict(mode="frame", frame="RTN", reference_body_id="earth", vector=[.3, 1., .2]),
        "VNB": dict(mode="frame", frame="VNB", reference_body_id="ship_1", vector=[1., .2, .1]),
    }
    modes = ["RTN", "VNB", "target"] if mode == "switch" else [mode]
    plan = definition()
    plan["segments"] = []
    duration = 5400./len(modes)
    for i, key in enumerate(modes):
        segment = definition(duration=duration, direction=directions[key])["segments"][0]
        segment.update(id=key, start_s=i*duration,
                       thrust_curve=[dict(t_s=t*duration, thrust_n=f) for t, f in ((0., 4.), (.5, 8.), (1., 4.))])
        plan["segments"].append(segment)
    return plan


@pytest.mark.parametrize("mode", ["target", "RTN", "VNB", "switch"])
def test_long_burn_translating_origins_and_midburn_restore(tmp_path, mode):
    with ExitStack() as stack:
        original, table, source = scene(tmp_path, count=2, policy="single-v1", hermite=True)
        stack.callback(table.close)
        p, anchor = original.sim.particles
        p.xyz = np.subtract(p.xyz, anchor.xyz)
        p.vxyz = np.subtract(p.vxyz, anchor.vxyz)
        original.bind_pair(("ship", "ship_1"))
        views = ["ship", "ship_1", "earth", "@pair_delta"]
        # Parse the identical serialized command on each side. Re-normalizing
        # only the preview input can change a direction by one ULP.
        plan = _burns(mode)
        preview = calculate({**source, **original.snapshot()}, dict(command="maneuver.preview", purpose="confirm",
            effective_time_s=0., plan=plan, required_body_ids=views, samples=19, horizon_s=5400.))
        assert preview["complete"] and not original.executions
        original.schedule(parse_plan(plan), 0.)

        def clone(flight):
            snap = flight.snapshot()
            snap["rail"] = {**source["rail"], "inertial_origin": flight.native._rail_settings[-1]}
            copy, rail = restore(snap)
            stack.callback(rail.close)
            return copy

        moving = clone(original)
        resumed = None
        errors, speed_errors, fuel_errors, thrust_errors = [], [], [], []
        for end in range(300, 5401, 300):
            for flight in (original, moving, resumed):
                if flight is None:
                    continue
                while flight.sim.t < end:
                    flight.advance_to_boundary(end)
            if end in (600, 2100, 3900):
                assert moving._forces["ship"].kind == "burn"
                old = SealedTrajectory(NativeSampler(moving, views))
                try:
                    before = old.sample([end-10., end])[0]
                    moving.native.rebase(dict(kind="linear-v1", body_id="probe", epoch_s=end-30.,
                        position_ssb_m=[1.1e8+end*2.e4, -2.e8, 4.e6], velocity_ssb_m_s=[7500., -4400., end*.1],
                        revision=end))
                    np.testing.assert_array_equal(before, old.sample([end-10., end])[0])
                finally:
                    old.close()
            if end == 2400:
                resumed = clone(moving)
            reference = NativeSampler(original, views).sample()
            index = end//300
            assert preview["times_s"][index] == end
            np.testing.assert_array_equal(reference, [
                [*preview["tracks_m"][body][index], *preview["velocities_m_s"][body][index]] for body in views])
            for flight in (moving, resumed):
                if flight is None:
                    continue
                shifted = NativeSampler(flight, views).sample()
                # Compare position and velocity relative to the same physical
                # Earth, plus the independently integrated pair displacement.
                for a, b in ((reference[0]-reference[2], shifted[0]-shifted[2]),
                             (reference[3], shifted[3])):
                    errors.append(math.dist(a[:3], b[:3]))
                    speed_errors.append(math.dist(a[3:], b[3:]))
                fuel_errors.append(abs(original.crafts["ship"].fuel_mass_kg-flight.crafts["ship"].fuel_mass_kg))
                if end < 5400:
                    def acceleration(f):
                        return f.thrust_accelerations(end, lambda key: f.state(key, end), 1.)["ship"]
                    thrust_errors.append(math.dist(acceleration(original), acceleration(flight)))
        assert moving.status() == original.status() == resumed.status() == preview["crafts"]
        assert original.crafts["ship"].fuel_mass_kg == pytest.approx(100.-5400.*6./(300.*G0), abs=1.e-10)
        assert moving.events == original.events == resumed.events
        assert len(moving.nodes) == len(original.nodes)
        for a, b in zip(original.nodes, moving.nodes, strict=True):
            assert a["node_id"] == b["node_id"]
            assert math.dist(a["direction_inertial"], b["direction_inertial"]) < 1.e-10
        print(mode, "max position m", max(errors), "speed m/s", max(speed_errors),
              "fuel kg", max(fuel_errors), "thrust m/s^2", max(thrust_errors))
        assert max(errors) < .1
        assert max(speed_errors) < 1.e-4
        assert max(fuel_errors) < 1.e-10
        assert max(thrust_errors) < 1.e-10
