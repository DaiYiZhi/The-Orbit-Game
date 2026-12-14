"""Flight Pro parity, independent references and opt-in player authorization."""
from __future__ import annotations

import json
import math
from pathlib import Path
from types import SimpleNamespace

import pytest

from the_orbit_game.game.flight_attitude import axes
from the_orbit_game.game.flight_commands import FlightCommands, parse_line
from the_orbit_game.game.flight_observation import Sample


MU = 398600408823999.94


def test_documented_observation_and_point_convention():
    expected = json.loads((Path(__file__).resolve().parents[2] / "docs/godot-flight/observation.json").read_text())
    row = expected["bodies"][0]
    state, attitude = row["state"], row["attitude"]
    sample = Sample("S-04", 1842, 9, 378.4, True, "ECLIPJ2000", expected["time_basis"]["epoch_utcgregorian"],
                    {"SC-37": [*state["position_m"], *state["velocity_m_s"]], "earth": [0.] * 6},
                    {"earth": MU}, {"SC-37": (9300, 2700)},
                    {"SC-37": dict(q=attitude["q_xyzw"], goal=attitude["target_q_xyzw"], omega=[0, 0, 0])})
    result = sample.observe(["SC-37"], "earth", "earth")
    assert result.keys() == expected.keys()
    actual = result["bodies"][0]
    assert actual.keys() == row.keys()
    assert not actual["issues"]
    assert actual["attitude"]["remaining_angle_rad"] == pytest.approx(attitude["remaining_angle_rad"])
    for field in ("elements", "energy"):
        assert actual[field] == pytest.approx(row[field], rel=1e-10)
    for az, el, quat in ((-18, 5, attitude["q_xyzw"]), (21.2, 13.8, attitude["target_q_xyzw"])):
        op, args = parse_line(f"point SC-37 --frame RTN --ref earth --az {az}deg --el {el}deg")
        assert op == "point"
        direction = sample.direction("SC-37", args)["direction"]
        assert direction == pytest.approx(-axes(quat)[:, 2])
        assert direction == pytest.approx(-axes([-v for v in quat])[:, 2])
        q = sample.direction("SC-37", {**args, "roll_rad": -.6})["q"]
        assert direction == pytest.approx(-axes(q)[:, 2])


def test_independent_origin_primary_missing_values_and_fp64():
    au, radius = 149597870700., 6800000.
    speed = math.sqrt(MU / radius)
    rows = {"earth": [au, 0, 0, 0, 0, 0], "ship": [au+radius, 0, 0, 0, speed, 0],
            "ref": [au+radius+.001, 0, 0, 0, speed, 0], "escape": [au+radius, 0, 0, 0, speed*2, 0],
            "radial": [au+radius, 0, 0, 1000, 0, 0], "pos": [au+radius, 0, 0]}
    sample = Sample("x", 1, 0, 0, True, "J2000", None, rows, {"earth": MU}, source="live")
    obs = sample.observe(["ship", "escape", "radial", "pos"], "ref", "earth")
    json.dumps(obs, allow_nan=False)
    ship, escape, radial, pos = obs["bodies"]
    assert ship["state"]["position_m"][0] == pytest.approx(-.001, abs=2e-5)
    assert ship["energy"]["specific_orbital_j_kg"] == pytest.approx(-MU / radius / 2)
    assert ship["energy"]["orbital_j"] is None
    assert ship["elements"]["node_longitude_rad"] is ship["elements"]["true_anomaly_rad"] is None
    assert ship["attitude"] is None
    assert escape["elements"]["period_s"] is escape["elements"]["apoapsis_radius_m"] is None
    assert radial["elements"] is None
    assert pos["state"]["velocity_m_s"] is None
    assert "mass" not in sample.observe(["ship"], "ref", "earth", ["energy"])["bodies"][0]
    with pytest.raises(ValueError, match="degenerate_rtn"):
        sample.direction("radial", {"frame": "RTN", "reference_body_id": "earth", "az_rad": 0, "el_rad": 0})
    sample.metric = False
    no_units = sample.observe(["ship"], "ref", "earth")["bodies"][0]
    assert no_units["energy"] is no_units["state"] is None
    assert any(issue["code"] == "units_unknown" for issue in no_units["issues"])


@pytest.mark.parametrize("line", [
    "point a --az 32 --el 5deg", "point a --az NaNdeg --el 0deg", "point a --az 0deg --el 91deg",
    "point a --vector 0,0,0", "point a --quat 0,0,0,0", "point a --vector 0,1,0 --quat 0,0,0,1",
])
def test_invalid_input_rejected(line):
    with pytest.raises(ValueError):
        Sample("s", 0, 0, 0, True, "x", None, {}, {}).direction("a", parse_line(line)[1])


class World:
    def __init__(self):
        self.frame, self.service, self.paused = 10, SimpleNamespace(context_revision=1), True
        self.session_id, self.time_s, self.axes, self.epoch = "S", 100., "J2000", None
        self.bodies = {"earth": dict(name="地球", mu=MU, ship=False),
                       "A": dict(name="A", primary="earth", ship=True),
                       "B": dict(name="B", primary="earth", ship=True)}
        self.flight = SimpleNamespace(crafts={"A": SimpleNamespace(dry_mass_kg=500, fuel_mass_kg=50)},
                                      units=SimpleNamespace(frame="J2000"))
        self.points = []

    def point(self, body, **params):
        self.points.append((body, params))
        self.frame += 1

    def attitudes(self):
        return {"A": dict(q=[0, 0, 0, 1], goal=[0, 0, 0, 1], omega=[0, 0, 0])}

    def pair_delta(self):
        return None

    def state_rows(self):
        return [[0.] * 6, [7e6, 0, 0, 0, 7500, 0], [7.2e6, 0, 0, 0, 7300, 0]]


