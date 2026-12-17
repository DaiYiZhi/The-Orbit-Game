"""Local flight session adapter for time-window scans and reviewed previews."""
from __future__ import annotations

from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from types import SimpleNamespace
import math
import time

from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.future import prediction_pair, prediction_revisions
from the_orbit_game.maneuvers.model import ManeuverError, identifier, number, parse_plan
from the_orbit_game.maneuvers.preview import PredictionJob, PredictionWorker, trajectory_lists
from the_orbit_game.maneuvers.service import ManeuverService, resident_bytes
from the_orbit_game.runtime.future_wire import index_trajectory_events
from .flight_advisor import Preference
from .flight_review import review
from .flight_steering import Steering
from .flight_window import impulse, sample_preview, scan_rows, window_spec


class FlightService(ManeuverService):
    """The local session needs Hermite derivatives for every Jolt participant."""

    def _start_prediction(self, snapshot, request, command, context):
        if request.get("purpose") == "confirm" and request.get("command") == "maneuver.preview":
            scene = snapshot.restore()
            request["required_body_ids"] = list(dict.fromkeys([
                *scene.get("render_indices", scene["body_indices"]), *request["required_body_ids"]]))
            request["_flight"] = prediction_revisions(scene)
            options = request.get("burn_fit", {})
            if options.get("mode") == "auto" and not request.get("port_mm_s"):
                # This input comes from the runtime's own hardware and pose,
                # after the service has normalized the user-supplied options.
                options["steering"] = self.steering_for_burn(request["body_id"], request["effective_time_s"])
            elif (options.get("mode") == "nose" and request.get("replace_active")
                  and options["attitude"].program is not None and options["attitude"].program.automatic):
                body, epoch = request["body_id"], request["effective_time_s"]
                initial = self.steering_for_burn(body, epoch)
                fuel = scene["executions"][body].committed_fuel_at(epoch, scene["crafts"][body].dry_mass_kg)
                release = Steering(initial, None, fuel)
                options["attitude"].follow(release, 0.)
                options["attitude"].advance(release.end)
                options["handover_s"] = release.end
            if request.get("replace_active") and not request.get("burn_fit"):
                body = request["body_id"]
                old = scene["executions"].get(body)
                if old is not None:
                    # Use the sealed request's left limit, including only the
                    # portion of any running burn before the revision takes over.
                    request["_flight"]["_replacement_fuel_kg"] = old.committed_fuel_at(
                        request["effective_time_s"], scene["crafts"][body].dry_mass_kg)
            # Select IPC columns only after propagation. Ordinary scenes keep
            # all node reference states, even on a replay with new watch IDs.
            requested = _requested_tracks(command)
            request["_review_tracks"] = [key for key in request["required_body_ids"] if key in requested]
            request["_progress_enabled"] = False
            if scene.get("fleet"):
                request["review_ids"] = request["_review_tracks"]
            if pair := prediction_pair(scene):
                if "column" in pair:
                    request["required_body_ids"].append(PAIR_DELTA)
                request["_flight"]["pair_delta"] = pair
        super()._start_prediction(snapshot, request, command, context)

    def _publish_confirmation(self, packet, normalized, command):
        # The planner owns this private result until isolated Jolt review.
        # Neither replay nor commit can see a credential in the meantime.
        packet["_review"] = (packet.pop("preview_token"), normalized, command, self.pending[0].deadline)

    def poll(self):
        # The base poll may start a queued request. Keep the frame of the
        # outgoing job, including for a replay from a sealed trajectory.
        frame = self.pending[0].request.get("_flight", {}) if self.pending else {}
        packets = super().poll()
        for packet in packets:
            if packet.get("_review"):
                preview = packet["preview"]
                preview.update(frame)
                if fixed := frame.get("pair_delta", {}).get("state"):
                    count = len(preview["times_s"])
                    preview["tracks_m"][PAIR_DELTA] = [fixed[:3]]*count
                    preview["velocities_m_s"][PAIR_DELTA] = [fixed[3:]]*count
                    for event in preview["trajectory_events"]:
                        for side in ("left", "right"):
                            event[side][PAIR_DELTA] = [fixed[:3], fixed[3:]]
        return packets


