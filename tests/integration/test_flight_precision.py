"""Differential navigation at 1, 5 and 30 AU with the actual Rail and Jolt."""
from contextlib import closing
import json
import math
import struct
import time

import numpy as np
import pytest

from the_orbit_game.game import flight_world
from the_orbit_game.game.flight_attitude import axes, product, rotation
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.maneuvers.model import parse_plan
from the_orbit_game.maneuvers.native import NativeSampler, SealedTrajectory
from the_orbit_game.maneuvers.preview import restore
from the_orbit_game.streams.rail_table import RailTable


PRIMARIES = ("earth", "jupiter_barycenter", "neptune_barycenter")
PAIR = ("SC-01", "SC-02")
ROTATIONS = {
    "along-y": rotation([0, 0, 1], 0),
    "along-x": rotation([0, 0, 1], -math.pi/2),
    "oblique": rotation([1, 2, -3], 1.113),
}


def _pair_world(monkeypatch, primary, orientation, lateral_m=0.):
    """Change the fixture's deployment, never the integration or contact code."""
    scene = flight_world.scene_index()[0]
    scene.update(primary=primary, focus=primary, reference=primary, count=2)
    scene["pair"]["tilt_deg"] = 0.
    monkeypatch.setattr(flight_world, "scene_index", lambda: [scene])
    deploy = flight_world.deploy
    turn = ROTATIONS[orientation]
    matrix = axes(turn)

    def rotated(*args, **kwargs):
        bodies, ships, poses = deploy(*args, **kwargs)
        for ship in ships:
            # The origin follows the initial primary tangent. Adding the
            # deployment to SSB before rotation would erase the test offsets.
            state = np.array(ship["state"], dtype=np.float64)
            key = ship["body_id"]
            if key == PAIR[0]:
                state[2] += lateral_m
            ship["state"] = np.concatenate((matrix @ state[:3], matrix @ state[3:]))
            pose = poses[key]
            pose.q = product(turn, pose.q)
            pose.goal = pose.q.copy()
        return bodies, ships, poses

    monkeypatch.setattr(flight_world, "deploy", rotated)
    return flight_world.FlightWorld()


@pytest.mark.parametrize("primary", PRIMARIES)
@pytest.mark.parametrize("orientation", ROTATIONS)
def test_coast_relative_chord(monkeypatch, primary, orientation):
    """A short analytic check independent of the integrator's sampled tracks."""
    with closing(_pair_world(monkeypatch, primary, orientation)) as world:
        center = world.bodies[primary]
        np.testing.assert_allclose(world.state_rows()[center["index"]], 0., atol=1e-10)
        radius = center["radius"] + world.scene["pair"]["altitude_km"]*1000
        omega = math.sqrt(center["mu"]/radius**3)
        half_angle = world.scene["pair"]["separation_m"]/(2*radius)
        chord = 2*radius*math.sin(half_angle)
        length = sum(world.bodies[k]["extent"] for k in PAIR)
        for t in (0., 1., 10., 60.):
            if t:
                world.step(t - world.time_s)
            p = world.proximity(*PAIR)
            # In the second port's static frame, +Y was initially radial and
            # +Z prograde. The two-body chord rotates through omega*t. The
            # short horizon bounds third-body tidal effects in this fixture.
            angle = omega*t + half_angle
            expected = [0., chord*math.sin(angle), chord*math.cos(angle) - length]
            actual = [*p["offset_m"], p["gap_m"]]
            tolerance = 1e-7 if not t else 5e-6
            np.testing.assert_allclose(actual, expected, rtol=0., atol=tolerance)
            np.testing.assert_allclose([*p["drift_m_s"], p["closing_m_s"]],
                                       [0., omega*chord*math.cos(angle), omega*chord*math.sin(angle)],
                                       rtol=0., atol=5e-8)
        assert not world.events and not world.flight.executions


