"""Flight attitude in XYZW order. Body -Z is forward, +Y dorsal and +X starboard."""

from __future__ import annotations

import math
from copy import deepcopy

import numpy as np

from the_orbit_game.maneuvers.model import Direction, MAX_KEYS


def unit(values, size=3):
    v = np.asarray(values, dtype=np.float64)
    norm = math.hypot(*v) if v.shape == (size,) else 0
    if not math.isfinite(norm) or norm < 1e-15:
        raise ValueError(f"Expected a nonzero finite {size}-vector")
    return v / norm


def product(a, b):
    x, y, z, w = a
    i, j, k, r = b
    return unit((w*i + x*r + y*k - z*j, w*j - x*k + y*r + z*i,
                 w*k + x*j - y*i + z*r, w*r - x*i - y*j - z*k), 4)


def rotation(axis, radians):
    return np.array([*(unit(axis)*math.sin(0.5*radians)), math.cos(0.5*radians)])


def rolled(q, degrees):
    """Rotate the dorsal axis about body -Z without changing the nose."""
    return product(q, rotation((0., 0., -1.), math.radians(degrees)))


def axes(q):
    """Body-to-inertial rotation matrix."""
    x, y, z, w = q
    return np.array([[1 - 2*(y*y+z*z), 2*(x*y-z*w), 2*(x*z+y*w)],
                     [2*(x*y+z*w), 1 - 2*(x*x+z*z), 2*(y*z-x*w)],
                     [2*(x*z-y*w), 2*(y*z+x*w), 1 - 2*(x*x+y*y)]])


def nose_direction(pose, start, duration, previous=None):
    """Express body -Z as an inertial direction curve for the native session.

    A new steering command can change only the unflown suffix of a burn.
    Subdivide slews to resolve roll and avoid antipodal direction keys.
    """
    def forward(t):
        return tuple(map(float, -axes(pose.at(t))[:, 2]))

    end = pose.program.end-pose.elapsed if pose.program is not None else pose.remaining/pose.rate
    if start >= end:
        return Direction("vector", vector=forward(start))
    elapsed = max(0., -start)
    keys = []
    if elapsed:
        keys = [(t, v) for t, v in previous.keys if t < elapsed]
        if not keys:
            keys.append((0., previous.vector))
    until = min(duration, end-start)
    keys.append((elapsed, forward(start+elapsed)))
    for at in pose.edges(start+elapsed, start+until, math.radians(5.)):
        t = float(at-start)
        if keys[-1][0] < t < until:
            keys.append((t, forward(at)))
    if until > elapsed:
        keys.append((until, forward(start+until)))
    if until < duration:
        keys.append((duration, forward(start+duration)))
    if len(keys) > MAX_KEYS:
        raise ValueError("本次手动燃烧的转向关键帧已满")
    return Direction("curve", keys=tuple(keys))


def pointing(q, direction, *, up=None):
    """Parallel transport the dorsal axis unless aligning an explicit roll reference."""
    d = unit(direction)
    basis = axes(q)
    forward = -basis[:, 2]
    dot = float(np.clip(forward @ d, -1, 1))
    cross = np.cross(forward, d)
    if np.linalg.norm(cross) < 1e-12:
        adjusted = product(rotation(basis[:, 1], math.pi), q) if dot < 0 else q.copy()
    else:
        adjusted = product(rotation(cross, math.atan2(np.linalg.norm(cross), dot)), q)
    if up is not None:
        dorsal = axes(adjusted)[:, 1]
        desired = unit(up - d * (d @ up))
        roll = math.atan2(d @ np.cross(dorsal, desired), dorsal @ desired)
        adjusted = product(rotation(d, roll), adjusted)
    return adjusted


class Attitude:
    def __init__(self, q, rate_deg_s):
        self.q = unit(q, 4)
        self.goal = self.q.copy()
        self.omega = np.zeros(3)
        self.remaining = 0.0
        self.sequence = -1
        self.rate = math.radians(rate_deg_s)
        self.program = None
        self.prefix = None
        self.tracking = None
        self.tracking_due = 0.

    def follow(self, program, delay):
        """Retain the old motion up to a confirmed activation boundary."""
        self.prefix = deepcopy(self) if delay > 0. else None
        self.tracking = None
        self.program = program
        self.elapsed = -delay
        self.advance(0.)

    def nozzle(self):
        if self.program is None:
            return 0.
        if self.elapsed < 0.:
            return self.prefix.nozzle()
        return self.program.nozzle(self.elapsed)

    def edges(self, start, end, spacing):
        if self.program is None:
            until = min(end, self.remaining/self.rate)
            if until > start:
                count = math.ceil((until-start)*self.rate/spacing)
                yield from np.linspace(start, until, count+1)
            return
        if self.prefix is not None and start < -self.elapsed:
            yield from self.prefix.edges(start, min(end, -self.elapsed), spacing)
        for at in self.program.edges(self.elapsed+start, self.elapsed+end, spacing):
            yield min(end, max(start, at-self.elapsed))

    def command(self, goal, sequence):
        if sequence is not None and (type(sequence) is not int or sequence <= self.sequence):
            raise ValueError("Outdated pointing command")
        target = unit(goal, 4)
        self.program = self.prefix = None
        self.tracking = None
        self.tracking_due = 0.
        if target @ self.q < 0:
            target = -target
        if sequence is not None:
            self.sequence = sequence
        self.goal = target
        delta = product(self.q * (-1, -1, -1, 1), target)
        sine = np.linalg.norm(delta[:3])
        self.remaining = 2 * math.atan2(sine, abs(delta[3])) if sine > 1e-14 else 0.0
        self.omega = delta[:3] * (self.rate / sine) if sine > 1e-14 else np.zeros(3)

    def at(self, seconds):
        if self.program is not None:
            t = self.elapsed+seconds
            if t < 0.:
                return self.prefix.at(seconds)
            return self.program.sample(t)[0]
        if self.remaining <= seconds*self.rate:
            return self.goal
        if seconds <= 0:
            return self.q
        return product(self.q, rotation(self.omega, seconds*self.rate))

    def advance(self, seconds):
        if self.program is not None:
            self.elapsed += seconds
            if self.elapsed < 0.:
                self.prefix.advance(seconds)
                self.q, self.goal = self.prefix.q, self.prefix.goal
                self.omega, self.remaining = self.prefix.omega, self.prefix.remaining
                return
            self.prefix = None
            self.q, self.omega = self.program.sample(self.elapsed)
            self.goal = self.program.final
            self.remaining = 2.*math.acos(min(1., abs(float(self.q @ self.goal))))
            if self.elapsed >= self.program.end:
                self.q = self.goal
                self.omega = np.zeros(3)
                self.remaining = 0.
                self.program = None
        elif self.remaining:
            self.q = self.at(seconds)
            self.remaining = max(0.0, self.remaining - seconds*self.rate)
            if not self.remaining:
                self.omega[:] = 0

    def packet(self):
        result = dict(q=self.q.tolist(), goal=self.goal.tolist(), omega=self.omega.tolist(),
                      remaining_deg=math.degrees(self.remaining), sequence=self.sequence)
        if self.tracking:
            result["tracking"] = self.tracking.copy()
        if self.program is not None:
            result.update(automatic=self.program.automatic, nozzle_deg=math.degrees(self.nozzle()))
        return result
