"""Player-confirmed benchmarks driven by validated flight levels."""
from __future__ import annotations

import hashlib
import json
import math
import time

import numpy as np

from the_orbit_game.maneuvers.model import MAX_SEGMENTS, identifier, number, vec
from .flight_window import impulse


def validate_benchmark(scene):
    """Check references and the timeline before offering a playable trial.

    A level never supplies a token or a lock authorization.
    """
    from .flight_world import REALTIME_HZ

    config = scene["benchmark"]
    if scene["source"] != "rail" or not isinstance(config, dict):
        raise ValueError("benchmark requires a Rail scene")
    identifier(config.get("plan_id"), "benchmark.plan_id")
    stop = number(config.get("stop_s"), "stop_s")
    forecast = number(config.get("forecast_s"), "forecast_s")
    if not (0 < stop <= scene["coverage_s"] and 0 < forecast <= scene["coverage_s"]
            and round(stop*REALTIME_HZ)/REALTIME_HZ == stop):
        raise ValueError("Invalid benchmark coverage or stop_s outside the physics tick grid")
    number(config.get("turn_rad_s"), "turn_rad_s")
    fleet_burn = config.get("kind") == "fleet_burn"
    _validate_camera(scene, config, stop, fleet_burn)
    if fleet_burn:
        burn = config.get("burn")
        if not isinstance(burn, dict) or scene.get("pair") or not scene.get("pilot"):
            raise ValueError("Fleet burn requires a pilot, a burn and no docking pair")
        identifier(burn.get("id"), "burn.id")
        start = number(burn.get("at_s"), "burn.at_s")
        duration = number(burn.get("duration_s"), "burn.duration_s")
        thrust = number(burn.get("thrust_n"), "burn.thrust_n")
        if (thrust <= 0 or not 0 < start < start+duration <= stop
                or any(round(t*REALTIME_HZ)/REALTIME_HZ != t for t in (start, start+duration))):
            raise ValueError("Fleet burn needs positive thrust and tick-aligned ignition and cutoff")
        return
    if config.get("kind", "rendezvous") != "rendezvous" or not scene.get("pair"):
        raise ValueError("Expected a rendezvous with a Rail docking pair")
    pair = [scene["prefix"] + f"{i:02}" for i in scene["pair"]["indices"]]
    if [scene.get("pilot"), scene.get("target")] != pair:
        raise ValueError("benchmark pilot and target must match pair.indices in order")
    identifier(config.get("port_id"), "benchmark.port_id")
    horizon = number(config.get("horizon_s"), "horizon_s")
    if not 0 < horizon <= scene["coverage_s"]:
        raise ValueError("Invalid benchmark.horizon_s")
    if type(config.get("samples")) is not int or not 2 <= config["samples"] <= 8192:
        raise ValueError("Invalid benchmark.samples")
    spec = config.get("constraint")
    if not isinstance(spec, dict):
        raise ValueError("Missing benchmark.constraint")
    arrival = number(spec.get("arrival_s"), "arrival_s")
    if not 0 < arrival <= min(horizon, stop):
        raise ValueError("Contact must lie inside the preview and benchmark")
    for key in ("offset_m", "relative_velocity_m_s"):
        vec(spec.get(key), key)
    for key in ("position_tolerance_m", "speed_tolerance_m_s", "budget_m_s"):
        number(spec.get(key), key, minimum=0.)
    burns = config.get("burns")
    if not isinstance(burns, list) or not 1 <= len(burns) <= MAX_SEGMENTS:
        raise ValueError("Invalid benchmark.burns")
    ids = set()
    previous = -1.
    for burn in burns:
        if not isinstance(burn, dict) or not isinstance(burn.get("label"), str) or not burn["label"].strip():
            raise ValueError("Missing burn label")
        key = identifier(burn.get("id"), "burn.id")
        at = number(burn.get("at_s"), "burn.at_s", minimum=0.)
        if key in ids or not previous < at < arrival or math.hypot(*vec(burn.get("delta_v_m_s"))) == 0.:
            raise ValueError("Invalid burn order, ID or delta_v_m_s")
        ids.add(key)
        previous = at
    if config.get("arm_after") != burns[-1]["id"]:
        raise ValueError("arm_after must identify the final burn")
    if math.ceil(previous*REALTIME_HZ)/REALTIME_HZ >= arrival:
        raise ValueError("Allow a physics tick to authorize locking before arrival")
    if not .05 <= number(config.get("pair_zoom"), "pair_zoom") <= 50:
        raise ValueError("Invalid pair_zoom")


def _validate_camera(scene, config, stop, fleet_burn):
    shots = config.get("camera")
    if not isinstance(shots, list) or not shots:
        raise ValueError("Missing benchmark.camera")
    primaries = {scene["primary"], *(r["primary"] for r in scene.get("regions", ()))}
    previous = -1.
    for i, shot in enumerate(shots):
        if not isinstance(shot, dict) or not isinstance(shot.get("label"), str) or not shot["label"].strip():
            raise ValueError("Missing camera label")
        at = number(shot.get("at_s"), "camera.at_s", minimum=0.)
        mode = "near" if not fleet_burn and i == len(shots)-1 else "orbit"
        if (not previous < at < stop or (i == 0 and at != 0.) or shot.get("mode") != mode
                or shot.get("body") not in primaries):
            raise ValueError("Invalid camera time, mode or body")
        previous = at


