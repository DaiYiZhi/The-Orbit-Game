"""Common commands for the player's terminal and opt-in local flight API."""
from __future__ import annotations

from collections import deque
import hashlib
import json
import math
import shlex
import time
import uuid

from the_orbit_game.maneuvers.model import SCHEMA, identifier, norm, unit, vec
from .flight_cli import Endpoint
from .flight_observation import FIELDS, Sample, finite

ROLES = ("select", "focus", "reference", "pilot", "target")
READ = ("describe", "help", "list", "state", "observe", "watch", "result")
PROPOSE = ("propose.point", "maneuver.preview")
MAX_HZ = 10
HELP = {
    "describe": "describe",
    "list": "list --type ship --offset 0 --limit 128",
    "observe": "observe SC-37,SC-64 --origin SC-64 --primary earth --fields state,elements,energy,attitude,mass",
    "watch": "watch SC-37 --origin earth --primary earth --fields energy,attitude --hz 2",
    "state": "state SC-37 --ref earth",
    "point": "point SC-37 --frame RTN --ref earth --az 21.2deg --el 13.8deg",
    "propose.point": "propose.point SC-37 --frame inertial --vector 0,1,0 --basis 1842 --revision 9",
    "maneuver.draft": "maneuver draft SC-37 --node N01 --frame RTN --ref earth --offset 120s --r 0m/s --t 98m/s --n 0m/s --isp 300s",
    "maneuver.preview": "maneuver preview SC-37 --node N01",
    "result": "result P-18",
    **{role: f"{role} SC-37" for role in ROLES},
}


def _quantity(value, units):
    for suffix, factor in units.items():
        if value.endswith(suffix):
            return finite(float(value[:-len(suffix)]) * factor)
    raise ValueError("unit_required")


def parse_line(line):
    """Parse only simulator commands. No subprocess, expansion, or shell expressions."""
    words = shlex.split(line)
    if not words:
        raise ValueError("empty_command")
    op = words.pop(0)
    if op == "maneuver" and words:
        op += "." + words.pop(0)
    args = {}
    if words and not words[0].startswith("--"):
        arg = words.pop(0)
        if op in ("observe", "state", "watch"):
            args["body_ids"] = arg.split(",")
        else:
            args[{"help": "topic", "result": "target_request_id"}.get(op, "body_id")] = arg
    if len(words) % 2:
        raise ValueError("missing_value")
    seen = set()
    for flag, raw in zip(words[::2], words[1::2]):
        if flag in seen:
            raise ValueError("duplicate_argument")
        seen.add(flag)
        if flag in ("--az", "--el", "--roll"):
            args[flag[2:] + "_rad"] = _quantity(raw, {"deg": math.pi / 180, "rad": 1})
        elif flag in ("--r", "--t", "--n"):
            args[flag[2:]] = _quantity(raw, {"mm/s": .001, "m/s": 1})
        elif flag in ("--vector", "--quat"):
            args["q_xyzw" if flag == "--quat" else "vector"] = [finite(float(x)) for x in raw.split(",")]
        elif flag in ("--isp", "--at") or flag == "--offset" and op != "list":
            args[flag[2:] + "_s"] = _quantity(raw, {"s": 1})
        elif flag in ("--limit", "--offset", "--basis", "--revision"):
            args[flag[2:]] = int(raw)
        elif flag == "--fields":
            args["fields"] = raw.split(",")
        elif flag == "--hz":
            args["hz"] = finite(float(raw))
        elif flag in ("--frame", "--type", "--side", "--edge"):
            args[flag[2:]] = raw
        elif flag == "--ref" and op in ("state", "observe", "watch"):
            args.update(origin_id=raw, primary_id=raw)
        elif flag in ("--ref", "--origin", "--primary", "--preview", "--node"):
            args["reference_body_id" if flag == "--ref" else flag[2:] + "_id"] = raw
        else:
            raise ValueError("unknown_argument")
    if any(key in args for key in "rtn"):
        args["dv_m_s"] = [args.pop(key) for key in "rtn"]
    return op, args


