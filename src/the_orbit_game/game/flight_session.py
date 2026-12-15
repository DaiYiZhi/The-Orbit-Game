"""One authenticated local Godot connection owns one disposable simulation."""
from __future__ import annotations

import asyncio
from collections import deque
import hmac
import json
import math
from pathlib import Path
import secrets
import time
from types import SimpleNamespace

from aiohttp import web, WSMsgType

from the_orbit_game.maneuvers.future import ManeuverFuture
from the_orbit_game.maneuvers.storage import PlanStore
from the_orbit_game.runtime.state_frame import encode
from .flight_benchmark import RendezvousRun, preview_command
from .flight_assets import FlightAssets
from .flight_fleet_burn import FleetBurnPreview, FleetBurnRun
from .flight_combat import FlightCombat, TURRET_LASERS
from .flight_commands import FlightCommands
from .flight_feedback import COMMAND as FEEDBACK_COMMAND, FlightFeedback
from .flight_performance import performance
from .flight_planner import FlightPlanner
from .flight_world import FlightWorld, REALTIME_HZ, scene_index


def wire(packet):
    return json.dumps(packet, separators=(",", ":"), ensure_ascii=False, allow_nan=False)


class FlightClock:
    """Account in ticks at the rate in effect over each wall-time interval."""

    def __init__(self):
        self.speed = self.effective = 1.
        self.last = None
        self.debt = self.elapsed = self.completed = 0.

    def set_speed(self, speed):
        if self.speed != speed:
            self.speed = self.effective = speed
            self.elapsed = self.completed = 0.

    def update(self, now, *, paused, benchmark=False):
        dt = now-self.last if self.last is not None else 0.
        self.last = now
        if paused:
            return
        self.debt += dt*self.effective*REALTIME_HZ
        if benchmark:
            return  # A trial measures the actual backlog at a fixed 1x.
        self.elapsed += dt
        if self.elapsed < .5:
            return
        # Use end-to-end throughput, including KIN1, prediction snapshots
        # and scheduling. Only change *future* accrual, never discard ticks.
        throughput = self.completed/(self.elapsed*REALTIME_HZ)
        if self.debt > 2*math.ceil(self.effective) and throughput < self.effective:
            self.effective = max(.1, self.effective*.25, throughput*.9)
        elif self.debt <= math.ceil(self.effective) and self.effective < self.speed:
            self.effective = min(self.speed, self.effective+max(.25, self.effective*.2))
        self.elapsed = self.completed = 0.

    def due(self):
        # Target one batch per 50 ms of wall time. An early ACK must not
        # break a fast-forward batch into individual IAS15 transactions.
        ready = int(self.debt)
        return min(int(self.speed), ready) if ready >= math.ceil(self.effective) else 0

    def consume(self, ticks):
        self.debt -= ticks
        self.completed += ticks

    def timeout(self):
        # aiohttp treats a zero timeout as an unbounded receive.
        wait = (math.ceil(self.effective)-self.debt)/(REALTIME_HZ*self.effective)
        return max(.0001, min(.016, wait))


class FlightStep:
    """Step live physics or a disposable preview, with bounded display samples."""

    def __init__(self, world, request_id, duration):
        self.request_id = request_id
        self.start = world.time_s
        remaining = world.end_s-self.start
        if type(duration) not in (int, float) or not 0 < duration <= remaining:
            raise ValueError("步进时长必须为正，且不能超过剩余星历")
        self.end = world.end_s if duration == remaining else min(self.start+duration, world.end_s)
        if getattr(world,"tour_schedule",None):
            for at in world.tour_schedule[1]:
                if self.start<at and abs(at-self.end)<.0001:
                    self.end = at
                    break
        if self.end <= self.start:
            raise ValueError("步进时长小于当前时钟精度")
        # Bound the client's accumulated FP64 state rows. Very short steps
        # need no more than one display sample per ordinary simulation tick.
        capacity = (48*1024*1024)//(48*len(world.bodies))
        self.count = max(1, min(capacity, 240, max(120, math.ceil(duration*2)),
                               math.ceil(duration*REALTIME_HZ)))
        self.index = 1
        self.report_at = time.monotonic()+.5
        self.reason = self.error = ""
        self.preview = None

    def close(self):
        if self.preview is not None:
            self.preview.close()
            self.preview = None

    def preview_frame(self):
        """Use step-only credit. Never publish preview fuel, roles or events as live state."""
        w = self.preview
        header = dict(type="state", step_id=self.request_id, preview_only=True,
                      stream_instance_id=w.session_id, t=w.time_s, frame_sequence=w.frame,
                      origin_revision=w.origin_revision, motion_revision=w.motion_revision,
                      inertial_origin=w.inertial_origin, metadata_delta=True,
                      attitudes=w.attitudes(w.changed_poses | w.changed_centers), fuel={})
        if delta := w.pair_delta():
            header["pair_delta"] = delta
        w.changed_poses.clear()
        w.changed_centers.clear()
        return encode(w.state_rows(), 1., 1, header)

    def advance(self, world):
        """Return whether an exact replay sample or the final frame is due."""
        goal = (self.end if self.index == self.count else
                self.start+(self.end-self.start)*self.index/self.count)
        sequence = world.events[-1]["sequence"] if world.events else 0
        # Observe multi-year tours at accepted boundaries. Replay frame
        # cadence must not insert extra integration stops between flybys.
        tour = getattr(world,"tour_schedule",None)
        world.step_towards(self.end if tour else goal)
        if (world.events and world.events[-1]["sequence"] > sequence
                and world.events[-1]["kind"] == "locked"):
            self.reason = "contact"
        elif world.time_s >= world.end_s:
            self.reason = "coverage_end"
        elif world.time_s == self.end:
            self.reason = "completed"
        elif world.time_s >= goal:
            self.index += 1
            if tour:
                self.index = min(self.count, max(self.index,
                    1+int((world.time_s-self.start)*self.count/(self.end-self.start))))
        else:
            return False
        return True


