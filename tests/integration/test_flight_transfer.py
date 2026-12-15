"""Direct transfers use ordinary Flight snapshots, revisions and confirmation."""
from contextlib import closing
import asyncio
import json
import math
import os
from pathlib import Path
import shutil
import time

import numpy as np
import pytest

from the_orbit_game.game.flight_planner import FlightPlanner
from the_orbit_game.game.flight_session import FlightStep
from the_orbit_game.game.flight_world import FlightWorld
from the_orbit_game.game.transfer_geometry import DAY, elements
from the_orbit_game.runtime.paths import runtime_paths


@pytest.mark.parametrize("tour",[False,True])
def test_godot_transfer_panel(tmp_path,tour):
    from the_orbit_game.game import godot_binary
    from the_orbit_game.game.flight_session import LocalFlight
    root = Path(__file__).resolve().parents[2]
    stage = shutil.copytree(root/"src/frontend/godot",tmp_path/"project",ignore=shutil.ignore_patterns(".godot"))
    script = "flight_tour.gd" if tour else "flight_transfer.gd"
    shutil.copyfile(root/"tests/godot"/script,stage/"journey.gd")
    paths = runtime_paths()
    if not all((paths.ephemeris_root/"kernels"/name).is_file() for name in ("de440.bsp","naif0012.tls")):
        assert (stage/"flight/transfer_panel.gd").is_file()
        return

    async def play():
        host = LocalFlight(tmp_path,data_root=tmp_path)
        scenes = ["journey"]
        if (paths.ephemeris_root/"kernels/jup365.bsp").is_file():
            scenes += ["jovian"]
            if all((paths.ephemeris_root/"kernels"/k).is_file() for k in ("sat441.bsp","plu060.bsp")):
                scenes += ["expedition"]
        env = {**os.environ, **await host.start(), "XDG_DATA_HOME":str(tmp_path/"data"),
               "TEST_TOURS":",".join(scenes)}
        child = await asyncio.create_subprocess_exec(
            godot_binary(), "--headless", "--path", str(stage), "--script","res://journey.gd",
            env=env, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        try:
            out, _ = await asyncio.wait_for(child.communicate(),540 if tour else 120)
            marker = b"TOURS_PASSED" if tour else b"TRANSFER_CHECK true"
            assert child.returncode==0 and marker in out and b"ERROR:" not in out, out.decode()
            if tour:
                assert all(f"TOUR_CHECK {name} ".encode() in out for name in scenes)
                assert all(f"TOUR_LIVE {name} ".encode() in out for name in scenes if name!="journey")
        finally:
            if child.returncode is None:
                child.terminate()
                await child.wait()
            await host.close()
    asyncio.run(play())


def send(planner, key, name, **fields):
    req = dict(command=name, request_id=key, stream_instance_id=planner.world.session_id,
               body_id="SC-01", **fields)
    first = planner.handle(req)
    if not first.get("queued"):
        return first
    deadline = time.monotonic()+95.
    while time.monotonic()<deadline:
        for result in planner.poll():
            if result.get("request_id")==key and not result.get("progress"):
                return json.loads(json.dumps(result, allow_nan=False))
        time.sleep(.01)
    pytest.fail(f"{name} did not finish")


def step(world, duration):
    action = FlightStep(world, "test", duration)
    while not action.reason:
        action.advance(world)
    assert action.reason == "completed"


def propose(planner, request_id, target, days, **options):
    world = planner.world
    draft = send(planner,request_id,"flight.transfer",target_body_id=target,wait_days=0.,
                 flight_days=days,**options)
    assert draft["ok"] and "preview_token" not in draft, draft
    goal = draft["constraint"]
    replace = goal["replan"]
    plan = dict(schema="the_orbit_game.maneuver-plan.v1", id="test", body_id="SC-01",
                revision=2 if replace else 1, scene_frame=world.flight.units.frame, segments=draft["segments"])
    return dict(plan=plan, target_body_id=target, constraint=goal, replace_active=replace,
                effective_time_s=world.time_s+(30. if replace else 0.),
                horizon_s=goal["review_end_s"]-world.time_s, reference_body_id="earth")


def approved(planner, key, fields):
    result = send(planner,key,"maneuver.preview",**fields)
    assert result["ok"],result.get("error")
    assert not result["review"]["failures"],result["review"]
    assert result["preview_token"]
    return result


def test_direct_transfer_physics():
    # Raw kernels are optional and absent from Gitless bundles. In that
    # installation exercise the explicit admission error instead of skipping.
    root = runtime_paths().ephemeris_root/"kernels"
    if not all((root/name).is_file() for name in ("de440.bsp","naif0012.tls")) and not (
            runtime_paths().temp_root/"ephemeris"/"rails"/"journey-730-20260521.trk").exists():
        with pytest.raises(ValueError, match="远航需要已校验"):
            FlightWorld("journey")
        return
    with closing(FlightWorld("journey")) as world, closing(FlightPlanner(world)) as planner:
        assert world.end_s == 730*DAY
        windows = send(planner,"scan","flight.transfer_windows",target_body_id="mars", altitude_m=300000.,
                       wait_days=[0.,165.,500.], flight_days=[310.])
        assert windows["ok"], windows
        row, = windows["rows"]
        assert row[1]["status"]=="estimate" and row[2]["status"]=="coverage"
        assert row[1]["delta_v_m_s"] < row[0]["delta_v_m_s"]
        free = propose(planner,"free","moon",2.5,arrival_kind="return")
        assert len(free["plan"]["segments"])==1
        result = approved(planner,"back",free)
        assert abs(result["review"]["earth_altitude_m"]-400000.)<5000.
        assert not send(planner,"short","maneuver.preview",**dict(free,horizon_s=100.))["ok"]
        assert not world.flight.executions
        custom = dict(altitude_m=100000., energy_m2_s2=-1.24e6, inclination_deg=35.,
                      path_angle_deg=2., correction_fraction=.6)
        first = propose(planner,"moon","moon",3.5,**custom)
        assert [s["id"] for s in first["plan"]["segments"]]==["injection","correction","insertion"]
        result = approved(planner,"full",first)
        a = result["review"]["arrival"]
        assert abs(a["inclination_deg"]-35.)<.05 and abs(a["path_angle_deg"]-2.)<.05
        mismatch = dict(first,constraint=dict(first["constraint"],inclination_deg=51.))
        denied = send(planner,"different","maneuver.preview",**mismatch)
        assert not denied.get("preview_token") and denied["review"]["failures"]
        result = approved(planner,"again",first)
        assert send(planner,"commit","maneuver.commit",preview_token=result["preview_token"])["ok"]
        step(world, DAY)
        balance = world.flight.crafts["SC-01"].fuel_mass_kg
        assert 0 < balance < 8000.
        remaining = (first["constraint"]["arrival_s"]-world.time_s-30.)/DAY
        new = propose(planner,"update","moon",remaining,replan=True,**custom)
        assert [s["id"] for s in new["plan"]["segments"]]==["correction","insertion"]
        update = approved(planner,"revision",new)
        assert send(planner,"replace","maneuver.update",preview_token=update["preview_token"])["ok"]
        assert world.flight.crafts["SC-01"].fuel_mass_kg==balance
        assert world.flight.executions["SC-01"].plan.revision==1
        step(world,new["constraint"]["arrival_s"]-world.time_s)
        assert world.flight.executions["SC-01"].plan.revision==2
        assert world.bodies["SC-01"]["primary"]=="moon"
        state = np.array(world.flight._orbital_state("SC-01","moon",world.time_s))
        moon = world.bodies["moon"]
        actual = elements(state,moon["mu"],moon["radius"])
        assert abs(actual["energy_m2_s2"]+1.24e6)<1240.
        assert abs(actual["inclination_deg"]-35.)<.05
        assert abs(actual["path_angle_deg"]-2.)<.05
        assert math.isclose(world.flight.crafts["SC-01"].fuel_mass_kg,update["review"]["remaining_kg"],abs_tol=1.e-5)


def test_interplanetary_capture_and_flyby():
    paths = runtime_paths()
    if not all((paths.ephemeris_root/"kernels"/name).is_file() for name in ("de440.bsp","naif0012.tls")):
        with closing(FlightWorld()) as world, closing(FlightPlanner(world)) as planner:
            assert send(planner,"missing","flight.transfer",target_body_id="mars")["code"]=="time_coverage"
        return
    with closing(FlightWorld("journey")) as w, closing(FlightPlanner(w)) as p:
        fly = propose(p,"venus","venus",150.,arrival_kind="flyby",altitude_m=500000.)
        result = approved(p,"fly",fly)
        assert abs(result["review"]["encounter_altitude_m"]-500000.)<5000.
        # Use the ordinary paused step to reach the departure window.
        step(w,165*DAY)
        assert not send(p,"expired","maneuver.commit",preview_token=result["preview_token"])["ok"]
        cmd = propose(p,"mars","mars",310.,altitude_m=300000.,reserve_kg=500.)
        result = approved(p,"capture",cmd)
        assert result["review"]["arrival"]["energy_m2_s2"]<0
        assert abs(result["review"]["arrival"]["altitude_m"]-300000.)<5000.
        assert send(p,"start","maneuver.commit",preview_token=result["preview_token"])["ok"]
        step(w,cmd["constraint"]["arrival_s"]-w.time_s+1.)
        assert w.bodies["SC-01"]["primary"]=="mars"
        r,v = w.flight._orbital_state("SC-01","mars",w.time_s)
        assert abs(math.hypot(*r)-w.bodies["mars"]["radius"]-300000.)<5000.
        assert w.flight.crafts["SC-01"].fuel_mass_kg==pytest.approx(result["review"]["remaining_kg"])


def test_destination_only_flight_and_revision():
    """No leg, intermediate date, departure vector, or flyby side supplied."""
    paths = runtime_paths()
    kernels = ("de440.bsp","naif0012.tls","jup365.bsp","sat441.bsp","plu060.bsp")
    if not all((paths.ephemeris_root/"kernels"/name).is_file() for name in kernels):
        if not (paths.temp_root/"ephemeris/rails/expedition-2026-05-22.trk").is_file():
            with pytest.raises(ValueError,match="远航需要已校验"):
                FlightWorld("expedition")
        return
    with closing(FlightWorld("expedition")) as w, closing(FlightPlanner(w)) as p:
        assert w.bodies["jupiter"]["primary"]=="sun" and "jupiter_barycenter" not in w.bodies
        assert w.bodies["europa"]["primary"]=="jupiter"
        params = dict(auto_route=True,target_body_id="mars",min_days=150.,max_days=1200.,
                      arrival_kind="flyby",altitude_m=500000.,min_assists=2,max_assists=3)
        assert not send(p,"broke","flight.transfer_windows",**params,reserve_kg=7999.)["ok"]
        one = send(p,"restricted","flight.transfer_windows",**dict(params,min_assists=1,max_assists=1),
                   allowed_bodies=["venus"])
        assert one["ok"] and all([leg["id"] for leg in r["route"]]==["venus","mars"] for r in one["routes"])
        first = send(p,"automatic","flight.transfer",**params)
        assert first["ok"] and "preview_token" not in first and first["edges_examined"]>0,first
        assert not w.flight.executions and w.time_s==0.
        def proposal(out, rev):
            c = out["constraint"]
            return dict(plan=dict(schema="the_orbit_game.maneuver-plan.v1",id="auto",body_id="SC-01",
                        scene_frame=w.flight.units.frame,revision=rev,segments=out["segments"]),
                        target_body_id="mars",constraint=c,effective_time_s=w.time_s+(30. if rev>1 else 0.),
                        horizon_s=c["review_end_s"]-w.time_s,replace_active=rev>1)
        fields = proposal(first,1)
        cases = first["constraint"]["encounters"]
        assert 3<=len(cases)<=4 and cases[-1]["id"]=="mars"
        changed = json.loads(json.dumps(fields))
        angle = changed["constraint"]["encounters"][0]["b_angle_deg"]
        changed["constraint"]["encounters"][0]["b_angle_deg"] = math.remainder(angle+30.,360.)
        rejected = send(p,"bad-angle","maneuver.preview",**changed)
        assert not rejected.get("preview_token") and rejected["review"]["failures"]
        ready = approved(p,"initial",fields)
        assert len(ready["review"]["encounters"])==len(cases)
        assert send(p,"accept","maneuver.commit",preview_token=ready["preview_token"])["ok"]
        step(w,31*DAY)
        fuel = w.flight.crafts["SC-01"].fuel_mass_kg
        revision = send(p,"resume","flight.transfer",resume_tour=True)
        assert revision["ok"],revision
        assert [e["time_s"] for e in revision["constraint"]["encounters"]]==[e["time_s"] for e in cases]
        checked = approved(p,"recheck",proposal(revision,2))
        assert send(p,"revise","maneuver.update",preview_token=checked["preview_token"])["ok"]
        assert w.flight.crafts["SC-01"].fuel_mass_kg==fuel and w.flight.executions["SC-01"].plan.revision==1
        for event in checked["review"]["encounters"]:
            step(w,event["time_s"]-w.time_s)
            k = event["id"]
            r,_ = w.flight._orbital_state("SC-01",k,w.time_s)
            assert abs(math.hypot(*r)-w.bodies[k]["radius"]-event["altitude_m"])<5000.
        assert w.flight.executions["SC-01"].plan.revision==2
        assert w.flight.crafts["SC-01"].fuel_mass_kg==pytest.approx(checked["review"]["remaining_kg"])
