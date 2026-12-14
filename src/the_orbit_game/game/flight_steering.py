"""Local main-engine attitude timeline. Times are relative to plan activation."""
from __future__ import annotations

from dataclasses import dataclass, replace
import math

import numpy as np

from the_orbit_game.maneuvers.model import G0, ManeuverError
from .flight_attitude import axes, pointing, product, rotation, unit
from .flight_performance import angular_acceleration, turn_limits
from .ship_native import Arc, Control


def _angle(a, b):
    return math.atan2(math.hypot(*np.cross(a, b)), float(a @ b))


def _slew(angle, rate, acceleration):
    """Symmetric rest-to-rest slew, with triangular or trapezoidal speed."""
    if angle <= 1.e-14:
        return 0., 0.
    ramp = min(rate/acceleration, math.sqrt(angle/acceleration)) if acceleration else 0.
    peak = ramp*acceleration if ramp else rate
    return angle/peak+ramp, ramp


def _turn(hardware, fuel, axis=None, angle=0., speed=0.):
    """Return acceleration, rest-to-rest time, ramp and braking time."""
    if profile := hardware.get("profile"):
        control = Control.from_hardware(hardware)
        return profile.native.turn(control, fuel, axis, angle, speed)[1:]
    rate, acceleration = turn_limits(hardware, fuel, axis)
    duration, ramp = _slew(angle, rate, acceleration)
    return acceleration, duration, ramp, speed/acceleration if acceleration else 0.


@dataclass(frozen=True)
class _Arc:
    start: float
    end: float
    q: np.ndarray
    axis: np.ndarray  # body axis
    speed: float
    acceleration: float

    def sample(self, t):
        dt = min(self.end, max(t, self.start))-self.start
        travel = dt*(self.speed+.5*self.acceleration*dt)
        q = product(self.q, rotation(self.axis, travel)) if travel else self.q
        omega = self.axis*(self.speed+self.acceleration*dt) if self.start <= t < self.end else np.zeros(3)
        return q, omega


class Steering:
    """Reproducible feed-forward rotations for an already timed thrust plan."""

    def __init__(self, initial, plan, fuel, *, manual_goal=None):
        q, omega, hardware, nozzle = initial
        self.automatic = manual_goal is None
        self.detailed = "profile" in hardware
        self.initial = q
        self.arcs = []
        self.nozzles = []
        self.burns = []
        rate = math.radians(hardware["turn_deg_s"])
        delay = hardware.get("turn_delay_s", 0.)
        gimbal = math.radians(hardware.get("gimbal_deg", 0.))
        gimbal_rate = math.radians(hardware.get("gimbal_rate_deg_s", 0.))
        self.summary = dict(rate_deg_s=hardware["turn_deg_s"], delay_s=delay,
                            gimbal_deg=math.degrees(gimbal), gimbal_rate_deg_s=math.degrees(gimbal_rate),
                            burns=self.burns)
        self.initial_nozzle = nozzle
        self.recentre = nozzle/gimbal_rate if nozzle else 0.

        def arc(start, duration, axis, speed, accel=0.):
            nonlocal q
            if duration <= 0.:
                return
            turn = _Arc(start, start+duration, q, axis, speed, accel)
            self.arcs.append(turn)
            q, _ = (Arc.from_arc(turn) if self.detailed else turn).sample(turn.end)

        def brake(at, omega, fuel):
            speed = math.hypot(*omega)
            if not speed:
                return at
            accel, _, _, stop = _turn(hardware, fuel, omega/speed, speed=speed)
            if accel:
                arc(at, stop, omega/speed, speed, -accel)
                return at+stop
            return at

        def turn_to(target, ready, until=None):
            if q @ target < 0.:
                target = -target
            delta = product(q*(-1., -1., -1., 1.), target)
            distance = 2.*math.atan2(math.hypot(*delta[:3]), abs(delta[3]))
            if distance <= 1.e-14:
                return 0., distance
            body_axis = unit(delta[:3])
            accel, duration, up, _ = _turn(hardware, fuel, body_axis, distance)
            if duration:
                peak = distance/(duration-up)
                begin = ready+delay if until is None else until-duration
                if up:
                    arc(begin, up, body_axis, 0., accel)
                arc(begin+up, duration-2.*up, body_axis, peak)
                if up:
                    arc(begin+duration-up, up, body_axis, peak, -accel)
            return duration, distance

        ready = max(self.recentre, brake(0., omega, fuel))
        if manual_goal is not None:
            turn_to(manual_goal, ready)
        # An explicit revision releases the old automatic controller at
        # activation. Only braking and nozzle recentering remain.
        for segment in plan.segments if plan is not None else ():
            direction = segment.direction
            if direction.mode == "curve":
                left, right = (np.asarray(v) for _, v in direction.keys)
            else:
                left = right = np.asarray(direction.vector)
            start, dt = segment.start_s, segment.duration_s
            angle = _angle(left, right)
            # Share the same great-circle arc between the hull and nozzle.
            # During a burn the axes co-rotate, so their angles add exactly.
            deflection = min(angle, gimbal, gimbal_rate*dt)
            tracking = (angle-deflection)/dt
            if tracking > rate+1.e-12:
                raise ManeuverError("turn_rate", "燃烧方向变化超过本船转速和喷管能力")
            accel = angular_acceleration(hardware, fuel) if tracking else None
            ramp = tracking/accel if accel else 0.
            # Reach the requested angular velocity at ignition, not after it.
            axis = unit(np.cross(left, right)) if tracking > 1.e-14 and angle > 1.e-14 else None
            aim = left
            if ramp and axis is not None:
                half = .5*tracking*ramp
                aim = left*math.cos(half)-np.cross(axis, left)*math.sin(half)
            duration, distance = turn_to(pointing(q, aim), ready, start-ramp)
            needed = duration+ramp+(delay if duration or angle else 0.)
            if start+1.e-10 < ready+needed:
                raise ManeuverError("turn_time", f"{segment.id} 点火前转向时间不足，最早可在计划开始后 {ready+needed:.6f} 秒点火")
            if axis is not None:
                body_axis = axes(q).T @ axis
                if ramp:
                    arc(start-ramp, ramp, body_axis, 0., accel)
                arc(start, dt, body_axis, tracking)
                omega = body_axis*tracking
            else:
                omega = np.zeros(3)
            self.burns.append(dict(id=segment.id, turn_s=duration+ramp, turn_deg=math.degrees(distance),
                tracking_deg_s=math.degrees(tracking), nozzle_deg=math.degrees(deflection),
                nozzle_rate_deg_s=math.degrees(deflection/dt)))
            fuel = max(0., fuel-segment.impulse_ns(dt)/(G0*segment.isp_s))
            ready = brake(segment.end_s, omega, fuel)
            if deflection:
                reset = deflection/gimbal_rate
                self.nozzles.append((start, segment.end_s, deflection, reset))
                ready = max(ready, segment.end_s+reset)
        self.end = max(ready, self.arcs[-1].end if self.arcs else 0.)
        self.final = q
        self.native_arcs = Arc.pack(self.arcs) if self.detailed else None

    def __getstate__(self):
        return {k:v for k,v in self.__dict__.items() if k != "native_arcs"}

    def __setstate__(self, state):
        self.__dict__.update(state)
        self.native_arcs = Arc.pack(self.arcs) if self.detailed else None

    def sample(self, t):
        for arc in reversed(self.native_arcs if self.detailed else self.arcs):
            if t >= arc.start:
                return arc.sample(t)
        return self.initial, np.zeros(3)

    def nozzle(self, t):
        if t < self.recentre:
            return self.initial_nozzle*(1.-t/self.recentre)
        for start, end, angle, reset in self.nozzles:
            if start <= t < end+reset:
                return angle*min((t-start)/(end-start), (end+reset-t)/reset)
        return 0.

    def edges(self, start, end, spacing):
        """Limit the angular distance of each moving Jolt port chord."""
        for a in self.arcs:
            lo, hi = max(start, a.start), min(end, a.end)
            if hi <= lo:
                continue
            peak = max(a.speed, a.speed+(a.end-a.start)*a.acceleration)
            n = max(1, math.ceil((hi-lo)*peak/spacing))
            yield from np.linspace(lo, hi, n+1)


