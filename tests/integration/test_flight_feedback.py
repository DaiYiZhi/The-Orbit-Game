"""Only trusted modules publish conditions. The flight socket can only observe them."""
import asyncio
from dataclasses import replace

from aiohttp import ClientSession, WSMsgType
import numpy as np
import pytest

from the_orbit_game.game import flight_session
from the_orbit_game.game.flight_feedback import COMMAND, SCHEMA
from the_orbit_game.runtime.state_frame import KinematicFrame
from the_orbit_game.ship_feedback import Condition
from tests.integration.test_flight_benchmark import command, session_at


def test_on_demand_feedback_preserves_orbits_and_kinematic_credit(tmp_path):
    with session_at(tmp_path, "stress") as session:
        world = session.world
        session.dirty = False
        session.outstanding = world.frame
        feed = session.feedback
        original = session.frame()
        assert not feed._catalogs and not feed._store._states
        state = world.state_rows().copy()
        before = (world.time_s, world.frame, world.motion_revision, world.service.context_revision)
        assert session.catalogue()["ship_feedback"]["schema"] == SCHEMA
        def query(key, **fields):
            return command(session, COMMAND, body_id=key, **fields)["feedback"]
        first = query("SC-37")
        assert first["mode"]=="snapshot" and first["sequence"]==0
        assert first["parts"] == [dict(part_id="hull", name="船体", status="unknown", integrity=None)]
        assert feed.capture("SC-37").catalog is feed.capture("SC-2000").catalog
        assert "port.main" in feed.capture("SC-01").catalog.ids
        cursor = dict(after=0, catalog_revision=first["catalog_revision"])
        feed.report_conditions(feed.capture("SC-37"), (Condition("hull","damaged",.75),))
        assert query("SC-37", **cursor)["changes"][0]["condition"]["integrity"] == .75
        assert query("SC-2000", **cursor)["changes"] == []
        assert query("SC-37", after=1, catalog_revision="other")["reset"]
        assert query("SC-37", after=9, catalog_revision=first["catalog_revision"])["reset"]
        for fields in ({"after":1}, {"parts":[]}, {"changes":[]}, {"integrity":0.}, {"after":True, "catalog_revision":"bad"}):
            with pytest.raises(ValueError):
                query("SC-37", **fields)
        for key in ("earth", "missing", ["SC-37"], None):
            with pytest.raises(ValueError):
                query(key)
        assert session.outstanding == world.frame and not session.dirty and not session.pilot
        assert before == (world.time_s, world.frame, world.motion_revision, world.service.context_revision)
        np.testing.assert_array_equal(state,world.state_rows())
        frame = KinematicFrame.read(session.frame(),1,len(world.bodies))
        assert not frame.header["fuel"] and not frame.header["attitudes"]
        assert b"part_id" not in original and b"feedback" not in frame.payload
        assert len(feed._store._states) == 1
    with pytest.raises(ValueError,match="closed"):
        feed.capture("SC-37")


def test_stale_results_and_snapshot_recovery(tmp_path):
    with session_at(tmp_path,"ferry") as session:
        feed = session.feedback
        key = "SC-02"
        first = feed.capture(key)
        assert {"hull","system.drive","system.control","tank.fore","tank.aft"} <= first.catalog.ids
        sample = first
        for field in ("motion_revision","context_revision","origin_revision","frame_sequence"):
            with pytest.raises(ValueError,match="Stale"):
                feed.report_conditions(replace(first,frame=replace(first.frame,**{field:90})), ())
        for i in range(65):
            row = Condition("tank.aft","damaged",1.-i/100.)
            feed.report_conditions(sample,(row,))
            sample = feed.capture(key)
        body = command(session,COMMAND,body_id=key,after=0,catalog_revision=sample.catalog.revision)["feedback"]
        assert body["mode"]=="snapshot" and body["reset"] and body["sequence"]==65
        assert next(p for p in body["parts"] if p["part_id"]=="tank.aft")["integrity"]==pytest.approx(.36)
        session.world.step(.05)
        with pytest.raises(ValueError,match="Stale"):
            feed.report_conditions(sample,(Condition("hull","offline"),))
        assert feed.capture(key).sequence == 65
        assert session.world.flight.crafts[key].fuel_mass_kg == 8000.


def test_authenticated_socket_snapshot_and_delta(tmp_path, monkeypatch):
    # Only a test provider is installed. No writer command is exposed to clients.
    sessions = []
    original = flight_session.FlightSession
    class TestSession(original):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            sessions.append(self)
    monkeypatch.setattr(flight_session,"FlightSession",TestSession)

    async def run():
        host = flight_session.LocalFlight(tmp_path)
        env = await host.start()
        try:
            url = f"ws://127.0.0.1:{env['THE_ORBIT_GAME_FLIGHT_PORT']}/flight"
            async with ClientSession() as client, client.ws_connect(url,max_msg_size=32*1024*1024) as ws:
                await ws.send_json(dict(auth=env["THE_ORBIT_GAME_FLIGHT_KEY"],scene="ferry"))
                init = await ws.receive_json()
                assert init["ship_feedback"]["command"] == COMMAND
                key = "SC-01"
                async def read(req, **kwargs):
                    await ws.send_json(dict(type="command",target="streamer",stream_instance_id=init["stream_instance_id"],
                                            command=COMMAND,request_id=req,body_id=key,**kwargs))
                    async for message in ws:
                        if message.type==WSMsgType.TEXT:
                            data = message.json()
                            if data.get("request_id")==req:
                                return data
                    pytest.fail("No component reply")
                first = (await read("start"))["feedback"]
                assert first["sequence"]==0
                assert not (await read("forged",status="offline"))["ok"]
                port = sessions[0].feedback
                port.report_conditions(port.capture(key),(Condition("system.drive","offline"),))
                reply = await read("next",after=0,catalog_revision=first["catalog_revision"])
                assert reply["ok"] and reply["feedback"]["mode"]=="delta"
                event, = reply["feedback"]["changes"]
                assert event["condition"] == dict(part_id="system.drive",status="offline",integrity=None)
                assert event["frame"]["frame_sequence"] == first["frame_sequence"]
                assert sessions[0].outstanding is not None
        finally:
            await host.close()

    asyncio.run(asyncio.wait_for(run(),20))