def _reject(code, **kwargs):
    return dict(ok=False, status="rejected", error=dict(code=code, retryable=False, **kwargs))


def _reply(data, status="complete", **kwargs):
    return dict(ok=True, status=status, data=data, **kwargs)


class FlightCommands:
    """All callbacks run on the same event loop as the authoritative session."""

    def __init__(self, world, planner, directory):
        self.world, self.planner = world, planner
        self.endpoint = Endpoint(directory, self)
        self._pilot = ""
        self.allowed = set()
        self.grants = {}
        self.receipts = {}
        self.write_counts = {True: 0, False: 0}
        self.pending = None
        self.drafts = {}
        self.previews = {}
        self.outbox = deque()
        self.point_requests = {}
        self.sample = self.sample_stamp = None
        self.accepted = {}
        self.stepping = False

    @property
    def pilot_id(self):
        return self._pilot

    @pilot_id.setter
    def pilot_id(self, value):
        if self._pilot != value:
            self._pilot = value
            self._discard("pilot_changed")
            self.drafts.clear()
            self.previews.clear()

    async def start(self):
        await self.endpoint.start()

    async def close(self):
        await self.endpoint.close()

    def notifications(self):
        if self.pending and self._stale():
            self._discard("stale_proposal")
        result = list(self.outbox)
        self.outbox.clear()
        return result

    def state_stamp(self):
        return self.world.frame, self.world.service.context_revision, self.world.paused

    def _current(self):
        # Reuse only immutable state from the exact same observation epoch.
        stamp = self.state_stamp()
        if stamp != self.sample_stamp:
            self.sample = Sample.current(self.world)
            self.sample_stamp = stamp
            for key, (goal, req_id) in self.point_requests.items():
                att = self.sample.attitudes.get(key, {})
                if tuple(att.get("goal", ())) == goal:
                    att["last_request_id"] = req_id
        return self.sample

    def handle(self, request, *, pilot_id=None):
        if pilot_id is not None:
            self.pilot_id = pilot_id
        result = self._handle(request, False)
        if result.get("ok") and result["op"] in ("observe", "state", "watch"):
            # Avoid passing integer frame IDs and binary64 through Godot's display formatter.
            result["raw_json"] = json.dumps(result["data"], ensure_ascii=False, allow_nan=False)
        return {"type": "console", **result}

    def external(self, request):
        return self._handle(request, True)

    def _handle(self, request, external):
        req_id = ""
        op = ""
        key = None
        try:
            if not isinstance(request, dict) or request.get("v") != 1:
                raise ValueError("invalid_request")
            req_id = identifier(request["request_id"], "request_id")
            if request.get("session_id", None if external else self.world.session_id) != self.world.session_id:
                raise ValueError("stale_session")
            op, args = request["op"], request.get("args", {})
            if not isinstance(op, str) or not isinstance(args, dict):
                raise ValueError("invalid_request")
            if op == "text":
                if not isinstance(args.get("line"), str):
                    raise ValueError("invalid_request")
                op, args = parse_line(args["line"])
                if external and op in PROPOSE:
                    request = {**request, "basis_frame_seq": args.pop("basis", None),
                               "context_revision": args.pop("revision", None)}
            if external and (not self.endpoint.secret or op not in READ + PROPOSE):
                raise ValueError("permission_denied")
            if self.stepping and op not in READ:
                raise ValueError("step_in_progress")
            if op not in READ:
                signature = hashlib.sha256(json.dumps(request, sort_keys=True, allow_nan=False).encode()).digest()
                previous = self.receipts.get((external, req_id))
                if previous:
                    if previous[0] != signature:
                        raise ValueError("request_conflict")
                    return previous[1]
                # Never forget an accepted write and execute it again as a new request.
                if self.write_counts[external] >= 16384 and op != "access":
                    raise ValueError("request_limit")
                key = (external, req_id)
            result = self._dispatch(op, args, request, external)
        except (ValueError, TypeError, KeyError, IndexError, AttributeError, OverflowError, OSError, RuntimeError) as exc:
            code = getattr(exc, "code", str(exc) if type(exc) is ValueError else "invalid_request")
            result = _reject(code, **({"required": "propose"} if op in PROPOSE and code == "permission_denied" else {}))
        reply = dict(v=1, op=op, request_id=req_id, **result)
        if key:
            self.write_counts[external] += 1
            self.receipts[key] = signature, reply
        return reply

    def _dispatch(self, op, args, request, external):
        available = self.allowed if external else self.world.bodies.keys()
        if op == "describe":
            ops = READ + PROPOSE if external else READ + ROLES + ("point", "maneuver.draft", "maneuver.preview")
            return _reply(dict(session_id=self.world.session_id, v=1, source="scenario", axes=self.world.axes,
                               units=["m", "m/s", "kg", "s", "rad", "J", "J/kg"], fields=FIELDS,
                               min_hz=.1, max_hz=MAX_HZ, operations={key: HELP.get(key, key) for key in ops},
                               permissions={"read": True, "propose": {k: sorted(v) for k, v in self.grants.items()},
                                            "control": not external}, frame_seq=self.world.frame,
                               context_revision=self.world.service.context_revision,
                               parameters={"body_ids": "string[]", "origin_id": "string", "primary_id": "string",
                                           "fields": "string[]", "hz": "number", "az_rad": "number",
                                           "el_rad": "number", "q_xyzw": "number[4]", "dv_m_s": "number[3]"}))
        if op == "help":
            return _reply(HELP[args["topic"]] if "topic" in args else HELP)
        if op == "list":
            offset, limit = args.get("offset", 0), args.get("limit", 128)
            if int(offset) != offset or offset < 0 or not 1 <= limit <= 256 or int(limit) != limit:
                raise ValueError("invalid_page")
            rows = []
            for key, meta in self.world.bodies.items():
                kind = "ship" if meta["ship"] else "body"
                if key in available and args.get("type", kind) == kind and args.get("primary_id", meta.get("primary")) == meta.get("primary"):
                    hw = meta.get("hardware", {})
                    rows.append(dict(body_id=key, name=meta["name"], type=kind, primary_id=meta.get("primary"),
                                     capabilities=dict(point=meta["ship"] and hw.get("turn_deg_s", 1) is not None,
                                                       maneuver=meta["ship"] and hw.get("thrust_n", 1) is not None,
                                                       port=bool(meta.get("port")))))
            return _reply(dict(total=len(rows), bodies=rows[int(offset):int(offset + limit)]))
        if op in ("state", "observe", "watch"):
            return self._observe(op, args, available)
        if op == "result":
            previous = self.receipts.get((external, args["target_request_id"]))
            if not previous:
                raise ValueError("unknown_request")
            return _reply(previous[1])
        if op == "access":
            return self._access(args)
        if op in ("proposal.accept", "proposal.reject"):
            return self._decide(op, args)
        body = args.get("body_id")
        if body not in available:
            raise ValueError("unknown_body")
        if op in ROLES:
            if op == "pilot" and not self.world.bodies[body]["ship"]:
                raise ValueError("ineligible_target")
            return _reply(dict(action=op, body_id=body))
        if external:
            if op not in self.grants.get(body, ()):
                raise ValueError("permission_denied")
            if args.get("reference_body_id", body) not in available:
                raise ValueError("permission_denied")
            if (request.get("basis_frame_seq"), request.get("context_revision")) != self.state_stamp()[:2]:
                raise ValueError("stale_basis")
        if body != self.pilot_id:
            raise ValueError("pilot_required")
        if op in ("point", "propose.point"):
            params = self._current().direction(body, args)
            if external:
                self._new_proposal(request, body, params)
                return self._ready()
            return self._point(request["request_id"], body, params)
        if op in ("maneuver.draft", "maneuver.preview"):
            return self._maneuver(op, args, request, external)
        raise ValueError("unknown_command")

    def _access(self, args):
        if args["enabled"] is False:
            self.endpoint.revoke()
            self.allowed.clear()
            self.grants.clear()
            if self.pending and self.pending["external"]:
                self._discard("access_revoked")
            # Keep request IDs consumed, without exposing previously granted
            # results to the next connection scope.
            for key, (signature, receipt) in self.receipts.items():
                if key[0]:
                    self.receipts[key] = signature, dict(v=1, op=receipt["op"], request_id=key[1],
                                                         **_reject("access_revoked"))
            self.accepted = {k: v for k, v in self.accepted.items() if not v[0]}
            return _reply({"enabled": False})
        if args["enabled"] is not True:
            raise ValueError("invalid_access")
        allowed = set(args.get("body_ids", self.allowed or self.world.bodies))
        if not allowed or not allowed.issubset(self.world.bodies):
            raise ValueError("invalid_access")
        if self.allowed and allowed != self.allowed:
            raise ValueError("close_access_first")
        if "grant" in args:
            body = args["body_id"]
            grant = set(args["grant"])
            if body not in allowed or not grant.issubset(PROPOSE) or not self.world.bodies[body]["ship"]:
                raise ValueError("invalid_access")
            self.grants[body] = grant
            if self.pending and self.pending["external"]:
                self._discard("access_changed")
        self.allowed = allowed
        return _reply({"enabled": True, "command": self.endpoint.enable(),
                       "grants": {b: sorted(g) for b, g in self.grants.items()}})

    def _observe(self, op, args, available):
        ids = args["body_ids"]
        if not isinstance(ids, list) or not 1 <= len(ids) <= 128 or any(b not in available for b in ids):
            raise ValueError("unknown_body")
        primary = args.get("primary_id", self.world.bodies[ids[0]].get("primary")) or None
        origin = args.get("origin_id", primary or ids[0])
        if origin not in available or (primary and primary not in available):
            raise ValueError("unknown_body")
        fields = args.get("fields", ("state",) if op == "state" else FIELDS)
        extra = {}
        status = "complete"
        if op == "watch":
            hz = finite(args.get("hz", 2))
            if not .1 <= hz <= MAX_HZ or "preview_id" in args:
                raise ValueError("invalid_subscription")
            status, extra = "watching", {"hz": hz, "skipped": 0}
        if "preview_id" in args:
            sample, extra = self._predicted(args, set(ids) | {origin, primary})
        else:
            if any(key in args for key in ("at_s", "node_id", "edge", "side")):
                raise ValueError("preview_required")
            sample = self._current()
        return _reply(sample.observe(ids, origin, primary, fields), status, **extra)

    def _predicted(self, args, ids):
        from .flight_window import sample_pair_preview, sample_preview
        preview_id = args["preview_id"]
        entry = self.previews.get(preview_id)
        packet = self.planner.lookup(entry["token"]) if entry else None
        if not packet or entry["revision"] != self.world.service.context_revision:
            raise ValueError("stale_preview")
        prediction = packet["preview"]
        side, edge = args.get("side", "before"), args.get("edge", "start")
        if side not in ("before", "after") or edge not in ("start", "end"):
            raise ValueError("invalid_side")
        if "node_id" in args:
            nodes = [n for n in prediction["nodes"] if n["node_id"] == args["node_id"]
                     and n.get("body_id") == packet["body_id"]]
            if len(nodes) != 1 or "at_s" in args:
                raise ValueError("ambiguous_event")
            t = nodes[0]["time_s"] + (nodes[0]["duration_s"] if edge == "end" else 0)
        else:
            t = finite(args["at_s"])
            if sum(n["time_s"] == t for n in prediction["nodes"]) > 1:
                raise ValueError("ambiguous_event")
        coverage = prediction["coverage_start_s"], prediction["coverage_end_s"]
        if not coverage[0] <= t <= coverage[1]:
            raise ValueError("outside_coverage")
        limit = "left" if side == "before" else "right"
        rows = {key: sample_preview(prediction, key, t, limit) for key in ids if key}
        delta = None
        if (pair := prediction.get("pair_delta")) and set(pair["ids"]) <= rows.keys():
            state = sample_pair_preview(prediction, t, limit)
            if state is not None:
                delta = dict(ids=pair["ids"], state=state)
        sample = Sample(self.world.session_id, entry["frame"], entry["revision"], t, entry["paused"],
                        self.world.axes, self.world.epoch, rows, {k: v.get("mu") for k, v in self.world.bodies.items()},
                        source="preview", pair_delta=delta)
        return sample, dict(preview_id=preview_id, snapshot_id=packet["snapshot_id"], branch="draft",
                            plan_revision=packet["revision"], node_id=args.get("node_id"), side=side, edge=edge,
                            coverage=coverage, sampling_kind=prediction.get("sampling_kind"))

    def _point(self, req_id, body, params):
        self.world.point(body, **params)
        goal = tuple(self.world.attitudes()[body]["goal"])
        self.point_requests[body] = goal, req_id
        return _reply(dict(body_id=body, target_q_xyzw=goal, **params), "accepted")

    def _new_proposal(self, request, body, params, *, external=True):
        if self.pending:
            raise ValueError("proposal_pending")
        self.pending = dict(stamp=self.state_stamp(), request_id=request["request_id"], body_id=body,
                            id=uuid.uuid4().hex, external=external, params=params, ready=False,
                            deadline=time.monotonic()+120)

    def _stale(self):
        p = self.pending
        return (p["stamp"] != self.state_stamp() or p["body_id"] != self.pilot_id
                or time.monotonic() >= p["deadline"]
                or ("token" in p and not self.planner.lookup(p["token"])))

    def _ready(self):
        p = self.pending
        p["ready"] = True
        data = dict(body_id=p["body_id"], proposal_id=p["id"], source="external" if p["external"] else "player",
                    basis_frame_seq=p["stamp"][0], **p["params"])
        result = _reply(data, "preview_ready" if "token" in p else "proposed")
        self.outbox.append(dict(type="console", op="proposal", request_id=p["request_id"], **result))
        return result

    def _update_receipt(self, result):
        p = self.pending
        key = (p["external"], p["request_id"])
        signature, initial = self.receipts[key]
        updated = dict(v=1, op=initial["op"], request_id=initial["request_id"], **result)
        self.receipts[key] = signature, updated

    def _discard(self, code):
        if self.pending:
            self._update_receipt(_reject(code))
            self.previews.pop(self.pending["id"], None)
            self.outbox.append(dict(type="console", op="proposal.closed", proposal_id=self.pending["id"],
                                    **_reject(code)))
            self.pending = None

    def _decide(self, op, args):
        p = self.pending
        if not p or args.get("proposal_id") != p["id"] or not p["ready"]:
            raise ValueError("stale_proposal")
        if op == "proposal.reject":
            self._discard("declined")
            return _reply({}, "declined")
        if self._stale():
            self._discard("stale_proposal")
            raise ValueError("stale_proposal")
        if "token" in p:
            packet = self.planner.handle(dict(command="maneuver.commit", source="cli", request_id=uuid.uuid4().hex,
                                              preview_token=p["token"], stream_instance_id=self.world.session_id,
                                              body_id=p["body_id"]))
            if packet.get("ok"):
                self.accepted[packet["plan_id"]] = p["external"], p["request_id"]
                result = _reply(dict(body_id=p["body_id"], plan_id=packet["plan_id"], revision=packet["revision"],
                                     node_id=p["params"]["node_id"]),
                                "accepted")
            else:
                result = _reject(packet.get("code", "commit_failed"))
        else:
            try:
                result = self._point(p["request_id"], p["body_id"], p["params"])
            except (ValueError, RuntimeError):
                self._discard("point_rejected")
                raise
        self._update_receipt(result)
        self.pending = None
        return result

    def _maneuver(self, op, args, request, external):
        body = args["body_id"]
        key = body, identifier(args.get("node_id", "N01"), "node_id")
        if op == "maneuver.preview" and "dv_m_s" not in args:
            if external or key not in self.drafts:
                raise ValueError("missing_draft")
            args = self.drafts[key]
        dv = vec(args["dv_m_s"])
        ref = args["reference_body_id"]
        offset, isp = finite(args["offset_s"]), finite(args["isp_s"])
        if args.get("frame") != "RTN" or ref not in self.world.bodies or ref == body or offset < 0 or isp <= 0:
            raise ValueError("invalid_maneuver")
        direction = dict(mode="frame", frame="RTN", reference_body_id=ref, vector=list(unit(dv)))
        if op == "maneuver.draft":
            self.drafts[key] = args.copy()
            return _reply({"node_id": key[1], "delta_v_m_s": norm(dv)})
        if not self.world.paused:
            raise ValueError("pause_required")
        self._new_proposal(request, body, dict(node_id=key[1], dv_m_s=dv, reference_body_id=ref,
                                               t_s=self.world.time_s + offset, isp_s=isp), external=external)
        plan = dict(schema=SCHEMA, body_id=body, id=self.pending["id"], name="Flight CLI", revision=1,
                    scene_frame=self.world.flight.units.frame,
                    segments=[dict(id=key[1], kind="impulse", start_s=offset, duration_s=0, isp_s=isp,
                                   delta_v_m_s=norm(dv), direction=direction)])
        try:
            result = self.planner.handle(dict(command="maneuver.preview", source="cli", request_id="cli-" + plan["id"],
                                              stream_instance_id=self.world.session_id, body_id=body, plan=plan,
                                              burn_fit=dict(mode="auto", thrust_n=self.world.bodies[body].get("thrust_n")),
                                              effective_time_s=self.world.time_s, horizon_s=offset + 600,
                                              samples=128, edit_revision=0, reference_body_id=ref, view_reference_body_id=ref))
            if result.get("ok"):
                return _reply({"proposal_id": self.pending["id"]}, "queued")
            raise ValueError(result.get("code", "preview_failed"))
        except Exception:
            self.pending = None
            raise

    def track_preview(self, packet):
        """Keep execution tokens server-side. A CLI preview never replaces the player's editor."""
        if packet.get("type") == "maneuver_event" and packet.get("status") in ("completed", "failed", "aborted"):
            key = self.accepted.pop(packet["plan_id"], None)
            if key:
                signature, result = self.receipts[key]
                fuel = self.world.flight.crafts[packet["body_id"]].fuel_mass_kg
                data = dict(result["data"], time_s=packet["time_s"], fuel_kg=fuel)
                status = "executed" if packet["status"] == "completed" else packet["status"]
                self.receipts[key] = signature, dict(result, status=status, data=data)
        if packet.get("command") != "maneuver.preview":
            return False
        key = packet["request_id"]
        cli = key.startswith("cli-")
        p = self.pending
        if cli and (not p or key != "cli-" + p["id"]):
            return True
        if packet.get("queued") or packet.get("progress"):
            return cli
        if not packet.get("preview_token") or not packet.get("preview", {}).get("complete"):
            if cli:
                self._discard(packet.get("code", "incomplete_preview"))
            return cli
        stamp = p["stamp"] if cli else self.state_stamp()
        preview_id = p["id"] if cli else key
        self.previews[preview_id] = dict(token=packet["preview_token"], frame=stamp[0],
                                         revision=stamp[1], paused=stamp[2])
        if len(self.previews) > 32:
            self.previews.pop(next(iter(self.previews)))
        if cli:
            if stamp != self.state_stamp():
                self._discard("stale_proposal")
                return True
            preview = packet["preview"]
            end = next((x for x in preview.get("crafts", []) if x["body_id"] == p["body_id"]), None)
            fuel = self.world.flight.crafts[p["body_id"]].fuel_mass_kg
            used = fuel - end["fuel_mass_kg"] if end and "fuel_mass_kg" in end else None
            p["token"] = packet["preview_token"]
            p["params"].update(preview_id=preview_id, fuel_used_kg=used, snapshot_id=packet.get("snapshot_id"))
            if fit := preview.get("burn_fit"):
                burn = fit["plan"]["segments"][0]
                p["params"].update(ignition_s=packet["effective_time_s"]+burn["start_s"],
                    duration_s=burn["duration_s"], thrust_n=burn["thrust_curve"][0]["thrust_n"],
                    position_error_m=fit["position_error_m"], velocity_error_m_s=fit["velocity_error_m_s"])
            self._update_receipt(self._ready())
        return cli