def _rest_pose(initial, fuel):
    q, omega, hardware, nozzle = initial
    speed = math.hypot(*omega)
    if not speed:
        return q, 0.
    brake = _turn(hardware, fuel, omega/speed, speed=speed)[3]
    return (product(q, rotation(omega, .5*speed*brake)) if brake else q), brake


def _nose_turn(q, direction, hw, fuel):
    target = pointing(q, direction)
    delta = product(q*(-1., -1., -1., 1.), target)
    angle = 2.*math.atan2(math.hypot(*delta[:3]), abs(delta[3]))
    if angle <= 1.e-14:
        return target, 0.
    return target, _turn(hw, fuel, unit(delta[:3]), angle)[1]


def earliest_ignition(initial, direction, fuel):
    """The first steering window starts at activation, never in executed history."""
    hardware, nozzle = initial[2:]
    q, brake = _rest_pose(initial, fuel)
    if direction is not None and "profile" in hardware:
        _, duration = _nose_turn(q, direction, hardware, fuel)
    else:
        angle = math.pi if direction is None else _angle(-axes(q)[:, 2], np.asarray(direction))
        duration = _turn(hardware, fuel, angle=angle)[1]
    reset = nozzle/math.radians(hardware["gimbal_rate_deg_s"]) if nozzle else 0.
    return max(brake, reset)+duration+(hardware.get("turn_delay_s", 0.) if duration else 0.)


def time_burns(initial, plan, fuel, limit, reserve_turn):
    """Allow coast time for physical turns without moving any ideal handle."""
    first, *rest = plan.segments
    initial_fuel = fuel
    earliest = earliest_ignition(initial, first.direction.vector, fuel)
    if first.start_s < earliest and reserve_turn:
        # A subsequent budget repair may change the departure direction.
        # Keep its outer times fixed whenever there is room for a full turn.
        worst = earliest_ignition(initial, None, fuel)
        if worst+first.duration_s <= rest[0].start_s:
            earliest = worst
    start = max(first.start_s, earliest)
    segments = [replace(first, start_s=start)]
    hw = initial[2]
    if rest and "profile" in hw:
        q = pointing(_rest_pose(initial, fuel)[0], first.direction.vector)
    for node in rest:
        prev = segments[-1]
        fuel = max(0., fuel-prev.impulse_ns(prev.duration_s)/(prev.isp_s*G0))
        if "profile" in hw:
            q, turn = _nose_turn(q, node.direction.vector, hw, fuel)
        else:
            angle = _angle(np.asarray(prev.direction.vector), np.asarray(node.direction.vector))
            turn, _ = _slew(angle, *turn_limits(hw, fuel))
        start = max(node.start_s, prev.end_s+turn+(hw.get("turn_delay_s", 0.) if turn else 0.))
        segments.append(replace(node, start_s=start))
    if segments[-1].end_s > limit:
        if reserve_turn and first.start_s < earliest:
            return time_burns(initial, plan, initial_fuel, limit, False)
        raise ManeuverError("turn_time", "点火前没有足够转向时间，请提前准备或延后到达")
    return replace(plan, segments=tuple(segments))
