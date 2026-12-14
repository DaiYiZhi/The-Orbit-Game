"""A single reviewed fleet maneuver, with one native fuel ledger per ship."""
from __future__ import annotations

from contextlib import closing
import math
import secrets
import time

from the_orbit_game.maneuvers.future import prediction_revisions
from the_orbit_game.maneuvers.model import G0, SCHEMA, parse_plan
from the_orbit_game.maneuvers.native import NativeSampler
from the_orbit_game.maneuvers.preview import PredictionJob, restore
from .flight_benchmark import BenchmarkRun, distribution, scene_hash


def _schedule(world):
    """Only at the empty, paused epoch. No integration until all plans pass."""
    flight = world.flight
    if world.time_s or not world.paused or flight.executions or flight.replacements:
        raise ValueError("请在关卡初始暂停帧预览全队点火")
    config = world.scene["benchmark"]
    burn = config["burn"]
    duration, thrust = burn["duration_s"], burn["thrust_n"]
    try:
        for key in flight.crafts:
            ship = world.bodies[key]
            if not ship["thrust_n"] or thrust > ship["thrust_n"]:
                raise ValueError(f"{key} 主机无法提供基准推力")
            segment = dict(id=burn["id"], kind="burn", start_s=burn["at_s"], duration_s=duration,
                isp_s=ship["isp_s"], thrust_curve=[dict(t_s=t, thrust_n=thrust) for t in (0., duration)],
                direction=dict(mode="frame", frame="RTN", reference_body_id=ship["primary"], vector=[0, 1, 0]))
            plan = parse_plan(dict(schema=SCHEMA, body_id=key, id=config["plan_id"], revision=1,
                                   scene_frame=world.axes, segments=[segment]))
            flight.schedule(plan, 0.)
    except Exception:
        flight.executions.clear()
        flight.rebind()
        raise


def _ledger(world):
    flight = world.flight
    burn = world.scene["benchmark"]["burn"]
    consumed = []
    completed = 0
    max_error = 0.
    for key, craft in flight.crafts.items():
        execution = flight.executions[key]
        used = execution.initial_fuel_kg - craft.fuel_mass_kg
        expected = burn["thrust_n"]*burn["duration_s"]/(G0*world.bodies[key]["isp_s"])
        max_error = max(max_error, abs(used-expected))
        consumed.append(used)
        if execution.status == "completed" and execution.observed == {burn["id"]}:
            completed += 1
    return dict(completed_ships=completed, fuel_kg=math.fsum(consumed), max_fuel_error_kg=max_error)


def _review(snapshot, request):
    """Run all particles and all swept shapes in the prediction process."""
    from .flight_world import FlightWorld

    scene = request["scene"]
    spec = scene["benchmark"]
    with closing(FlightWorld(scene["id"], scenes=[scene], ship_templates=request["ship_templates"])) as world:
        world.flight, _ = restore(snapshot, cache=world)
        world.reader = NativeSampler(world.flight, world.bodies)
        _schedule(world)
        start = spec["burn"]["at_s"]
        end = start+spec["burn"]["duration_s"]
        for until in (start, end, spec["stop_s"]):
            while world.time_s < until:
                world.step_window(until, realtime_sweeps=True)
                if world.events:
                    hit = world.events[-1]
                    raise ValueError(f"Jolt 预计 T+{hit['time_s']:.3f} s 接触 · {' / '.join(hit['bodies'])}")
                expected = scene["count"] if start <= world.time_s < end else 0
                if len(world.flight._forces) != expected:
                    raise ValueError("预览中同时点火的船数与关卡不符")
        report = _ledger(world)
        if report["completed_ships"] != scene["count"] or report["max_fuel_error_kg"] > 1.e-8:
            raise ValueError("预览中全队燃烧未完成或燃料不符")
        return dict(complete=True, coverage_end_s=world.time_s, **prediction_revisions(snapshot),
                    review=dict(reviewed_bodies=len(world.bodies), **report))


