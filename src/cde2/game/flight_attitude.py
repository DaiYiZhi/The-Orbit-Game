"""Flight attitude in XYZW order. Body -Z is forward, +Y dorsal and +X starboard."""

from __future__ import annotations

import math

import numpy as np

from cde2.maneuvers.model import Direction, MAX_KEYS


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

    if start >= pose.remaining/pose.rate:
        return Direction("vector", vector=forward(start))
    elapsed = max(0., -start)
    keys = []
    if elapsed:
        keys = [(t, v) for t, v in previous.keys if t < elapsed]
        if not keys:
            keys.append((0., previous.vector))
    until = min(duration, pose.remaining/pose.rate-start)
    count = max(1, math.ceil((until-elapsed)*pose.rate/math.radians(5.)))
    keys.append((elapsed, forward(start+elapsed)))
    for i in range(1, count):
        t = elapsed+(until-elapsed)*i/count
        keys.append((t, forward(start+t)))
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

    def command(self, goal, sequence):
        if sequence is not None and (type(sequence) is not int or sequence <= self.sequence):
            raise ValueError("Outdated pointing command")
        target = unit(goal, 4)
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
        if self.remaining <= seconds*self.rate:
            return self.goal
        if seconds <= 0:
            return self.q
        return product(self.q, rotation(self.omega, seconds*self.rate))

    def advance(self, seconds):
        if self.remaining:
            self.q = self.at(seconds)
            self.remaining = max(0.0, self.remaining - seconds*self.rate)
            if not self.remaining:
                self.omega[:] = 0

    def packet(self):
        return dict(q=self.q.tolist(), goal=self.goal.tolist(), omega=self.omega.tolist(),
                    remaining_deg=math.degrees(self.remaining), sequence=self.sequence)