class FlightSession:
    """Serialize all changes to the authoritative world on the event loop."""

    def __init__(self, world, directory: Path):
        self.world = world
        self.planner = FlightPlanner(world)
        self.commands = FlightCommands(world, self.planner, directory)
        self.feedback = FlightFeedback(world)
        self.combat = (FlightCombat(world.scene["combat"], world.bodies, self.feedback)
                       if "combat" in world.scene else None)
        self.pilot = self.target = ""
        self.generation = (world.service.context_revision, world.motion_revision)
        self.future = ManeuverFuture()
        self.horizon = 7200.
        self.predict_at = 0.
        self.outstanding = None
        self.sent_at = 0.
        self.dirty = True
        # A single fleet tick can produce more events than the bounded
        # history retains. Drain all new records before the next tick.
        self.pending_events = deque(world.events)
        world.event_sink = self.pending_events.append
        self.last_timing = None
        self.last_point = 0
        self.elapsed_ms = 0.
        self.clock = FlightClock()
        self.fleet = world.scene.get("fleet", False)
        self.track_ids = ()
        self.previous_fuel = None
        self._last_sample = None
        self.trial_request = self.trial = None
        self.stepping = None
        # Both services drain the same live event ledger. Its final balances
        # and a simultaneous generation change need just one local roster.
        self._state_pending = False
        world.service.event_state_update = self._queue_state
        self.planner.cli.event_state_update = self._queue_state

    def _queue_state(self):
        self._state_pending = True

    @property
    def speed(self):
        return self.clock.speed

    def catalogue(self):
        w = self.world
        bodies = []
        ship_types = {}
        for idx, (key, item) in enumerate(w.bodies.items()):
            tags = dict(dynamic=item["ship"], primary=item.get("primary"), port=item.get("port"),
                        isp_s=item.get("isp_s"), thrust_n=item.get("thrust_n"),
                        dry_mass_kg=w.flight.crafts[key].dry_mass_kg if key in w.flight.crafts else None)
            if item["ship"]:
                kind = item["ship_type"]
                tags["ship_type"] = kind
                if kind not in ship_types:
                    ship_types[kind] = {k: item["hardware"][k] for k in (
                        "thrust_n", "isp_s", "turn_deg_s", "turn_delay_s", "gimbal_deg", "gimbal_rate_deg_s",
                        "torque_nm", "dry_inertia_kg_m2", "fuel_inertia_m2") if k in item["hardware"]}
                    hw = item["hardware"]
                    if "profile" in hw:
                        ship_types[kind].update({k: hw[k] for k in (
                            "schema", "name", "tags", "dimensions_m", "visual", "max_rate_deg_s",
                            "max_torque_nm", "display_radius_m")})
                        if "combat" in hw:
                            ship_types[kind]["combat"] = hw["combat"].to_dict()
                            turrets = hw["combat"].turret_lasers
                            if turrets is not None:
                                ship_types[kind]["extensions"] = {TURRET_LASERS: turrets.to_dict()}
                    else:
                        # The legacy mesh ends at the nose. Use the type's
                        # dimensions even on deployments without a fitted port.
                        ship_types[kind]["display_radius_m"] = (
                            -hw["port"]["position_m"][2] if hw.get("port") else hw["radius_m"])
            bodies.append(dict(idx=idx, body_id=key, id=item["name"],
                               r=item["radius"], m=item["mu"]/6.67430e-11, tags=tags))
        return dict(type="init", **w.service.capabilities(), scene=w.scene,
                    axes=w.axes, inertial_origin=w.inertial_origin, origin_revision=w.origin_revision,
                    metadata_revision=1, position_scale=1., G=6.67430e-11, ship_feedback=self.feedback.capabilities(),
                    units={"position": "m", "velocity": "m/s"}, bodies=bodies, ship_types=ship_types)

    def _performance(self, key):
        w = self.world
        if not isinstance(key, str) or key not in w.flight.crafts:
            raise ValueError("请选择本局的动态航天器")
        craft, item = w.flight.crafts[key], w.bodies[key]
        # A ship coasting for hours has identical hardware and mass. Keep one
        # readout only. Docking eligibility is deliberately sampled every time.
        identity = (key, craft.dry_mass_kg, craft.fuel_mass_kg)
        if self._last_sample is None or self._last_sample[0] != identity:
            self._last_sample = identity, performance(item["hardware"], craft.dry_mass_kg, craft.fuel_mass_kg)
        return dict(body_id=key, ship_type=item["ship_type"], can_maneuver=w.can_maneuver(key),
                    **self._last_sample[1])

    def frame(self, *, step_id=None):
        w = self.world
        pair = {}
        if self.pilot and self.target and w.bodies[self.target]["ship"] and self.target != self.pilot:
            pair = w.proximity(self.pilot, self.target)
        delta_metadata = (self.fleet or step_id is not None) and self.previous_fuel is not None
        if step_id is not None and w.changed_centers:
            w.changed_poses.update(w.changed_centers)
        fuel = {k: c.fuel_mass_kg for k, c in w.flight.crafts.items()}
        header = dict(type="state", frame_sequence=w.frame, t=w.time_s, stream_instance_id=w.session_id,
                      inertial_origin=w.inertial_origin, origin_revision=w.origin_revision,
                      context_revision=w.service.context_revision, motion_revision=w.motion_revision,
                      attitudes=w.attitudes(w.changed_poses if delta_metadata else None), fuel=fuel,
                      pilot=self.pilot, target=self.target, proximity=pair, step_ms=self.elapsed_ms)
        if self.pilot:
            # Self-contained even on a delta frame after a change of pilot.
            header["pilot_performance"] = self._performance(self.pilot)
        if w.expedition:
            header["journey_primary"] = w.bodies["SC-01"]["primary"]
        if step_id is not None:
            header["step_id"] = step_id
        elif self.stepping is not None:
            # Do not connect a whole skipped orbit with one history chord.
            header["trajectory_break"] = True
        if delta_metadata:
            header["metadata_delta"] = True
            header["fuel"] = {k:v for k,v in fuel.items() if self.previous_fuel.get(k) != v}
            if w.changed_centers and step_id is None and header["fuel"]:
                header["com_updates"] = w.center_updates(header["fuel"])
        if delta := w.pair_delta():
            header["pair_delta"] = delta
        if isinstance(self.trial, FleetBurnRun):
            header["fleet_burn"] = self.trial.telemetry(w)
        if self.trial and self.trial.result:
            header["benchmark_result"] = self.trial.result
        payload = encode(w.state_rows(), 1., 1, header)
        w.changed_centers.clear()
        if self.fleet or step_id is not None:
            self.previous_fuel = fuel
            w.changed_poses.clear()
        return payload

    def maneuver_state(self):
        w = self.world
        if self.fleet:
            # The full idle roster and fuel ledger are already in init/KIN1.
            packet = dict(type="maneuver_state", schema="the_orbit_game.maneuver-state.v1", **w.service.capabilities(),
                          time_s=w.time_s, crafts=w.flight.status(w.flight.executions))
        else:
            packet = w.service.state_packet()
        return {**packet, "motion_revision": w.motion_revision, "origin_revision": w.origin_revision}

    def _trial_command(self, packet, ack):
        w = self.world
        config = w.scene.get("benchmark")
        if (not config or self.trial or not w.paused or w.time_s != 0. or w.flight.executions
                or w.events or w.allowed or (self.pilot, self.target) != (w.scene["pilot"], w.scene["target"])):
            raise ValueError("请重开基准场景，并保持初始角色及暂停状态")
        # A benchmark has its own fixed draft. Never trust a client-supplied
        # trajectory or use a preview for an unrelated manual maneuver.
        if packet["command"] == "flight.benchmark_preview":
            if not self._matches_frame(packet):
                raise ValueError("初始帧已变化，请重新预览")
            if config.get("kind") == "fleet_burn":
                previous = self.planner.fleet_preview
                if (previous and previous.preview is None
                        and previous.request["request_id"] == packet["request_id"]):
                    return w.service._packet(previous.request, queued=True)
                self.planner.cancel_fleet_preview()
                self.planner.fleet_preview = FleetBurnPreview(w, packet["request_id"])
                return w.service._packet(self.planner.fleet_preview.request, queued=True)
            request = preview_command(w, packet["request_id"])
            response = self.planner.handle(request)
            if response.get("ok") and response.get("queued"):
                self.trial_request = (packet["request_id"], w.frame)
            return response
        if config.get("kind") == "fleet_burn":
            if not self.planner.fleet_preview:
                raise ValueError("请先预览全队点火")
            self.trial = self.planner.fleet_preview.commit(w, packet)
            self.planner.invalidate()
        else:
            self.trial = self._start_rendezvous(packet, config)
        self.clock = FlightClock()
        self.horizon = config["forecast_s"]
        w.paused = False
        return ack

    def _start_rendezvous(self, packet, config):
        w = self.world
        preview = self.planner.lookup(packet.get("preview_token"))
        if (not preview or self.trial_request != (preview["request_id"], w.frame)
                or w.service.previews.get(packet["preview_token"], {}).get("original")
                   != preview_command(w, preview["request_id"])
                or preview.get("plan_id") != config["plan_id"]
                or (preview["review"].get("contact") or {}).get("shapes") != [config["port_id"]]*2
                or packet.get("confirmed") is not True or packet.get("allow_lock") is not True):
            raise ValueError("基准需要有效预览、机动确认和锁定授权")
        result = self.planner.handle(dict(command="maneuver.commit", request_id=packet["request_id"],
            body_id=self.pilot, stream_instance_id=w.session_id, preview_token=packet["preview_token"]))
        if not result["ok"]:
            raise ValueError(result.get("error", "交会机动未提交"))
        return RendezvousRun(w, preview)

    def _matches_frame(self, data):
        w = self.world
        basis = dict(basis_frame_sequence=w.frame, basis_context_revision=w.service.context_revision,
                     origin_revision=w.origin_revision)
        return isinstance(data, dict) and all(type(data.get(k)) is int and data[k] == v for k, v in basis.items())

    def _start_step(self, packet):
        w = self.world
        if not w.paused or w.stopped or not self._matches_frame(packet):
            raise ValueError("请暂停并等待最新仿真帧，已结束的场景需要重开")
        step = FlightStep(w, packet["request_id"], packet.get("duration_s"))
        if packet["command"] == "flight.step_preview":
            step.preview = w.step_preview()
        else:
            self.planner.invalidate()
            self.future.invalidate()
            self.predict_at = 0.
            self.previous_fuel = {k: c.fuel_mass_kg for k, c in w.flight.crafts.items()}
            w.changed_poses.clear()
        self.commands.stepping = True
        self.stepping = step
        self.dirty = False

    def _step_window(self):
        step = self.stepping
        started = time.monotonic()
        world = step.preview or self.world
        try:
            self.dirty = step.advance(world)
        except Exception as exc:
            # The failed Jolt/IAS15 transaction has been rolled back. Earlier
            # windows, fuel and command history stay committed and observable.
            world.paused = True
            world.frame += 1
            step.reason, step.error = "error", str(exc) or "步进计算失败"
            self.dirty = True
        self.elapsed_ms = (time.monotonic()-started)*1000

    def _bound_request(self, packet):
        """Godot edits are relative to a specific paused KIN1 frame."""
        w = self.world

        def current(t):
            # JSON conversion can move a large clock by a few representable
            # values. The sequence and both revisions must already match.
            return type(t) in (float, int) and abs(t-w.time_s) <= 8*math.ulp(w.time_s)

        if not w.paused or not self._matches_frame(packet):
            return None
        if packet["command"] in ("flight.transfer", "flight.transfer_windows"):
            return packet
        if packet["command"] == "flight.window":
            packet = packet.copy()
            for name in ("departures_s", "arrivals_s"):
                if isinstance(packet.get(name), list):
                    packet[name] = [w.time_s if current(t) else t for t in packet[name]]
            return packet
        if packet["command"] == "maneuver.abort":
            return packet
        transfer = isinstance(packet.get("constraint"), dict) and "arrival_kind" in packet["constraint"]
        if packet.get("replace_active") is True and not transfer:
            boundary = packet.get("effective_time_s")
            if (type(boundary) not in (float, int) or not math.isfinite(boundary)
                    or not w.time_s < boundary <= w.end_s or "constraint" in packet or "port_mm_s" in packet):
                return None
            return packet
        effective = w.time_s+(30. if transfer and packet.get("replace_active") else 0.)
        if (type(packet.get("effective_time_s")) not in (int,float) or
                not abs(packet["effective_time_s"]-effective) <= 8*math.ulp(effective)):
            return None
        packet = dict(packet, effective_time_s=effective)
        if "constraint" in packet:
            spec = packet["constraint"]
            if not self._matches_frame(spec) or not current(spec.get("epoch_s")):
                return None
            packet["constraint"] = dict(spec, epoch_s=w.time_s)
        return packet

    def handle(self, packet: dict):
        w = self.world
        if packet.get("stream_instance_id") != w.session_id:
            raise ValueError("会话已变化")
        if packet.get("type") == "kinematic_received":
            if packet.get("frame_sequence") == self.outstanding:
                self.outstanding = None
            return None
        name = packet.get("command", "")
        req = packet.get("request_id")
        if packet.get("type") != "command" or not isinstance(req, str) or not req:
            raise ValueError("无效请求")
        ack = dict(type="command_ack", request_id=req, stream_instance_id=w.session_id, command=name, ok=True)
        if name == "flight.performance":
            return dict(ack, frame_sequence=w.frame, t=w.time_s,
                        performance=self._performance(packet.get("body_id", self.pilot)))
        if name == FEEDBACK_COMMAND:
            if self.stepping:
                raise ValueError("步进期间无法查询当前部件状态")
            return dict(ack, feedback=self.feedback.read(packet, self.pilot))
        if name == "flight.cancel_step":
            if not self.stepping or self.stepping.reason or packet.get("step_id") != self.stepping.request_id:
                raise ValueError("没有匹配的步进任务")
            self.stepping.reason = "canceled"
            if self.stepping.preview is None:
                w.frame += 1
            self.dirty = True
            return ack
        if self.stepping:
            raise ValueError("步进计算中，请先取消或等待完成")
        if name in ("flight.benchmark_preview", "flight.benchmark_start"):
            return self._trial_command(packet, ack)
        if self.trial and not self.trial.result and name != "flight.tracks":
            raise ValueError("基准运行中，请按 Esc 退出")
        if name in ("flight.step", "flight.step_preview"):
            self._start_step(packet)
            return ack
        if name in ("flight.window", "flight.transfer_windows", "flight.transfer", "maneuver.preview", "maneuver.abort"):
            bound = self._bound_request(packet)
            if bound is None:
                return w.service._packet(packet, ok=False, code="stale_preview",
                                         error="仿真帧、原点或计划已变化，请暂停后重新计算")
            packet = bound
        if name == "runtime_timing":
            speed = float(packet.get("time_scale", self.speed))
            if speed not in (1., 2., 5., 10.):
                raise ValueError("不支持该倍率")
            if "paused" in packet:
                if type(packet["paused"]) is not bool:
                    raise ValueError("无效暂停状态")
                if not packet["paused"] and (w.stopped or w.time_s >= w.end_s):
                    raise ValueError("本局已结束，请重开或返回菜单")
                if w.paused and not packet["paused"]:
                    self.planner.invalidate()
                w.paused = packet["paused"]
            self.clock.set_speed(speed)
        elif name == "future_settings":
            value = float(packet["future_horizon"])
            maximum = w.end_s-w.time_s if w.expedition else 86400
            if not 1 <= value <= maximum:
                raise ValueError("预测时长超出范围")
            self.horizon = value
            self.future.invalidate()
            self.predict_at = 0.
        elif name == "flight.tracks" and self.fleet:
            ids = packet.get("ids")
            if (not isinstance(ids, list) or len(ids) > 16 or
                    any(not isinstance(k, str) or k not in w.flight.crafts for k in ids)):
                raise ValueError("最多可关注 16 艘航天器")
            tracks = tuple(sorted(set(ids)))
            if tracks != self.track_ids:
                self.track_ids = tracks
                self.future.invalidate()
                self.predict_at = 0.
        elif name == "flight.roles":
            pilot, target = packet["pilot"], packet["target_id"]
            if (pilot and (pilot not in w.bodies or not w.bodies[pilot]["ship"])) or (target and target not in w.bodies):
                raise ValueError("角色不可用")
            if pilot != self.pilot:
                self.planner.invalidate()
                if pilot and w.paused and not self.fleet and w.service.worker is None:
                    # Overlap process startup with editing the first node.
                    # Taking control must still work if preloading fails.
                    try:
                        w.service.prepare_prediction_worker()
                    except (OSError, RuntimeError):
                        pass  # The preview will retry through the ordinary error path.
            elif target != self.target:
                self.planner.invalidate_ports()
            if (pilot, target) != (self.pilot, self.target):
                w.frame += 1
                if self.fleet:
                    self.future.invalidate()
                    self.predict_at = 0.
            self.pilot, self.target = pilot, target
            self.commands.pilot_id = pilot
            self.dirty = True
        elif name == "console":
            return self.commands.handle(packet["request"], pilot_id=self.pilot)
        else:
            if name in ("flight.window", "flight.cancel_window"):
                return self.planner.handle(packet)
            if not self.pilot or packet.get("body_id") != self.pilot:
                raise ValueError("请先接管指定航天器")
            if name == "flight.point":
                seq = int(packet["sequence"])
                if seq <= self.last_point:
                    raise ValueError("过期指向")
                align = packet.get("align_to")
                tracking = packet.get("tracking")
                if isinstance(tracking, dict) and tracking.get("kind") == "align" and tracking.get("id") != self.target:
                    raise ValueError("接口已变化")
                if align and align != self.target:
                    raise ValueError("接口已变化")
                w.point(self.pilot, packet.get("direction"), sequence=seq, align_to=align, tracking=tracking,
                        roll_delta_deg=packet.get("roll_delta_deg"))
                self.last_point = seq
            elif name == "flight.lock":
                if not self.target or packet.get("target_id") != self.target or type(packet.get("allowed")) is not bool:
                    raise ValueError("请重新选择接口")
                w.arm_lock(self.pilot, self.target, packet["allowed"])
            elif name.startswith("maneuver.") or name in ("flight.transfer", "flight.transfer_windows"):
                if "port_mm_s" in packet and packet.get("target_body_id") != self.target:
                    raise ValueError("接口目标已变化")
                return self.planner.handle(packet)
            else:
                raise ValueError("未提供该操作")
            self.dirty = True
        return ack

    async def send_result(self, ws, packet):
        if packet and not self.commands.track_preview(packet):
            await ws.send_str(wire(packet))

    async def publish(self, ws):
        w = self.world
        step = self.stepping
        for result in self.planner.poll():
            await self.send_result(ws, result)
        for notification in self.commands.notifications():
            await ws.send_str(wire(notification))
        while self.pending_events:
            event = self.pending_events[0]
            await ws.send_str(wire(dict(type="flight.event", event=event, stream_instance_id=w.session_id)))
            self.pending_events.popleft()
        timing = w.paused, self.speed, self.clock.effective
        if self.last_timing != timing:
            self.last_timing = timing
            await ws.send_json(dict(type="runtime_timing", paused=w.paused, frame_sequence=w.frame, time_scale=self.speed,
                                    effective_time_scale=self.clock.effective,
                                    throttled=self.clock.effective < self.speed))
        generation = (w.service.context_revision, w.motion_revision)
        if self.generation != generation:
            self.generation = generation
            self.dirty |= step is None
            self.future.invalidate()
            self.predict_at = 0.
            self._state_pending = True
        if self._state_pending:
            # Clear before the await so a subsequent notification cannot be lost.
            self._state_pending = False
            await ws.send_str(wire(self.maneuver_state()))
        if step and step.preview is not None:
            await self._publish_step_preview(ws, step)
            return
        if self.outstanding is None and self.dirty:
            start = time.perf_counter()
            if step and step.reason:
                self.previous_fuel = None  # Complete, ordinary KIN1 ends the replay transfer.
            payload = self.frame(step_id=step.request_id if step and not step.reason else None)
            if self.trial and not self.trial.result:
                self.trial.encodes.append((time.perf_counter()-start)*1000)
                self.trial.sent_bytes += len(payload)
            await ws.send_bytes(payload)
            self.sent_at = time.monotonic()
            self.outstanding = w.frame
            self.dirty = False
            if step and step.reason:
                result = dict(type="flight.step_done", request_id=step.request_id, stream_instance_id=w.session_id,
                              ok=not step.error, reason=step.reason, time_s=w.time_s)
                if step.error:
                    result["error"] = step.error
                self.stepping = None
                self.commands.stepping = False
                await ws.send_json(result)
        if step:
            now = time.monotonic()
            if not step.reason and now >= step.report_at:
                await ws.send_json(dict(type="flight.step_progress", request_id=step.request_id,
                                        stream_instance_id=w.session_id, time_s=w.time_s))
                step.report_at = now+.5
            return
        if self.predict_at <= w.time_s < w.end_s and not self.future.job:
            # Keep long multi-orbit arcs adequately sampled. Preserve the
            # ordinary two-hour grid and leave room for every required body.
            samples = max(361, min(1441, int(self.horizon / 30.) + 1))
            if w.expedition and self.horizon > 86400:
                samples = 4096
            args = SimpleNamespace(future_samples=samples, future_max_points=262144,
                                   future_horizon=min(self.horizon, w.end_s-w.time_s),
                                   mode="tcp", position_scale=1.)
            if self.fleet:
                args.future_body_ids = list(dict.fromkeys(k for k in (self.pilot, self.target, *self.track_ids)
                                                         if k in w.flight.crafts))[:16]
            if not self.future.request(w.service, args):
                await ws.send_json(dict(type="command_ack", ok=False, error="预测超过采样预算，请缩短范围后重试"))
            self.predict_at = w.time_s + max(1., min(60., self.horizon/4))
        if self.future.job:
            result = self.future.pop_ready()
            if isinstance(result, bytes):
                await ws.send_bytes(result)
            elif self.future.job is None:
                await ws.send_json(dict(type="command_ack", ok=False, error="预测不可用，请缩短范围后重试"))

    async def _publish_step_preview(self, ws, step):
        preview = step.preview
        if self.outstanding is None and self.dirty:
            if not step.error and step.reason != "canceled":
                await ws.send_bytes(step.preview_frame())
                self.sent_at = time.monotonic()
                self.outstanding = preview.frame
            self.dirty = False
            if step.reason:
                result = dict(type="flight.step_preview_done", request_id=step.request_id,
                              stream_instance_id=self.world.session_id, ok=not step.error,
                              reason=step.reason, time_s=preview.time_s)
                if step.error:
                    result["error"] = step.error
                step.close()
                self.stepping = None
                self.commands.stepping = False
                await ws.send_json(result)
                return
        if not step.reason and time.monotonic() >= step.report_at:
            await ws.send_json(dict(type="flight.step_progress", request_id=step.request_id,
                                    stream_instance_id=self.world.session_id, time_s=preview.time_s))
            step.report_at = time.monotonic()+.5

    async def run(self, ws):
        self._step_receive = None
        try:
            await self._run(ws)
        finally:
            if self._step_receive is not None:
                self._step_receive.cancel()
                await asyncio.gather(self._step_receive, return_exceptions=True)
                self._step_receive = None

    async def _receive(self, ws, wait):
        # A tiny receive timeout costs a whole timer tick on each coast.
        # Keep a single reader alive until it returns a command or ACK.
        advancing = self.stepping is not None and self.outstanding is None
        if self._step_receive is None:
            if not advancing:
                return await ws.receive(timeout=wait)
            self._step_receive = asyncio.create_task(ws.receive())
        reader = self._step_receive
        if advancing:
            await asyncio.sleep(0)
        elif not reader.done():
            await asyncio.wait((reader,), timeout=wait)
        if not reader.done():
            return None
        self._step_receive = None
        return reader.result()

    async def _run(self, ws):
        w = self.world
        await self.commands.start()
        await ws.send_str(wire(self.catalogue()))
        await ws.send_str(wire(self.maneuver_state()))
        while not ws.closed:
            now = time.monotonic()
            if self.outstanding is not None and now-self.sent_at > 6:
                w.paused = True
                raise TimeoutError("客户端无响应，已暂停本局")
            trial = self.trial is not None and not self.trial.result
            self.clock.update(now, paused=w.paused, benchmark=trial)
            if self.stepping:
                if self.outstanding is None and not self.stepping.reason:
                    self._step_window()
            elif not w.paused and (ticks := self.clock.due()):
                before_s = w.time_s
                if trial:
                    self.trial.step(w, 1/REALTIME_HZ, self.clock.debt/REALTIME_HZ)
                else:
                    w.step_ticks(ticks)
                # Only the end of Rail coverage can cut a tick short.
                self.clock.consume(min(ticks, (w.time_s-before_s)*REALTIME_HZ) if w.stopped else ticks)
                self.elapsed_ms = (time.monotonic()-now)*1000
                self.dirty = True
                if w.time_s >= w.end_s:
                    await ws.send_json(dict(type="command_ack", ok=False, code="coverage_end",
                                            error="已到星历覆盖边界，暂停本局"))
                elif trial and not w.paused and self.clock.debt > 5*REALTIME_HZ:
                    self.trial.finish(w, "基准仿真积压超过 5 秒")
            await self.publish(ws)
            self.clock.update(time.monotonic(), paused=w.paused, benchmark=trial)
            try:
                wait = .016 if w.paused else self.clock.timeout()
                msg = await self._receive(ws, wait)
                if msg is None:
                    continue
            except asyncio.TimeoutError:
                continue
            if msg.type != WSMsgType.TEXT:
                break
            packet = json.loads(msg.data)
            before = w.frame
            try:
                # Charge the receive interval at the old rate, including
                # fractional ticks before a pause or speed command.
                was_paused = w.paused
                self.clock.update(time.monotonic(), paused=was_paused, benchmark=trial)
                response = self.handle(packet)
                if was_paused and not w.paused:
                    # Revoking a paused preview may take time. Keep the old
                    # fractional ticks, but start timing after admission.
                    self.clock.update(time.monotonic(), paused=True)
                await self.send_result(ws, response)
            except (ValueError, TypeError, KeyError, RuntimeError) as exc:
                await ws.send_json(dict(type="command_ack", request_id=packet.get("request_id"),
                                        command=packet.get("command"), ok=False, error=str(exc)))
            self.dirty |= w.frame != before

    async def close(self):
        self.world.paused = True
        self.world.event_sink = None
        self.feedback.close()
        try:
            if self.stepping:
                self.stepping.close()
            await self.commands.close()
        finally:
            self.future.close()
            self.planner.close()
            self.world.close()


