"""An editable impulse is a reference, never the default committed engine."""
from contextlib import contextmanager
import math
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_attitude import axes
from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_window import impulse, sample_preview
from the_orbit_game.game.flight_world import FlightWorld, scene_index
from the_orbit_game.maneuvers.burn_fit import burn_timing
from the_orbit_game.maneuvers.model import G0, SCHEMA, parse_plan


BODY = "SC-03"


@contextmanager
def lab():
    level = scene_index()[0]
    level["count"] = 4
    world = FlightWorld(scenes=[level])
    planner = FlightPlanner(world)
    try:
        yield world, planner
    finally:
        planner.close()
        world.close()


def draft(world, mode="auto", *, nodes=None, thrust=12000., request_id="fit"):
    if nodes is None:
        nodes = [impulse("node", 120., [0., 100., 0.], 1200.)]
        nodes[0]["direction"] = dict(mode="frame", frame="RTN", vector=[0., 1., 0.], reference_body_id="earth")
    return dict(command="maneuver.preview", stream_instance_id=world.session_id, request_id=request_id,
        body_id=BODY, reference_body_id="earth", effective_time_s=world.time_s, horizon_s=360., samples=181,
        plan=dict(schema=SCHEMA, id="handle", body_id=BODY, scene_frame=world.axes, segments=nodes),
        burn_fit=dict(mode=mode, thrust_n=thrust))


def review(planner, command):
    response = planner.handle(command)
    assert response.get("queued"), response
    until = time.monotonic()+35
    while time.monotonic()<until:
        for row in planner.poll():
            if row.get("request_id")==command["request_id"] and not row.get("progress"):
                return row
        time.sleep(.005)
    pytest.fail("No powered preview")


def commit(world, planner, result):
    return planner.handle(dict(command="maneuver.commit", body_id=BODY, request_id="commit",
        stream_instance_id=world.session_id, preview_token=result["preview_token"]))


def test_auto_fits_ideal_node_and_executes_only_the_reviewed_burn():
    with lab() as (world, planner):
        initial = world.state_rows().copy()
        command = draft(world)
        result = review(planner, command)
        assert result.get("preview_token"), result.get("error", result.get("review"))
        preview = result["preview"]
        fit = preview["burn_fit"]
        assert command["plan"]["segments"][0]["kind"] == "impulse"
        assert fit["ideal"]["nodes"][0]["time_s"] == 120.
        assert fit["target_delta_v_m_s"] == 100.
        assert not world.flight.executions
        np.testing.assert_array_equal(initial, world.state_rows())
        ideal = fit["ideal"]
        delta = np.subtract(sample_preview(ideal,BODY,120.,"right"),sample_preview(ideal,BODY,120.,"left"))
        assert math.hypot(*delta[3:]) == pytest.approx(100.)
        engine, = fit["plan"]["segments"]
        assert engine["kind"]=="burn" and engine["id"]=="node"
        start = engine["start_s"]
        cutoff = start+engine["duration_s"]
        assert 0. < start < 120. < cutoff
        assert fit["iterations"]>0 and fit["velocity_error_m_s"] < fit["initial_velocity_error_m_s"]
        for t in (start, cutoff):
            np.testing.assert_allclose(sample_preview(preview,BODY,t,"left"),sample_preview(preview,BODY,t,"right"),
                                       rtol=0, atol=1.e-10)
        assert commit(world, planner, result)["ok"]
        execution = world.flight.executions[BODY]
        # The scheduler and preview both normalize serialized direction vectors.
        assert execution.plan == parse_plan(fit["plan"])
        world.step(start)
        assert BODY in world.flight._forces
        world.step(20.)
        assert world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(8000-20.*12000/(1200*G0))
        world.step(360.-world.time_s)
        assert execution.status=="completed" and BODY not in world.flight._forces
        assert 8000-world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(result["review"]["fuel_kg"])
        np.testing.assert_allclose(world.state_rows()[world.bodies[BODY]["index"]],
            sample_preview(preview,BODY,360.), rtol=0, atol=1.e-5)