def _requested_tracks(command):
    tracks = {key for key in (command["body_id"], command.get("target_body_id"), command.get("reference_body_id"),
                              command.get("view_reference_body_id"), *command.get("watch_ids", [])[:16]) if key}
    if (command.get("constraint") or {}).get("encounters"):
        tracks.add("sun")
        tracks.update(e["id"] for e in command["constraint"]["encounters"])
        if "titan" in tracks:
            tracks.add("saturn")
    if command.get("burn_fit"):
        # The fitted plan stores inertial directions. Keep the original RTN
        # references for the handle even after the plan has been converted.
        tracks.update(s["direction"]["reference_body_id"] for s in command["plan"]["segments"]
                      if s["direction"].get("reference_body_id"))
    return tracks


def _publish_tracks(preview, keep):
    """Publish the reviewed prefix. A relative column is never a scene entity."""
    pair = preview.pop("pair_delta", {}).get("ids")
    keep.discard(PAIR_DELTA)
    tracks, velocities = preview["tracks_m"], preview["velocities_m_s"]
    events = preview["trajectory_events"]
    if pair and set(pair) <= keep:
        states = [[*p, *v] for p, v in zip(tracks[PAIR_DELTA], velocities[PAIR_DELTA], strict=True)]
        preview["pair_delta"] = {"ids": pair, "states": states}
        for event in events:
            event["pair_delta"] = {side: event[side][PAIR_DELTA] for side in ("left", "right")}
    for key in ("tracks_m", "velocities_m_s"):
        preview[key] = {k: v for k, v in preview[key].items() if k in keep}
    for event in events:
        for side in ("left", "right"):
            event[side] = {k: v for k, v in event[side].items() if k in keep}
    index_trajectory_events(preview["times_s"], events)