class LocalFlight:
    """The launcher's private loopback listener exists before any scene does."""

    def __init__(self, directory: Path, *, data_root=None):
        self.directory = directory
        self.secret = secrets.token_urlsafe(32)
        self.level_errors = []
        self.data_root = data_root
        self.assets = FlightAssets(data_root)
        self.scenes = scene_index(data_root=data_root, on_error=self.level_errors.append)
        self.lock = asyncio.Lock()
        self.sockets = set()
        app = web.Application()
        app.router.add_get("/flight", self.connect)
        self.runner = web.AppRunner(app, access_log=None, shutdown_timeout=5.)

    async def start(self):
        await self.runner.setup()
        await web.TCPSite(self.runner, "127.0.0.1", 0).start()
        catalogue = wire(self.scenes)
        env = {"THE_ORBIT_GAME_FLIGHT_PORT": str(self.runner.addresses[0][1]), "THE_ORBIT_GAME_FLIGHT_KEY": self.secret,
               "THE_ORBIT_GAME_FLIGHT_MENU_FILE": str(Path(self.data_root) / "ui" / "menu.json") if self.data_root else "",
               "THE_ORBIT_GAME_FLIGHT_LEVEL_ERRORS": "\n".join(self.level_errors)[:8192].replace("\0", ""),
               "THE_ORBIT_GAME_FLIGHT_SCENES": "", "THE_ORBIT_GAME_FLIGHT_CATALOG_FILE": ""}
        if len(catalogue.encode()) < 96*1024:
            env["THE_ORBIT_GAME_FLIGHT_SCENES"] = catalogue
        else:
            # Linux limits the size of a single environment variable. The
            # launcher owns this private, disposable directory for this window.
            path = self.directory / "flight-catalog.json"
            path.write_text(catalogue, encoding="utf-8")
            env["THE_ORBIT_GAME_FLIGHT_CATALOG_FILE"] = str(path)
        env["THE_ORBIT_GAME_FLIGHT_ASSETS"] = self.assets.start()
        return env

    async def close(self):
        for ws in tuple(self.sockets):
            await ws.close()
        await self.runner.cleanup()
        await self.assets.close()

    async def connect(self, request):
        ws = web.WebSocketResponse(max_msg_size=256*1024, heartbeat=12)
        await ws.prepare(request)
        self.sockets.add(ws)
        try:
            auth = await ws.receive_json(timeout=5.)
            if not isinstance(auth, dict) or not hmac.compare_digest(str(auth.get("auth", "")), self.secret):
                await ws.close(code=1008)
                return ws
            async with self.lock:
                scene = auth["scene"]
                if not any(s["id"] == scene and s["source"] == "rail" for s in self.scenes):
                    raise ValueError("场景不可用")
                scenes = self.scenes
                if "trial_ship" in auth:
                    # Only the two-ship trial has a replaceable, port-free pilot.
                    kind = auth["trial_ship"]
                    if scene != "ferry" or not isinstance(kind, str) or not kind.startswith("personal:"):
                        raise ValueError("个人试飞船型无效")
                    trial = next(s for s in scenes if s["id"] == scene)
                    scenes = [dict(trial, ship_type=kind)]
                from .flight_ephemeris import RECIPES, journey_rail
                if scene in RECIPES:
                    level = next(s for s in scenes if s["id"] == scene)
                    # Keep servicing the authenticated socket during the first
                    # SPICE conversion (including heartbeat pings).
                    bake = asyncio.create_task(asyncio.to_thread(journey_rail, level))
                    began = time.monotonic()
                    try:
                        while not bake.done():
                            await ws.send_json(dict(type="flight.preparing",scene=scene,
                                                    elapsed_s=int(time.monotonic()-began)))
                            try:
                                message = await ws.receive(timeout=1.)
                            except asyncio.TimeoutError:
                                continue
                            if message.type != WSMsgType.TEXT:
                                return ws
                            raise ValueError("星历准备中，请等待开局")
                    finally:
                        await bake
                world = FlightWorld(scene, scenes=scenes, data_root=self.data_root)
                try:
                    if self.data_root is not None:
                        world.service.store = PlanStore(self.data_root)
                    session = FlightSession(world, self.directory / world.session_id)
                except Exception:
                    world.close()
                    raise
                try:
                    self.assets.active = frozenset(b["ship_type"] for b in world.bodies.values() if b["ship"])
                    await session.run(ws)
                finally:
                    self.assets.active = frozenset()
                    await session.close()
        except (ConnectionError, asyncio.CancelledError):
            pass
        except Exception as exc:
            if not ws.closed:
                await ws.send_json(dict(type="flight.error", error=str(exc)))
        finally:
            self.sockets.discard(ws)
            await ws.close()
        return ws