def _preview(planner, own, target, correction):
    world = planner.world
    plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="close", name="Translation",
                revision=1, body_id=own, scene_frame=world.axes, segments=[])
    request = dict(command="maneuver.preview", request_id="preview", stream_instance_id=world.session_id,
                   body_id=own, target_body_id=target, reference_body_id=world.scene["primary"],
                   effective_time_s=world.time_s, horizon_s=8., samples=65, port_mm_s=correction, plan=plan)
    result = planner.handle(request)
    assert result.get("queued"), result
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        for packet in planner.poll():
            if packet.get("request_id") == "preview" and not packet.get("progress"):
                assert packet.get("preview_token"), packet.get("error", packet.get("review"))
                return packet
        time.sleep(.005)
    pytest.fail("Timed out waiting for isolated port preview")


def _approach(world, own, target, *, preserve_lateral=False):
    with closing(FlightPlanner(world)) as planner:
        initial = world.proximity(own, target)
        fuel = world.flight.crafts[own].fuel_mass_kg
        correction = initial["suggested_mm_s"]
        if preserve_lateral:
            correction[0] = 0.
        preview = _preview(planner, own, target, correction)
        hit = preview["review"]["contact"]
        assert hit and hit["shapes"] == ["A1", "A1"] and set(hit["bodies"]) == set(PAIR)
        assert world.flight.crafts[own].fuel_mass_kg == fuel
        assert not world.locked and not world.events
        confirmation = planner.handle(dict(command="maneuver.commit", request_id="commit",
                                           stream_instance_id=world.session_id, body_id=own,
                                           preview_token=preview["preview_token"]))
        assert confirmation["ok"], confirmation
        assert world.flight.crafts[own].fuel_mass_kg < fuel
        world.arm_lock(own, target)
        for _ in range(160):
            # Inspect the lock decision at its exact transaction boundary,
            # before a declined capture continues on the next interval.
            world.step_window(world.time_s+.05)
            if world.events:
                break
        event, = world.events
        assert event["source"] == "Jolt" and event["shapes"] == hit["shapes"]
        # At 60 mm/s, 0.25 ms corresponds to about 15 micrometres of travel.
        assert event["time_s"] == pytest.approx(hit["time_s"], abs=.00025)
        return event


@pytest.mark.parametrize("primary", PRIMARIES)
@pytest.mark.parametrize("orientation", ROTATIONS)
def test_oriented_preview_commit_and_capture(monkeypatch, primary, orientation):
    with closing(_pair_world(monkeypatch, primary, orientation)) as world:
        own, target = PAIR[::-1] if orientation == "along-x" else PAIR
        event = _approach(world, own, target)
        assert event["kind"] == "locked" and world.locked[own] == target
        world.step(1.)
        p = world.proximity(own, target)
        assert p["locked"] and abs(p["gap_m"]) < 5e-6
        # The suggested translation is first order. Tidal shear during the
        # approach leaves a real micrometre-scale radial component.
        assert math.hypot(*p["offset_m"]) < 15e-6
        assert world.flight.sim.N == 1 and len(world.flight.crafts) == 2


@pytest.mark.parametrize("primary", PRIMARIES)
@pytest.mark.parametrize("lateral_m,expected", [(0.01995, "locked"), (0.02005, "contact")])
def test_capture_fifty_micrometres_either_side_of_limit(monkeypatch, primary, lateral_m, expected):
    with closing(_pair_world(monkeypatch, primary, "oblique", lateral_m)) as world:
        assert world.scene["capture"]["offset_m"] == .020
        event = _approach(world, *PAIR, preserve_lateral=True)
        assert event["kind"] == expected
        assert not world.stopped
        if expected == "contact":
            assert "横向偏心" in event["reason"] and not world.locked
        p = world.proximity(*PAIR)
        lateral = math.hypot(*p["offset_m"])
        assert lateral == pytest.approx(lateral_m, abs=5e-6)
        # Sphere contact with a transverse offset occurs after plane crossing.
        span = sum(world.bodies[k]["port"]["radius_m"] for k in PAIR)
        assert p["gap_m"] == pytest.approx(math.sqrt(span**2-lateral**2)-span, abs=5e-6)