def test_manual_aim_rejects_stale_attitude_and_follows_live_nose():
    with lab() as (world, planner):
        stale = review(planner, draft(world, "nose"))
        world.point(BODY, [1.,0.,0.], sequence=1)
        assert not commit(world,planner,stale)["ok"]
        result = review(planner, draft(world, "nose", request_id="new"))
        assert result.get("preview_token"), result.get("error")
        fit = result["preview"]["burn_fit"]
        assert fit["velocity_error_m_s"]>50.
        assert commit(world,planner,result)["ok"]
        segment, = world.flight.executions[BODY].plan.segments
        np.testing.assert_allclose(segment.direction.vector, [1.,0.,0.], atol=1.e-12)
        world.step(segment.start_s+2.)
        fuel = world.flight.crafts[BODY].fuel_mass_kg
        world.point(BODY, [0.,1.,0.], sequence=2)
        assert world.flight.crafts[BODY].fuel_mass_kg == fuel
        world.step(1.)
        current = world.flight._forces[BODY]
        np.testing.assert_allclose(current.direction.at(3., (), (), None), -axes(world._attitudes[BODY].q)[:,2],
                                   rtol=0, atol=1.e-10)
        world.step(5.)
        np.testing.assert_allclose(current.direction.at(8., (), (), None), [0.,1.,0.], atol=1.e-12)
        world.step(360.-world.time_s)
        assert world.flight.executions[BODY].status=="completed"
        assert 8000-world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(result["review"]["fuel_kg"])
        assert len(world.flight.nodes)==1


def test_tracking_survives_a_long_manual_burn_without_rewriting_flown_keys():
    with lab() as (world, planner):
        target = dict(kind="body", id="earth")
        world.point(BODY, tracking=target, sequence=1)
        result = review(planner, draft(world, "nose"))
        assert commit(world, planner, result)["ok"]
        execution = world.flight.executions[BODY]
        segment, = execution.plan.segments
        world.step(segment.start_s+2.)
        flown = tuple(k for k in execution.plan.segments[0].direction.keys if k[0] < 2.)
        assert flown
        for _ in range(300):
            world.step_ticks(1)
        assert world._attitudes[BODY].tracking == target
        current = execution.plan.segments[0]
        assert current.direction.keys[:len(flown)] == flown
        np.testing.assert_allclose(current.direction.at(17., (), (), None),
                                   -axes(world._attitudes[BODY].q)[:, 2], atol=1.e-9)
        world.step(segment.end_s-world.time_s+1.)
        assert execution.status == "completed" and world._attitudes[BODY].tracking == target
        assert 8000-world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(result["review"]["fuel_kg"])


def test_duplicate_fit_requests_and_insufficient_time_do_not_arm_impulses():
    with lab() as (world,planner):
        assert not planner.handle(draft(world, thrust=0.))["ok"]
        command = draft(world, thrust=1., request_id="too-long")
        result = review(planner,command)
        assert not result["ok"] and result["code"]=="time_coverage" and not result.get("preview_token")
        assert not planner.handle(command)["ok"] and not world.flight.executions


def test_multi_node_correction_preserves_ids_and_accounts_for_mass_changes():
    with lab() as (world,planner):
        nodes = [impulse(f"node{i}", t, [0.,40.,0.], 1200.) for i,t in enumerate([30.,140.,240.])]
        result = review(planner,draft(world, nodes=nodes))
        assert result.get("preview_token"), result.get("error")
        fit = result["preview"]["burn_fit"]
        burns = fit["plan"]["segments"]
        assert fit["iterations"] > 0
        assert fit["position_error_m"] < fit["initial_position_error_m"]
        assert [s["id"] for s in burns] == [s["id"] for s in nodes]
        mass = 12000.
        delivered = 0.
        for i,burn in enumerate(burns):
            used = 12000.*burn["duration_s"]/(1200.*G0)
            dv = -1200.*G0*math.log1p(-used/mass)
            if not i:
                assert dv == pytest.approx(40.)
            delivered += dv
            duration, center = burn_timing(mass,1200.,12000.,dv)
            assert burn["start_s"]+center == pytest.approx(nodes[i]["start_s"])
            assert center > duration/2
            mass -= used
        assert delivered == pytest.approx(fit["delivered_delta_v_m_s"])
        assert result["review"]["fuel_kg"] == pytest.approx(12000.-mass)
        assert commit(world, planner, result)["ok"]
        world.step(360.)
        assert world.flight.crafts[BODY].fuel_mass_kg == pytest.approx(mass-4000.)