class FleetBurnPreview:
    """Single-use authorization, distinct from every single-craft token."""
    def __init__(self, world, request_id):
        self.request = dict(command="flight.benchmark_preview", request_id=request_id, body_id=world.scene["pilot"])
        snapshot = world.service.snapshot()
        self.basis = self._basis(world)
        # A personal ship.json may have changed since deployment. Never reopen
        # it in the preview worker or give that worker the user's data root.
        self.job = PredictionJob(snapshot, dict(scene=world.scene, ship_templates=world.ship_templates),
                                 evaluate=_review)
        self.token = self.preview = None
        self.deadline = 0.

    @staticmethod
    def _basis(world):
        return (world.session_id, world.frame, world.service.context_revision, world.motion_revision,
                world.origin_revision, world.time_s, world.paused, scene_hash(world.scene))

    def close(self):
        self.job.close()
        self.token = None

    def poll(self, world):
        result = self.job.poll()
        if result is None:
            return None
        if not result["ok"]:
            return world.service._packet(self.request, **result)
        if self.basis != self._basis(world):
            return world.service._packet(self.request, ok=False, error="初始帧已变化，请重新预览")
        preview = result["preview"]
        review = preview.pop("review")
        self.preview = dict(preview=preview, review=review)
        self.token = secrets.token_urlsafe(32)
        self.deadline = time.monotonic()+120
        return world.service._packet(self.request, preview_token=self.token, **self.preview)

    def commit(self, world, packet):
        world.service.snapshot()  # Check for a changed physical Rail context.
        if (not self.token or packet.get("preview_token") != self.token or packet.get("confirmed") is not True
                or time.monotonic() >= self.deadline or self.basis != self._basis(world)):
            raise ValueError("全队点火需要本局有效预览和明确确认")
        self.token = None
        _schedule(world)
        world.frame += 1
        world.motion_revision += 1
        return FleetBurnRun(world, self.preview)


class FleetBurnRun(BenchmarkRun):
    def __init__(self, world, preview):
        super().__init__(world, preview)
        burn = world.scene["benchmark"]["burn"]
        self.start = burn["at_s"]
        self.end = self.start + burn["duration_s"]
        self.expected_fuel = preview["review"]["fuel_kg"]
        self.burn_steps = []
        self.peak = 0
        self.minimum = len(world.flight.crafts)

    def check_step(self, world):
        # The force map describes the *next* interval. The step ending at
        # cutoff was still powered, the one ending at ignition was a coast.
        active = len(world.flight._forces)
        self.peak = max(self.peak, active)
        if self.start < world.time_s <= self.end:
            self.burn_steps.append(self.steps[-1])
        firing = self.start <= world.time_s < self.end
        if firing:
            self.minimum = min(self.minimum, active)
        if active != (len(world.flight.crafts) if firing else 0):
            return f"T+{world.time_s:.3f} s 点火数量异常，实际 {active} 艘"
        return ""

    def telemetry(self, world):
        return dict(active_ships=len(world.flight._forces),
                    fuel_kg=math.fsum(world.flight.executions[k].initial_fuel_kg-c.fuel_mass_kg
                                      for k, c in world.flight.crafts.items()))

    def outcome(self, world, event):
        from .flight_world import REALTIME_HZ

        metrics = _ledger(world)
        duration = self.end-self.start
        error = ""
        if (event or world.time_s != self.stop_s or metrics["completed_ships"] != world.scene["count"]
                or self.minimum != world.scene["count"] or len(self.burn_steps) != round(duration*REALTIME_HZ)
                or metrics["max_fuel_error_kg"] > 1.e-8
                or not math.isclose(metrics["fuel_kg"], self.expected_fuel, abs_tol=1.e-8)):
            error = event.get("reason", "全队持续点火时长、船数或燃料与预览不符")
        return error, dict(kind="fleet_burn", ignition_s=self.start, cutoff_s=self.end,
            peak_active_ships=self.peak, min_active_ships=self.minimum if self.peak else 0,
            burn_step_ms=distribution(self.burn_steps), expected_fuel_kg=self.expected_fuel, **metrics)