@pytest.mark.parametrize("primary", PRIMARIES)
def test_day_coast_against_independently_restored_partition(monkeypatch, primary):
    """Integration-only drift check. The long coast deliberately omits Jolt sweeps."""
    with closing(_pair_world(monkeypatch, primary, "oblique")) as world:
        end = world.end_s
        assert end == 86400.
        alternate, table = restore(world.service.snapshot())
        try:
            alternate.advance(43123.456)
            alternate.advance(end)
            expected = NativeSampler(alternate, PAIR).sample()
        finally:
            table.close()
        world.flight.advance(end)
        rows = world.state_rows()
        a, b = (rows[world.bodies[k]["index"]] for k in PAIR)
        difference = (a-b) - (expected[0]-expected[1])
        assert math.hypot(*difference[:3]) < .0002
        assert math.hypot(*difference[3:]) < 2e-7
        primary_row = rows[world.bodies[primary]["index"]]
        for craft in (a, b):
            altitude = math.dist(craft[:3], primary_row[:3]) - world.bodies[primary]["radius"]
            assert altitude == pytest.approx(420000., abs=2000.)


def test_neptune_synthetic_year_of_inertial_translation(tmp_path, monkeypatch):
    """Two-body control at 30 AU. This is not a one-year DE440 ephemeris."""
    scene = next(s for s in flight_world.scene_index() if s["id"] == "neptune")
    primary = scene["primary"]
    with closing(RailTable(flight_world.level_file(scene["rail"]))) as table:
        header = dict(table.header)
        center = next(body for body in table.bodies if body["body_id"] == primary)
    year = 365.25*86400.
    header.update(source={"test": "uniform translation"}, body_count=1, bodies=[center],
                  frame_count=2, sample_dt_seconds=year, t_end_seconds=year, duration_seconds=year)
    data = json.dumps(header).encode()
    start = np.array([4.5e12, -1.e11, 1.e11, -10., 5400., 2.])
    end = start.copy()
    end[:3] += year*start[3:]
    path = tmp_path / "uniform.trk"
    path.write_bytes(b"TOG_TRK2" + struct.pack("<I", len(data)) + data + np.array([start,end], dtype="<f8").tobytes())
    with closing(RailTable(path)) as table:
        scene.update(coverage_s=year, count=2, sha256=table.descriptor.to_dict()["sha256"])
    monkeypatch.setattr(flight_world, "scene_index", lambda: [scene])
    monkeypatch.setattr(flight_world, "level_file", lambda name: path)
    with closing(flight_world.FlightWorld("neptune")) as world:
        r = center["radius"] + scene["pair"]["altitude_km"]*1000
        rate = math.sqrt(world.bodies[primary]["mu"] / r**3)
        theta = scene["pair"]["separation_m"]/r
        chord = 2*r*math.sin(theta/2)
        for t in (year/12, year/2, year):
            world.flight.advance(t)
            origin, a, b = world.state_rows()
            np.testing.assert_array_equal(origin, np.zeros(6))
            angle = rate*t+theta/2
            expected = chord*np.array([-math.sin(angle), math.cos(angle), 0.])
            np.testing.assert_allclose(b[:3]-a[:3], expected, rtol=0., atol=.0001)


