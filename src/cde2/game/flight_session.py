"""One authenticated local Godot connection owns one disposable simulation."""
from __future__ import annotations

import asyncio
import hmac
import json
import math
from pathlib import Path
import secrets
import time
from types import SimpleNamespace

from aiohttp import web, WSMsgType

from cde2.maneuvers.future import ManeuverFuture
from cde2.runtime.state_frame import encode
from .flight_benchmark import BenchmarkRun, preview_command
from .flight_commands import FlightCommands
from .flight_planner import FlightPlanner
from .flight_world import FlightWorld, REALTIME_HZ, scene_index


def wire(packet):
    return json.dumps(packet, separators=(",", ":"), ensure_ascii=False, allow_nan=False)


class FlightSession:
    """Serialize all changes to the authoritative world on the event loop."""

    def __init__(self, world, directory: Path):
        self.world = world
        self.planner = FlightPlanner(world)
        self.commands = FlightCommands(world, self.planner, directory)
        self.pilot = self.target = ""
        self.generation = (world.service.context_revision, world.motion_revision)
        self.future = ManeuverFuture()
        self.horizon = 7200.
        self.predict_at = 0.
        self.outstanding = None
        self.sent_at = 0.
        self.dirty = True
        self.last_event = 0
        self.last_timing = None
        self.last_point = 0
        self.elapsed_ms = 0.
        self.speed = 1.
        self.fleet = world.scene.get("fleet", False)
        self.track_ids = ()
        self.previous_fuel = None
        self.trial_request = self.trial = None

    def catalogue(self):
        w = self.world
        bodies = []
        for idx, (key, item) in enumerate(w.bodies.items()):
            bodies.append(dict(idx=idx, body_id=key, id=item["name"],
                               r=item["radius"], m=item["mu"]/6.67430e-11,
                               tags=dict(dynamic=item["ship"], primary=item.get("primary"),
                                         port=item.get("port"), isp_s=item.get("isp_s"))))
        return dict(type="init", **w.service.capabilities(), scene=w.scene,
                    axes=w.axes, inertial_origin=w.inertial_origin, origin_revision=w.origin_revision,
                    metadata_revision=1, position_scale=1., G=6.67430e-11,
                    units={"position": "m", "velocity": "m/s"}, bodies=bodies)

    def frame(self):
        w = self.world
        pair = {}
        if self.pilot and self.target and w.bodies[self.target]["ship"] and self.target != self.pilot:
            pair = w.proximity(self.pilot, self.target)
        delta_metadata = self.fleet and self.previous_fuel is not None
        fuel = {k: c.fuel_mass_kg for k, c in w.flight.crafts.items()}
        header = dict(type="state", frame_sequence=w.frame, t=w.time_s, stream_instance_id=w.session_id,
                      inertial_origin=w.inertial_origin, origin_revision=w.origin_revision,
                      context_revision=w.service.context_revision, motion_revision=w.motion_revision,
                      attitudes=w.attitudes(w.changed_poses if delta_metadata else None), fuel=fuel,
                      pilot=self.pilot, target=self.target, proximity=pair, step_ms=self.elapsed_ms)
        if delta_metadata:
            header["metadata_delta"] = True
            header["fuel"] = {k:v for k,v in fuel.items() if self.previous_fuel.get(k) != v}
        if delta := w.pair_delta():
            header["pair_delta"] = delta
        if self.trial and self.trial.result:
            header["benchmark_result"] = self.trial.result
        payload = encode(w.state_rows(), 1., 1, header)
        if self.fleet:
            self.previous_fuel = fuel
            w.changed_poses.clear()
        return payload

    def maneuver_state(self):
        w = self.world
        if self.fleet:
            # The full idle roster and fuel ledger are already in init/KIN1.
            packet = dict(type="maneuver_state", schema="cde2.maneuver-state.v1", **w.service.capabilities(),
                          time_s=w.time_s, crafts=w.flight.status(w.flight.executions))
        else:
            packet = w.service.state_packet()
        return {**packet, "motion_revision": w.motion_revision, "origin_revision": w.origin_revision}

    def _trial_command(self, packet, ack):
        w = self.world
        config = w.scene.get("benchmark")
        if (not config or self.trial or not w.paused or w.time_s != 0. or w.flight.executions
                or w.events or w.allowed or (self.pilot, self.target) != (w.scene["pilot"], w.scene["target"])):
            raise ValueError("请重开基准场景，并保持初始双船及暂停状态")
        # A benchmark has its own fixed draft. Never trust a client-supplied
        # trajectory or use a preview for an unrelated manual maneuver.
        if packet["command"] == "flight.benchmark_preview":
            if not self._matches_frame(packet):
                raise ValueError("初始帧已变化，请重新预览")
            request = preview_command(w, packet["request_id"])
            response = self.planner.handle(request)
            if response.get("ok") and response.get("queued"):
                self.trial_request = (packet["request_id"], w.frame)
            return response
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
        self.trial = BenchmarkRun(w, preview)
        self.speed, self.horizon = 1., config["forecast_s"]
        w.paused = False
        return ack

    def _matches_frame(self, data):
        w = self.world
        basis = dict(basis_frame_sequence=w.frame, basis_context_revision=w.service.context_revision,
                     origin_revision=w.origin_revision)
        return isinstance(data, dict) and all(type(data.get(k)) is int and data[k] == v for k, v in basis.items())

    def _bound_request(self, packet):
        """Godot edits are relative to a specific paused KIN1 frame."""
        w = self.world

        def current(t):
            # JSON conversion can move a large clock by a few representable
            # values. The sequence and both revisions must already match.
            return type(t) in (float, int) and abs(t-w.time_s) <= 8*math.ulp(w.time_s)

        if not w.paused or not self._matches_frame(packet):
            return None
        if packet["command"] == "flight.window":
            packet = packet.copy()
            for name in ("departures_s", "arrivals_s"):
                if isinstance(packet.get(name), list):
                    packet[name] = [w.time_s if current(t) else t for t in packet[name]]
            return packet
        if not current(packet.get("effective_time_s")):
            return None
        packet = dict(packet, effective_time_s=w.time_s)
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
        if name in ("flight.benchmark_preview", "flight.benchmark_start"):
            return self._trial_command(packet, ack)
        if self.trial and not self.trial.result and name != "flight.tracks":
            raise ValueError("基准运行中，请按 Esc 退出")
        if name in ("flight.window", "maneuver.preview"):
            bound = self._bound_request(packet)
            if bound is None:
                return w.service._packet(packet, ok=False, code="stale_preview",
                                         error="仿真帧、原点或计划已变化，请暂停后重新计算")
            packet = bound
        if name == "runtime_timing":
            if "paused" in packet:
                if type(packet["paused"]) is not bool:
                    raise ValueError("无效暂停状态")
                if not packet["paused"] and (w.stopped or w.time_s >= w.end_s):
                    raise ValueError("本局已结束，请重开或返回菜单")
                if w.paused and not packet["paused"]:
                    self.planner.invalidate()
                w.paused = packet["paused"]
            if "time_scale" in packet:
                speed = float(packet["time_scale"])
                if speed not in (1., 2., 5., 10.):
                    raise ValueError("不支持该倍率")
                self.speed = speed
        elif name == "future_settings":
            value = float(packet["future_horizon"])
            if not 1 <= value <= 86400:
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
                if align and align != self.target:
                    raise ValueError("接口已变化")
                w.point(self.pilot, packet.get("direction"), sequence=seq, align_to=align)
                self.last_point = seq
            elif name == "flight.lock":
                if not self.target or packet.get("target_id") != self.target or type(packet.get("allowed")) is not bool:
                    raise ValueError("请重新选择接口")
                w.arm_lock(self.pilot, self.target, packet["allowed"])
            elif name.startswith("maneuver."):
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
        for result in self.planner.poll():
            await self.send_result(ws, result)
        for notification in self.commands.notifications():
            await ws.send_str(wire(notification))
        for event in w.events:
            if event["sequence"] > self.last_event:
                await ws.send_str(wire(dict(type="flight.event", event=event, stream_instance_id=w.session_id)))
                self.last_event = event["sequence"]
        if self.last_timing != (w.paused, self.speed):
            self.last_timing = (w.paused, self.speed)
            await ws.send_json(dict(type="runtime_timing", paused=w.paused, time_scale=self.speed))
        generation = (w.service.context_revision, w.motion_revision)
        if self.generation != generation:
            self.generation = generation
            self.dirty = True
            self.future.invalidate()
            self.predict_at = 0.
            await ws.send_str(wire(self.maneuver_state()))
        if self.outstanding is None and self.dirty:
            start = time.perf_counter()
            payload = self.frame()
            if self.trial and not self.trial.result:
                self.trial.encodes.append((time.perf_counter()-start)*1000)
                self.trial.sent_bytes += len(payload)
            await ws.send_bytes(payload)
            self.sent_at = time.monotonic()
            self.outstanding = w.frame
            self.dirty = False
        if self.predict_at <= w.time_s < w.end_s and not self.future.job:
            args = SimpleNamespace(future_samples=361, future_max_points=262144,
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

    async def run(self, ws):
        w = self.world
        await self.commands.start()
        await ws.send_str(wire(self.catalogue()))
        await ws.send_str(wire(self.maneuver_state()))
        last = time.monotonic()
        debt = 0.
        while not ws.closed:
            now = time.monotonic()
            if self.outstanding is not None and now-self.sent_at > 6:
                w.paused = True
                raise TimeoutError("客户端无响应，已暂停本局")
            if not w.paused:
                debt += (now-last)*self.speed
                if debt >= 1/REALTIME_HZ:
                    if w.time_s < w.end_s:
                        for _ in range(min(5, int(debt*REALTIME_HZ))):
                            if self.trial and not self.trial.result:
                                self.trial.step(w, 1/REALTIME_HZ, debt)
                            else:
                                w.step(1/REALTIME_HZ)
                            debt -= 1/REALTIME_HZ
                            if w.paused:
                                break
                        self.elapsed_ms = (time.monotonic()-now)*1000
                        self.dirty = True
                    if w.time_s >= w.end_s or debt > 5:
                        w.paused = True
                        if self.trial and not self.trial.result:
                            self.trial.finish(w, "仿真积压超过 5 秒")
                        await ws.send_json(dict(type="command_ack", ok=False, error="已到覆盖边界或积压，暂停本局"))
            else:
                debt = 0.
            last = now
            await self.publish(ws)
            try:
                msg = await ws.receive(timeout=.016)
            except asyncio.TimeoutError:
                continue
            if msg.type != WSMsgType.TEXT:
                break
            packet = json.loads(msg.data)
            before = w.frame
            try:
                was_paused = w.paused
                response = self.handle(packet)
                if was_paused and not w.paused:
                    last, debt = time.monotonic(), 0.
                await self.send_result(ws, response)
            except (ValueError, TypeError, KeyError, RuntimeError) as exc:
                await ws.send_json(dict(type="command_ack", request_id=packet.get("request_id"),
                                        command=packet.get("command"), ok=False, error=str(exc)))
            self.dirty |= w.frame != before

    async def close(self):
        self.world.paused = True
        try:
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
        env = {"CDE2_FLIGHT_PORT": str(self.runner.addresses[0][1]), "CDE2_FLIGHT_KEY": self.secret,
               "CDE2_FLIGHT_LEVEL_ERRORS": "\n".join(self.level_errors)[:8192].replace("\0", ""),
               "CDE2_FLIGHT_SCENES": "", "CDE2_FLIGHT_CATALOG_FILE": ""}
        if len(catalogue.encode()) < 96*1024:
            env["CDE2_FLIGHT_SCENES"] = catalogue
        else:
            # Linux limits the size of a single environment variable. The
            # launcher owns this private, disposable directory for this window.
            path = self.directory / "flight-catalog.json"
            path.write_text(catalogue, encoding="utf-8")
            env["CDE2_FLIGHT_CATALOG_FILE"] = str(path)
        return env

    async def close(self):
        for ws in tuple(self.sockets):
            await ws.close()
        await self.runner.cleanup()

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
                world = FlightWorld(scene, scenes=self.scenes)
                try:
                    session = FlightSession(world, self.directory / world.session_id)
                except Exception:
                    world.close()
                    raise
                try:
                    await session.run(ws)
                finally:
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