def preview_command(world, request_id):
    """Build an ordinary inertial maneuver draft from the server's level."""
    scene = world.scene
    config = scene["benchmark"]
    a, b = scene["pilot"], scene["target"]
    if any(world.bodies[key]["port"]["id"] != config["port_id"] for key in (a, b)):
        raise ValueError("关卡要求的接口与船型不符")
    isp = world.bodies[a]["isp_s"]
    burns = config["burns"]
    plan = dict(schema="the_orbit_game.maneuver-plan.v1", id=config["plan_id"], revision=1,
                body_id=a, scene_frame=world.axes, segments=[
                    impulse(row["id"], row["at_s"], row["delta_v_m_s"], isp) for row in burns])
    constraint = dict(config["constraint"], epoch_s=0., context_revision=world.service.context_revision,
                      target_body_id=b, departure_s=burns[0]["at_s"], clearance_m=0.)
    return dict(command="maneuver.preview", request_id=request_id, stream_instance_id=world.session_id,
                body_id=a, target_body_id=b, reference_body_id=scene["reference"], plan=plan, constraint=constraint,
                effective_time_s=0., horizon_s=config["horizon_s"], samples=config["samples"])


def distribution(values):
    if not values:
        return {"count": 0}
    p50, p95, p99, peak = np.percentile(values, [50, 95, 99, 100]).tolist()
    return dict(count=len(values), mean=sum(values)/len(values), p50=p50, p95=p95, p99=p99, max=peak)


def scene_hash(scene):
    return hashlib.sha256(json.dumps(scene, sort_keys=True, allow_nan=False).encode()).hexdigest()


class BenchmarkRun:
    """One bounded run. All times except simulation timestamps use the monotonic clock."""
    def __init__(self, world, preview):
        scene = world.scene
        config = scene["benchmark"]
        self.scene_hash = scene_hash(scene)
        self.stop_s = config["stop_s"]
        self.started = time.perf_counter()
        self.reviewed = preview["review"]["reviewed_bodies"]
        self.steps = []
        self.windows = []
        self.encodes = []
        self.sent_bytes = 0
        self.peak_debt = 0.
        self.result = None
        world.window_timings = self.windows

    def step(self, world, dt, debt):
        started = time.perf_counter()
        world.step(dt)
        self.steps.append((time.perf_counter()-started)*1000)
        self.peak_debt = max(self.peak_debt, debt-dt)
        error = self.check_step(world)
        if error or world.time_s >= self.stop_s or world.stopped:
            self.finish(world, error)

    def finish(self, world, error=""):
        world.paused = True
        world.window_timings = None
        elapsed = time.perf_counter()-self.started
        event = next((e for e in world.events if e["kind"] in ("contact", "locked")), {})
        failure, metrics = self.outcome(world, event)
        error = error or failure
        self.result = dict(ok=not error, error=error, event=event, **metrics,
            scene_id=world.scene["id"], scene_sha256=self.scene_hash,
            seed=world.scene["seed"], ships=len(world.flight.crafts), reviewed_bodies=self.reviewed,
            sim_s=world.time_s, wall_s=elapsed, realtime=world.time_s/elapsed, peak_debt_s=self.peak_debt,
            step_ms=distribution(self.steps), step_samples_ms=self.steps, over_50ms=sum(t > 50 for t in self.steps),
            windows_ms={name: distribution(series) for name, series in zip(
                ("checkpoint", "ias15", "sampling", "jolt"), zip(*self.windows))},
            kin_bytes=self.sent_bytes, encode_ms=distribution(self.encodes))


class RendezvousRun(BenchmarkRun):
    def __init__(self, world, preview):
        super().__init__(world, preview)
        config = world.scene["benchmark"]
        self.pilot, self.target = world.scene["pilot"], world.scene["target"]
        self.nodes = [row["id"] for row in config["burns"]]
        self.arm_at = config["burns"][-1]["at_s"]
        self.port = config["port_id"]
        self.expected = preview["review"]["contact"]["time_s"]
        self.initial_fuel = world.flight.crafts[self.pilot].fuel_mass_kg
        self.armed = False

    def check_step(self, world):
        if not self.armed and world.time_s >= self.arm_at and not world.stopped:
            if world.flight.executions[self.pilot].status != "completed":
                return "授权锁定前的机动未完成"
            world.arm_lock(self.pilot, self.target)
            self.armed = True
        return ""

    def outcome(self, world, event):
        nodes = [n["node_id"] for n in world.flight.nodes]
        locked = (world.locked.get(self.pilot) == self.target and event.get("kind") == "locked"
                  and event.get("source") == "Jolt" and event.get("shapes") == [self.port, self.port])
        error = ""
        if not locked or nodes != self.nodes or world.time_s != self.stop_s:
            error = event.get("reason", "未完成全部机动和 Jolt 锁定")
        return error, dict(nodes=nodes, expected_contact_s=self.expected, contact_error_ms=(
            abs(event["time_s"]-self.expected)*1000 if event else None),
            fuel_kg=self.initial_fuel-world.flight.crafts[self.pilot].fuel_mass_kg)