@pytest.mark.parametrize("burner", PAIR)
@pytest.mark.parametrize("separation", [30., 1.e7])
def test_differential_thrust_matches_independent_particles(monkeypatch, burner, separation):
    """Compare the relative layout to two ordinary inertial IAS15 particles."""
    scene = next(s for s in flight_world.scene_index() if s["id"] == "neptune")
    scene["count"] = 2
    scene["pair"]["separation_m"] = separation
    monkeypatch.setattr(flight_world, "scene_index", lambda: [scene])
    with closing(flight_world.FlightWorld("neptune")) as world:
        local = world.flight
        reference, table = restore(world.service.snapshot())
        with closing(table):
            # Convert the follower to an independent inertial particle before
            # integration. Both cases see exactly the same ephemeris and fuel.
            p = reference.sim.particles[reference.body_indices[PAIR[0]]]
            a = world.state_rows()[world.bodies[PAIR[0]]["index"]]
            reference.bind_pair(None)
            p.x, p.y, p.z, p.vx, p.vy, p.vz = a
            reference.sim.reset_integrator()
            reference.bind()
            plan = parse_plan(dict(schema="the_orbit_game.maneuver-plan.v1", id="check", revision=1,
                body_id=burner, scene_frame=world.axes, segments=[
                    dict(id="prograde", kind="burn", duration_s=10., start_s=0., isp_s=1200.,
                         thrust_curve=[dict(t_s=t, thrust_n=1500.) for t in (0.,10.)],
                         direction=dict(mode="frame", frame="RTN", vector=[0.,1.,0.],
                                        reference_body_id=scene["primary"])),
                    dict(id="correction", kind="impulse", duration_s=0., start_s=11., isp_s=1200.,
                         delta_v_m_s=.3, direction=dict(mode="frame", frame="RTN", vector=[0.,0.,1.],
                             reference_body_id=next(key for key in PAIR if key != burner)))]))
            for flight in (local, reference):
                flight.schedule(plan, 0.)
                flight.advance_to_boundary(8.)
            reader = NativeSampler(local, PAIR)
            times = [0., 2.1, 4.75, 8.]
            rows = reader.sample_trajectory(times)
            relative = reader.sample_trajectory(times, pair_frame=True)
            np.testing.assert_array_equal(relative[:, 1], np.zeros((len(times), 6)))
            np.testing.assert_allclose(relative[:, 0], rows[:, 0]-rows[:, 1], rtol=0., atol=1.e-8)
            with closing(SealedTrajectory(reader)) as sealed:
                np.testing.assert_array_equal(sealed.sample(times)[0], rows)
                np.testing.assert_allclose(rows, NativeSampler(reference, PAIR).sample_trajectory(times),
                                           rtol=0., atol=1.e-7)
                for flight in (local, reference):
                    flight.advance(20.)
                np.testing.assert_array_equal(sealed.sample(times)[0], rows)
            np.testing.assert_allclose(reader.sample(), NativeSampler(reference, PAIR).sample(), rtol=0., atol=1.e-7)
            for key in PAIR:
                np.testing.assert_allclose(local.state(key, 20.), reference.state(key, 20.), rtol=0., atol=1.e-7)
                assert local.crafts[key].fuel_mass_kg == reference.crafts[key].fuel_mass_kg


def test_pair_contact_keeps_submillimetre_clearance_far_from_deployment(monkeypatch):
    """Translate the formation another 30 AU and close a 0.2 mm axial gap."""
    with closing(_pair_world(monkeypatch, "neptune_barycenter", "along-x")) as world:
        follower, anchor = (world.flight.sim.particles[world.flight.body_indices[key]] for key in PAIR)
        anchor.x, anchor.y, anchor.z = 4.5e12, 1.e11, 0.
        follower.x, follower.y, follower.z = -29.6002, 0., 0.
        follower.vx, follower.vy, follower.vz = .001, 0., 0.
        world.flight.sim.reset_integrator()
        world.flight.bind()
        assert world.proximity(*PAIR)["gap_m"] == pytest.approx(.0002, abs=1.e-12)
        world.arm_lock(*PAIR)
        world.step(.4)
        event, = world.events
        assert event["kind"] == "locked" and event["source"] == "Jolt"
        assert event["time_s"] == pytest.approx(.2, abs=.0001)
        assert abs(world.proximity(*PAIR)["gap_m"]) < 1.e-7