class FlightPlanner:
    def __init__(self, world):
        self.world = world
        self.service = world.service
        self.cli = FlightService(lambda: world.flight, end_time=world.end_s, snapshot=self.service.snapshot)
        self.cli.steering_for_burn = world.steering_initial
        self.cli.instance_id = self.service.instance_id
        self.cli.context_revision = self.service.context_revision
        self.pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="flight-review")
        self.reviews = {}
        self.ready = OrderedDict()
        self.ports = 0
        self.node_cursor = 0
        self.review_bytes = 0
        self.review_high_water = 0
        self.worker = self.job = self.scan = self.cached = None
        self.answer = None
        self.transfer = None
        self.tour_draft = None
        self.fleet_preview = None

    def cancel_fleet_preview(self):
        previous, self.fleet_preview = self.fleet_preview, None
        if previous is None:
            return
        previous.close()
        # A reviewed token may already be consumed or invalidated. Only an
        # unanswered request still needs a terminal reply to its queued ACK.
        if previous.preview is None:
            self.service.outbox.append(self.service._packet(
                previous.request, ok=False, code="preview_superseded", error="全队点火预览已取消"))

    def invalidate_ports(self):
        self.ports += 1
        for token, (service, _, _) in list(self.ready.items()):
            if service.previews.get(token, {}).get("command", {}).get("port_mm_s"):
                self.ready.pop(token, None)
                service.previews.pop(token, None)

    def invalidate(self):
        self.cancel_fleet_preview()
        self.cancel_window()
        self.service.invalidate()
        self.cli.invalidate()
        self.cli.context_revision = self.service.context_revision
        self.ready.clear()
        self.cached = None
        self.invalidate_ports()

    def close(self):
        self.cancel_fleet_preview()
        self.cancel_window()
        if self.worker:
            self.worker.close(wait=True)
        self.pool.shutdown(wait=True, cancel_futures=True)
        self.reviews.clear()
        self.review_bytes = 0
        self.cli.close(wait=True)
        self.ready.clear()

    def cancel_window(self):
        if self.transfer is not None:
            self.transfer[0].close()
            self.transfer = None
        if self.job:
            self.job.close()
        self.job = self.scan = self.answer = None

    def _window_basis(self):
        w = self.world
        return (w.session_id, self.service.context_revision, w.time_s, w.frame,
                w.origin_revision, w.motion_revision, w.paused)

    def _transfer(self, command):
        from .flight_transfer import evaluate, request_for
        if command.get("source") == "cli":
            raise ValueError("远航仅供本机机动编辑器使用")
        spec = request_for(self.world, command)
        self.cancel_window()
        job = PredictionJob(self.service.snapshot(), spec, timeout=180. if "route" in spec else 90., evaluate=evaluate)
        self.transfer = (job, self._window_basis(), command)
        return self.service._packet(command, queued=True)

    def _poll_transfer(self):
        job, stamp, command = self.transfer
        if stamp != self._window_basis():
            self.cancel_window()
            return self.service._packet(command, ok=False, code="stale_preview", error="请基于当前暂停帧重新规划")
        result = job.poll()
        if result is None:
            return None
        self.transfer = None
        if not result["ok"]:
            return self.service._packet(command, ok=False, code=result.get("code", "prediction_failed"),
                                        error=result.get("error", "远航求解未完成"))
        proposal = result["preview"]
        if proposal.get("constraint",{}).get("encounters"):
            proposal["constraint"]["tour_source"] = command["request_id"]
            self.tour_draft = (stamp, deepcopy(proposal))
        return self.service._packet(command, complete=True, **proposal)

    def _window(self, command):
        spec, physical = window_spec(command, self.world)
        preference = Preference.from_window(spec)
        if preference is not None and not self.world.paused:
            raise ValueError("请暂停仿真后重新请求航线建议")
        now = self.world.time_s
        stop = min(self.world.end_s, max(spec["arrivals_s"]))
        if stop <= now:
            raise ValueError("到达时刻不在可预测范围内")
        self.cancel_window()
        ids = [spec[k] for k in ("body_id", "target_body_id", "reference_body_id")]
        stamp = (self._window_basis(), *ids)
        if self.cached and stamp == self.cached[0] and stop <= self.cached[1]["times_s"][-1]:
            self.scan = scan_rows(self.cached[1], spec, physical, preference=preference)
        else:
            if not self.worker or self.worker.closed:
                self.worker = PredictionWorker(name="flight-window")
            snapshot = self.service.snapshot()
            snapshot["render_indices"] = dict.fromkeys(ids)
            pair = snapshot.get("relative_pair")
            if pair and set(pair) <= set(ids):
                ids.append(PAIR_DELTA)
            # The worker restores active maneuver schedules and the Rail gravity
            # context. No grid cell advances, freezes or rewinds the live world.
            self.job = self.worker.submit(snapshot, dict(required_body_ids=ids, horizon_s=stop-now,
                    samples=min(8192, max(65, math.ceil((stop-now)/8)+1))))
            self.job.pair = pair if PAIR_DELTA in ids else None
        self.answer = (spec, physical, stamp, preference)
        return self.service._packet(command, queued=True)

    def _row(self):
        spec, physical, stamp, preference = self.answer
        if self._window_basis() != stamp[0]:
            self.cancel_window()
            return self.service._packet(spec, ok=False, error="时钟或预测已更新，请重新计算", code="stale_preview")
        if self.job:
            result = self.job.poll()
            if not result or result.get("progress"):
                return None
            pair = self.job.pair
            self.job = None
            if not result["ok"]:
                self.answer = None
                return self.service._packet(spec, **result)
            self.cached = stamp, trajectory_lists(result["preview"])
            if pair:
                self.cached[1]["pair_delta"] = {"ids": pair}
            self.scan = scan_rows(self.cached[1], spec, physical, preference=preference)
        try:
            row = next(self.scan)
            if row is None:  # Bounded refinement. Preserve the original progress grid.
                return None
            return self.service._packet(spec, progress=True, cells=row)
        except StopIteration as done:
            self.cancel_window()
            extra = {"optimization": done.value} if done.value is not None else {}
            return self.service._packet(spec, complete=True, **extra)

    def lookup_request(self, request_id):
        for token, (_, packet, _) in self.ready.items():
            if packet["request_id"] == request_id:
                return self.lookup(token)
        return None

    def lookup(self, token):
        item = self.ready.get(token)
        if not item:
            return None
        service, packet, deadline = item
        record = service.previews.get(token, {})
        command = record.get("command", {})
        if (not self.world.paused or deadline < time.monotonic()
                or record.get("context_revision") != self.service.context_revision
                or packet["time_s"] != self.world.time_s
                or ((command.get("burn_fit") or record.get("steering_pose")) and command["_frame"] != self.world.frame)
                or (command.get("port_mm_s") and
                    (command["_frame"], command["_ports"]) != (self.world.frame, self.ports))):
            self.ready.pop(token, None)
            service.previews.pop(token, None)
            return None
        return packet

    def handle(self, command):
        try:
            return self._handle(command)
        except (KeyError, ValueError, TypeError, IndexError, ArithmeticError, RuntimeError, OSError) as exc:
            return self.service._packet(command, ok=False, code=getattr(exc, "code", "invalid_request"), error=str(exc))

    def _handle(self, command):
        name = command.get("command")
        if command.get("stream_instance_id") != self.world.session_id:
            raise ManeuverError("runtime_changed", "会话已更换")
        identifier(command.get("request_id"), "request_id")
        if name == "flight.cancel_window":
            self.cancel_window()
            return self.service._packet(command, cancelled=True)
        if name == "flight.window":
            return self._window(command)
        if name in ("flight.transfer", "flight.transfer_windows"):
            return self._transfer(command)
        service = self.cli if command.get("source") == "cli" else self.service
        if name in ("maneuver.status", "maneuver.result", "maneuver.cancel_preview"):
            if name == "maneuver.cancel_preview" and command["request_id"] not in service.results:
                for key, item in list(self.reviews.items()):
                    if (item.cancelled or item.service is not service
                            or item.packet["request_id"] != command.get("prediction_request_id")):
                        continue
                    if item.packet["body_id"] != command.get("body_id"):
                        raise ManeuverError("target_mismatch", "预览属于另一艘船")
                    service.outbox.append(self._reject(key, item, "preview_superseded", "预览已取消"))
                    ack = service._packet(command, cancelled=True)
                    service._remember(command, ack)
                    return ack
            packet = service.handle(command, self.world.time_s)
            cached = packet.get("result") or {}
            if cached.get("preview_token"):
                packet["result"] = self.lookup(cached["preview_token"])
                if not packet["result"]:
                    packet["delivery_status"] = "resync_required"
            return packet
        if name in ("maneuver.save", "maneuver.list", "maneuver.load"):
            if service is self.cli:
                raise ValueError("计划库仅供本机飞行编辑器使用")
            if name == "maneuver.save" and command["plan"]["body_id"] != command["body_id"]:
                raise ManeuverError("target_mismatch", "计划与操控船不一致")
            return service.handle(command, self.world.time_s)
        if name not in ("maneuver.preview", "maneuver.commit", "maneuver.update", "maneuver.abort"):
            raise ValueError("不支持的机动命令")
        body = command["body_id"]
        if not self.world.paused or not self.world.can_maneuver(body):
            raise ValueError("请暂停仿真，检查航天器是否可机动")
        if name == "maneuver.abort":
            execution = self.world.flight.executions.get(body)
            pending = self.world.flight.replacements.get(body)
            expected = command.get("pending_revision")
            # The old plan may finish before its confirmed successor starts.
            # Keep the old identity as the history anchor during that gap.
            if expected is not None and (type(expected) is not int or pending is None
                                         or pending[1].revision != expected):
                raise ManeuverError("revision_conflict", "待生效修订已变化，请重新核对")
            if (service is self.cli or command.get("confirmed") is not True or not execution
                    or (execution.status not in {"scheduled", "running"} and pending is None)
                    or execution.plan.id != command.get("plan_id")
                    or type(command.get("revision")) is not int or execution.plan.revision != command["revision"]):
                raise ManeuverError("revision_conflict", "请核对当前机动后再确认中止")
            packet = service.handle(command, self.world.time_s)
            if packet["ok"]:
                self.world.capture_plan = None
                self.world.tour_schedule = None
                self.world.tour_goal = None
                pose = self.world._attitudes[body]
                if pose.program is not None and pose.program.automatic:
                    initial = self.world.steering_initial(body, self.world.time_s)
                    pose.follow(Steering(initial, None, self.world.flight.crafts[body].fuel_mass_kg), 0.)
                    self.world.changed_poses.add(body)
                self._changed(service)
            return packet
        if name == "maneuver.preview":
            mission = isinstance(command.get("constraint"), dict) and "arrival_kind" in command["constraint"]
            if command.get("replace_active") and (
                    command.get("port_mm_s") is not None or (command.get("constraint") and not mission)
                    or number(command.get("effective_time_s"), "effective_time_s") <= self.world.time_s):
                raise ManeuverError("invalid_request", "修订必须明确指定未来生效时刻")
            if command.get("purpose", "confirm") != "confirm" or command.get("progress_protocol"):
                raise ValueError("本机需要完整确认预览")
            command = deepcopy(command)
            if mission:
                from .flight_transfer import validate_transfer
                if command["constraint"].get("tour_source") and self.tour_draft:
                    from .tour_review import restore_precision
                    stamp, draft = self.tour_draft
                    if stamp == self._window_basis():
                        restore_precision(command,draft)
                validate_transfer(self.world, command)
                command["_frame"] = self.world.frame
            if "burn_fit" in command or command.get("replace_active"):
                command["_frame"] = self.world.frame
            if "burn_fit" in command:
                if not isinstance(command["burn_fit"], dict):
                    raise ValueError("无效点火模式")
                if command.get("port_mm_s") is None:
                    engine = self.world.bodies[body]["thrust_n"]
                    if number(command["burn_fit"].get("thrust_n"), "thrust_n") > engine:
                        raise ManeuverError("thrust_limit", "拟合推力超过当前船型的主发动机上限")
            if command.get("constraint"):
                constraint = command["constraint"]
                if not isinstance(constraint, dict) or constraint.get("target_body_id") != command.get("target_body_id"):
                    raise ManeuverError("target_mismatch", "相遇对象与候选条件不一致")
                if (constraint.get("epoch_s") != self.world.time_s or
                        constraint.get("context_revision") != self.service.context_revision):
                    raise ManeuverError("stale_preview", "候选依据已更新，需重新选窗")
                if "reserve_kg" in constraint:
                    constraint["reserve_kg"] = number(constraint["reserve_kg"], "reserve_kg", minimum=0.)
                if "mode" in constraint:
                    # Keep the actual primary on both trajectory branches,
                    # including when fleet output is culled to watched bodies.
                    command["reference_body_id"] = self.world.bodies[body]["primary"]
            command["horizon_s"] = number(command.get("horizon_s", 3600), "horizon_s", minimum=.001)
            if self.world.time_s+command["horizon_s"] > self.world.end_s:
                raise ManeuverError("time_coverage", "预览超出星历覆盖")
            if command.get("port_mm_s") is not None:
                if command.get("effective_time_s") != self.world.time_s:
                    raise ManeuverError("stale_preview", "接口平移必须使用当前帧")
                command["_frame"], command["_ports"] = self.world.frame, self.ports
                if "burn_fit" in command:
                    command["burn_fit"] = dict(mode="auto", thrust_n=self.world.bodies[body]["thrust_n"])
                dv = self.world.translation(body, command["target_body_id"], command["port_mm_s"])
                command["plan"]["segments"] = [impulse("translation", 0., dv, self.world.bodies[body].get("isp_s",1200.))]
            hw = self.world.bodies[body]["hardware"]
            if "profile" in hw:
                if "burn_fit" in command and not hw["turn_deg_s"]:
                    raise ValueError("本船没有姿控系统，无法拟合转向")
                for segment in parse_plan(command["plan"]).segments:
                    if segment.isp_s != hw["isp_s"]:
                        raise ManeuverError("isp_limit", "比冲须与本船主机一致")
                    if any(force > hw["thrust_n"] for _, force in segment.thrust_curve):
                        raise ManeuverError("thrust_limit", "推力超过本船主机上限")
            if service is self.cli and (self.cli.context_revision != self.service.context_revision
                                        or self.cli._rail_identity != self.service._rail_identity):
                self.cli.invalidate_origin()
                self.cli.context_revision = self.service.context_revision
            packet = service.handle(command, self.world.time_s)
            if packet.get("preview_token"):
                return self.lookup(packet["preview_token"]) or service._packet(command, ok=False, error="请重新请求预览")
            return packet
        token = command["preview_token"]
        preview = self.lookup(token)
        if not preview or preview["body_id"] != body:
            raise ManeuverError("stale_preview", "预览已失效，请重新核对")
        owner = self.ready[token][0]
        steering = owner.previews[token].get("steering_pose")
        goal = owner.previews[token]["command"].get("constraint") or {}
        packet = owner.handle(command, self.world.time_s)
        if packet["ok"]:
            if self.world.expedition:
                self.world.tour_goal = deepcopy(goal) if goal.get("encounters") else None
                self.world.tour_schedule = ((self.world.time_s,[e["time_s"] for e in goal["encounters"]],
                                             goal["review_end_s"]) if goal.get("encounters") else None)
                self.world.capture_plan = ((body, goal["target_body_id"], preview["plan_id"], preview["revision"])
                                           if goal.get("arrival_kind") == "capture" else None)
            if steering is not None:
                self.world._attitudes[body] = steering
                self.world.changed_poses.add(body)
                if "profile" in self.world.bodies[body]["hardware"]:
                    self.world._shapes[1].dirty.add(body)
            if name == "maneuver.commit":
                self.world.nose_plans = {entry for entry in self.world.nose_plans if entry[0] != body}
            if preview["preview"].get("burn_fit", {}).get("mode") == "nose":
                self.world.nose_plans.add((body, preview["plan_id"], preview["revision"]))
            self._changed(owner)
            packet["accepted_nodes"] = [n["node_id"] for n in preview["preview"]["nodes"]
                                         if n["body_id"] == body and n["plan_id"] == preview["plan_id"]
                                         and n["revision"] == preview["revision"]]
        return packet

    def _changed(self, owner):
        self.cancel_fleet_preview()
        self.world.frame += 1
        self.world.motion_revision += 1
        (self.service if owner is self.cli else self.cli).invalidate()
        self.cancel_window()
        self.ready.clear()
        self.cached = None

    def _release(self, key, item):
        del self.reviews[key]
        self.review_bytes -= item.size

    def _reject(self, key, item, code, error):
        item.cancelled = True
        item.task.cancel()
        # A running Jolt query may finish asynchronously. Keep charging it
        # until the last reference to the private packet can be released.
        if item.task.done():
            self._release(key, item)
        packet = item.service._packet(item.original, ok=False, code=code, error=error,
                                      snapshot_id=item.packet.get("snapshot_id"))
        item.service._remember(item.original, packet)
        return packet

    def _enqueue(self, service, packet):
        key, command, original, deadline = packet.pop("_review")
        size = resident_bytes(packet)
        if len(self.reviews) >= 4 or self.review_bytes+size > 128*1024*1024:
            failure = service._packet(original, ok=False, code="review_busy", error="复核队列已满，请稍后重试")
            service._remember(original, failure)
            return failure
        body = command["body_id"]
        steering = None
        automatic = ("steering" in packet["preview"].get("burn_fit", {}) or
                     "arrival_kind" in (command.get("constraint") or {}))
        current = self.world._attitudes[body].program
        if automatic or (command.get("replace_active") and current is not None and current.automatic):
            if command["_frame"] != self.world.frame or packet["time_s"] != self.world.time_s:
                stale = service._packet(original, ok=False, code="stale_preview", error="预览期间姿态已变化")
                service._remember(original, stale)
                return stale
            epoch = command["effective_time_s"]
            try:
                initial = self.world.steering_initial(body, epoch)
                craft = self.world.flight.crafts[body]
                fuel = craft.fuel_mass_kg
                if command.get("replace_active"):
                    fuel = self.world.flight.executions[body].committed_fuel_at(epoch, craft.dry_mass_kg)
                guide = Steering(initial, parse_plan(command["plan"]) if automatic else None, fuel)
                steering = deepcopy(self.world._attitudes[body])
                steering.follow(guide, epoch-self.world.time_s)
            except (ValueError, KeyError, ArithmeticError) as exc:
                failure = service._packet(original, ok=False, code=getattr(exc, "code", "turn_time"), error=str(exc))
                service._remember(original, failure)
                return failure
        poses = (body, steering) if steering is not None else None
        frozen = SimpleNamespace(bodies=self.world.bodies, query_contacts=self.world.contact_snapshot(poses, command),
            flight=SimpleNamespace(crafts={body: deepcopy(self.world.flight.crafts[body])}))
        task = self.pool.submit(review, frozen, packet["preview"], command)
        self.reviews[key] = SimpleNamespace(task=task, service=service, packet=packet, size=size, deadline=deadline,
                                            command=command, original=original, steering=steering, cancelled=False)
        self.review_bytes += size
        self.review_high_water = max(self.review_high_water, self.review_bytes)

    def _complete(self, token, item):
        service, packet, command = item.service, item.packet, item.command
        try:
            report = item.task.result()
            preview = packet["preview"]
            _publish_tracks(preview, _requested_tracks(item.original))
            if fit := preview.get("burn_fit"):
                _publish_tracks(fit["ideal"], _requested_tracks(item.original))
            packet["review"] = report
            if not report["failures"]:
                if (not self.world.paused or packet["time_s"] != self.world.time_s
                        or ((command.get("burn_fit") or item.steering) and command["_frame"] != self.world.frame)
                        or (command.get("port_mm_s") and
                            (command["_frame"], command["_ports"]) != (self.world.frame, self.ports))):
                    raise ManeuverError("stale_preview", "预览期间接口或时钟已变化")
                packet["preview_token"] = token
                ManeuverService._publish_confirmation(service, packet, command, item.original)
                if item.steering is not None:
                    service.previews[token]["steering_pose"] = item.steering
                self.ready[token] = service, packet, time.monotonic()+120
                while len(self.ready) > 8:
                    old, (owner, _, _) = self.ready.popitem(last=False)
                    owner.previews.pop(old, None)
                return packet
        except Exception as exc:
            packet = {k:v for k,v in packet.items() if k not in ("preview", "preview_token")}
            packet.update(ok=False, code=getattr(exc, "code", "contact_review_failed"), error=str(exc))
        service._remember(item.original, packet)
        return packet

    def poll(self):
        output = []
        if self.transfer is not None:
            response = self._poll_transfer()
            if response is not None:
                output.append(response)
        if self.fleet_preview:
            packet = self.fleet_preview.poll(self.world)
            if packet is not None:
                if not packet["ok"]:
                    self.fleet_preview.close()
                    self.fleet_preview = None
                output.append(packet)
        if self.answer:
            try:
                row = self._row()
                if row:
                    output.append(row)
            except (KeyError, ValueError, ArithmeticError, TypeError, RuntimeError) as exc:
                output.append(self.service._packet(self.answer[0], ok=False, error=str(exc)))
                self.cancel_window()
        for service in (self.service, self.cli):
            for packet in service.poll():
                if "_review" in packet:
                    packet = self._enqueue(service, packet)
                if packet is not None:
                    output.append(packet)
        for token, item in list(self.reviews.items()):
            if item.cancelled:
                if item.task.done():
                    self._release(token, item)
            elif item.packet["context_revision"] != self.service.context_revision:
                output.append(self._reject(token, item, "stale_preview", "场景或机动计划已变化"))
            elif time.monotonic() >= item.deadline:
                output.append(self._reject(token, item, "prediction_timeout", "预览复核超时"))
            elif item.task.done():
                self._release(token, item)
                output.append(self._complete(token, item))
        flight = self.world.flight
        unseen = flight.node_sequence-self.node_cursor
        if unseen > 0:
            for node in flight.nodes[-unseen:]:
                output.append(dict(type="maneuver_event", status="executed", stream_instance_id=self.world.session_id,
                                   event=node, **node))
            self.node_cursor = flight.node_sequence
        return output