def req(req_id, op, **args):
    return dict(v=1, session_id="S", request_id=req_id, op=op, args=args)


def test_no_implicit_accept_duplicate_replay_or_stale_proposal(tmp_path):
    world = World()
    commands = FlightCommands(world, None, tmp_path)
    commands.endpoint.secret = "fixture"
    commands.allowed = set(world.bodies)
    commands.pilot_id = "A"
    point = req("P1", "text", line="point A --frame RTN --ref earth --az 0deg --el 0deg")
    assert commands.external(point)["error"]["code"] == "permission_denied"
    assert commands.handle(point)["status"] == "accepted"
    assert commands.handle(point)["status"] == "accepted"
    assert commands.handle({**point, "args": {"line": "point B"}})["error"]["code"] == "request_conflict"
    assert len(world.points) == 1 and world.points[0][1]["direction"] == pytest.approx([0, 1, 0])
    proposal = req("P2", "propose.point", body_id="A", frame="inertial", vector=[1, 0, 0])
    proposal.update(basis_frame_seq=world.frame, context_revision=1)
    assert commands.external(proposal)["error"]["required"] == "propose"
    commands.grants["A"] = {"propose.point"}
    proposal["request_id"] = "P3"
    result = commands.external(proposal)
    assert result["status"] == "proposed" and len(world.points) == 1
    accept = req("confirm", "proposal.accept", proposal_id=result["data"]["proposal_id"])
    assert commands.external(accept)["error"]["code"] == "permission_denied"
    world.frame += 1
    assert commands.handle(accept)["error"]["code"] == "stale_proposal"
    assert len(world.points) == 1
    assert commands.external({**proposal, "session_id": "old"})["error"]["code"] == "stale_session"
    assert commands.external({**proposal, "request_id": "P4"})["error"]["code"] == "stale_basis"
    assert commands.external(req("read", "result", target_request_id="P3"))["data"]["error"]["code"] == "stale_proposal"


class Planner:
    def __init__(self):
        self.commands = []

    def handle(self, command):
        self.commands.append(command)
        return dict(ok=True, queued=True, plan_id="plan", revision=1)

    def complete(self):
        self.packet = dict(command="maneuver.preview", request_id=self.commands[-1]["request_id"], body_id="A",
                           snapshot_id="test", revision=1, preview_token="private", preview={
                               "times_s": [100, 120, 160], "coverage_start_s": 100, "coverage_end_s": 160,
                               "tracks_m": {"A": [[1, 0, 0]]*3, "earth": [[0, 0, 0]]*3},
                               "velocities_m_s": {"A": [[0, 1, 0]]*3, "earth": [[0, 0, 0]]*3},
                               "complete": True, "nodes": [dict(node_id="N01", body_id="A", time_s=120, duration_s=0)],
                               "trajectory_events": [dict(time_s=120, left={"A": [[1, 0, 0], [0, 1, 0]]},
                                                          right={"A": [[1, 0, 0], [0, 2, 0]]})]})
        return self.packet

    def lookup(self, token):
        assert token == "private"
        return self.packet


def test_machine_proposal_requires_explicit_player_decision(tmp_path):
    planner = Planner()
    commands = FlightCommands(World(), planner, tmp_path)
    commands.endpoint.secret = "fixture"
    commands.allowed = set(commands.world.bodies)
    commands.grants["A"] = {"maneuver.preview"}
    commands.pilot_id = "A"
    request = req("draft1", "maneuver.preview", body_id="A", node_id="N01", reference_body_id="earth",
                  frame="RTN", offset_s=20, dv_m_s=[0, 1, 0], isp_s=300)
    request.update(basis_frame_seq=10, context_revision=1)
    assert commands.external(request)["status"] == "queued"
    assert commands.track_preview(planner.complete())
    notice = commands.notifications()[0]
    assert "private" not in json.dumps(notice)
    proposal = notice["data"]["proposal_id"]
    for side, vy in (("before", 1), ("after", 2)):
        reply = commands.external(req("q", "observe", body_ids=["A", "B"], node_id="N01", preview_id=proposal, side=side))
        assert reply["data"]["source"] == "preview" and reply["data"]["t_s"] == 120
        assert reply["data"]["bodies"][0]["state"]["velocity_m_s"][1] == vy
        assert reply["data"]["bodies"][1]["state"] is None
    assert commands.handle(req("no", "proposal.reject", proposal_id=proposal))["status"] == "declined"
    assert len(planner.commands) == 1
    assert commands.external(request)["status"] == "rejected"
    assert commands.external({**request, "request_id": "draft2"})["status"] == "queued"
    assert commands.track_preview(planner.complete())
    proposal = commands.notifications()[-1]["data"]["proposal_id"]
    confirm = req("yes", "proposal.accept", proposal_id=proposal)
    assert commands.handle(confirm)["status"] == "accepted"
    assert commands.handle(confirm)["status"] == "accepted"
    assert [cmd["command"] for cmd in planner.commands] == ["maneuver.preview", "maneuver.preview", "maneuver.commit"]
    assert planner.commands[-1]["preview_token"] == "private"
    assert commands.external(req("check", "result", target_request_id="draft2"))["data"]["status"] == "accepted"
