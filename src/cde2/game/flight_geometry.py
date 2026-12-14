"""Numeric adapters for the local game's synchronous Jolt query and port telemetry."""
from __future__ import annotations

import ctypes as ct
from copy import deepcopy
import math

import numpy as np

from cde2.maneuvers.native import NativeContext, library
from cde2.maneuvers.dynamics import Execution
from cde2.maneuvers.model import parse_plan
from .flight_attitude import axes


_Doubles = ct.POINTER(ct.c_double)
_Port = ct.c_double * 10
_PortState = ct.c_double * 14


def port_state(delta, a, pose_a, b, pose_b, speed):
    """Use the IAS15 differential directly, including the two rotating arms."""
    own = _Port(*a["position_m"], *pose_a.q, *pose_a.omega)
    other = _Port(*b["position_m"], *pose_b.q, *pose_b.omega)
    result = _PortState()
    NativeContext.check(library().cde2_fc_port_state((ct.c_double*6)(*delta), own, other,
                                                     speed, result, len(result)))
    return dict(gap_m=-result[2], closing_m_s=result[5], offset_m=result[:2], drift_m_s=result[3:5],
                angle_deg=result[6], roll_deg=result[7], align_direction=result[8:11],
                suggested_mm_s=result[11:14])


def fuel_tracks(flight, mounts, proposal=None, *, live=False):
    """Freeze only active fuel schedules. A preview owns no native handles."""
    tracks = {}
    for k, old in flight.executions.items():
        if k not in mounts or old.status not in ("running", "scheduled"):
            continue
        # A live window holds a reference to the immutable plan/epoch until
        # the transaction ends. A worker must never share its native handle.
        tracks[k] = (old if live else deepcopy(old),)
        if k in flight.replacements:
            at, plan = flight.replacements[k]
            remaining = old.committed_fuel_at(at, flight.crafts[k].dry_mass_kg)
            tracks[k] += (Execution(plan, at, remaining),)
    if proposal is not None and proposal["body_id"] in mounts:
        k = proposal["body_id"]
        at = proposal["effective_time_s"]
        craft = flight.crafts[k]
        old = tracks.get(k, ())[:1] if proposal.get("replace_active") else ()
        fuel = old[0].committed_fuel_at(at, craft.dry_mass_kg) if old else craft.fuel_mass_kg
        tracks[k] = (*old, Execution(parse_plan(proposal["plan"]), at, fuel))
    return tracks


def fuel_at(track, dry, t, left):
    if len(track) == 2 and (t < track[1].start_time_s or left and t == track[1].start_time_s):
        return track[0].fuel_at(t, dry, left=left)
    return track[-1].fuel_at(t, dry, left=left)


def _fuel_edges(times, track, profile, start, end):
    for exe in track:
        for node in exe.plan.segments:
            for t in (exe.start_time_s+node.start_s, exe.start_time_s+node.end_s):
                if start < t < end:
                    times.add(t)
    # Split the sweep at tank switches without adding IAS15 stops.
    hi = fuel_at(track, profile.dry, start, False)
    lo = fuel_at(track, profile.dry, end, True)
    if lo >= hi:
        return
    for limit in profile.limits[:-1]:
        if lo < limit < hi:
            a, b = start, end
            for _ in range(52):
                mid = .5*(a+b)
                if mid == a or mid == b:
                    break
                if fuel_at(track, profile.dry, mid, False) > limit:
                    a = mid
                else:
                    b = mid
            if start < b < end:
                times.add(b)


class _CoordinatedBurn:
    """One mass curve, many fixed orientations. Keep each ship's own basis."""

    def __init__(self, keys, mounts, poses):
        self.keys = keys
        self.attitudes = [poses[k].q for k in keys]
        slots, arms, rotations = [], [], []
        for k, q in zip(keys, self.attitudes):
            basis = axes(q)
            for slot, p in mounts[k][1]:
                slots.append(slot)
                arms.append(basis @ p)
                rotations.append(basis)
        self.slots = np.asarray(slots, dtype=np.intp)
        self.arms = np.stack(arms)
        self.rotations = np.stack(rotations)

    def matches(self, keys, poses):
        return self.keys == keys and all(poses[k].q is q for k, q in zip(keys, self.attitudes))

    def offsets(self, profile, track, time, left):
        fuel = fuel_at(track, profile.dry, time, left)
        return self.arms - self.rotations @ profile.center(fuel)


class SweepLayout:
    """Pin numeric columns for an immutable roster. Mutable output is call-local."""

    def __init__(self, indices, radii, mounts=None):
        self.count = len(indices)
        if (len(radii) != self.count or self.count > 65536
                or any(type(i) is not int or not 0 <= i < 2**31 for i in indices)):
            raise ValueError("Invalid sweep shape mapping")
        self.indices = (ct.c_int32*self.count)(*indices)
        self.radii = (ct.c_double*self.count)(*radii)
        self.fill = library().cde2_fc_sweep_rows
        self.mounts = mounts or {}
        # The legacy port sweep uses 0.1 degrees at 14.65 m. Bound the same
        # chord error for ship-specific arms, including off-centre hulls.
        self.spacing = {}
        for key, (profile, parts) in self.mounts.items():
            radius = max(math.dist(p, c) for _, p in parts for c in profile.centers)
            self.spacing[key] = min(math.pi, math.sqrt(8.*5.6e-6/radius)) if radius else math.pi
        self.cached = {}
        self.moving = []
        self.dirty = set(self.mounts)
        self.groups = {}
        self.batches = []
        if self.mounts:
            self.offsets = np.zeros((self.count, 3))

    def prepare(self, poses, fuels, tracks, times, epoch, start, end, *, live=False):
        """Cache coasting offsets once. Only a slew or a burn needs sampling."""
        self.moving.clear()
        self.batches.clear()
        self.epoch = epoch
        pending = self.dirty | tracks.keys() if live else self.mounts
        self.dirty.clear()
        groups = {}
        # Match the complete fuel law, not just a shared type or a matching
        # balance. Never combine a revision, a rotating hull or a multi-burn.
        if live and len(tracks) >= 8:
            for k, track in tracks.items():
                pose = poses[k]
                if len(track) != 1 or pose.program is not None or pose.remaining:
                    continue
                exe = track[0]
                if len(exe.plan.segments) != 1 or exe.plan.segments[0].kind != "burn":
                    continue
                node = exe.plan.segments[0]
                signature = (id(self.mounts[k][0]), exe.start_time_s, exe.initial_fuel_kg,
                             node.start_s, node.duration_s, node.isp_s, node.thrust_curve)
                groups.setdefault(signature, []).append(k)
        active = {}
        for signature, keys in groups.items():
            if len(keys) < 8:
                continue
            batch = self.groups.get(signature)
            if batch is None or not batch.matches(keys, poses):
                batch = _CoordinatedBurn(keys, self.mounts, poses)
                self.offsets[batch.slots] = 0.
                for key in keys:
                    self.cached.pop(key, None)
            active[signature] = batch
            profile, track = self.mounts[keys[0]][0], tracks[keys[0]]
            _fuel_edges(times, track, profile, start, end)
            self.batches.append((batch, profile, track))
            self.dirty.update(keys)
            pending.difference_update(keys)
        self.groups = active
        for k in pending:
            profile, parts = self.mounts[k]
            pose = poses[k]
            fuel = fuels[k].fuel_mass_kg if live else fuels[k]
            track = tracks.get(k)
            if pose.program is not None or pose.remaining or track:
                self.dirty.add(k)
                if pose.program is not None or pose.remaining:
                    times.update(min(end, max(start, epoch+t))
                                 for t in pose.edges(start-epoch, end-epoch, self.spacing[k]))
                if track:
                    _fuel_edges(times, track, profile, start, end)
                self.moving.append((pose, profile, parts, fuel, track))
                if self.cached.pop(k, None) is not None:
                    for slot, _ in parts:
                        self.offsets[slot] = 0.
                continue
            old = self.cached.get(k)
            if old is not None and old[0] is pose.q and old[1] == fuel:
                continue
            center = profile.center(fuel)
            basis = axes(pose.q)
            for slot, p in parts:
                self.offsets[slot] = basis @ (p-center)
            self.cached[k] = pose.q, fuel

    def rows(self, before, after, ports, poses, start, end):
        before = np.require(before, dtype=np.float64, requirements=["C", "A"])
        after = np.require(after, dtype=np.float64, requirements=["C", "A"])
        if before.ndim != 2 or before.shape != after.shape or before.shape[1] not in (3, 6):
            raise ValueError("Invalid sweep endpoints")
        packed = None
        programmed = []
        if ports:
            packed = (ct.c_double*(17*len(ports)))()
            for j, (slot, key, center) in enumerate(ports):
                pose = poses[key]
                if pose.program is not None:
                    # The native constant-rate shortcut cannot span a timed
                    # multi-arc attitude. Add the arm to the relative row below.
                    programmed.append((slot, pose, center))
                    center = (0., 0., 0.)
                    packed[17*j:17*(j+1)] = (slot, *center, *pose.q, *pose.q, 0., 0., 0., 0., pose.rate)
                    continue
                packed[17*j:17*(j+1)] = (slot, *center, *pose.q, *pose.goal, *pose.omega, pose.remaining, pose.rate)
        result = np.empty((self.count, 7), dtype="<f8")
        NativeContext.check(self.fill(before.ctypes.data_as(_Doubles), after.ctypes.data_as(_Doubles),
            *before.shape, self.indices, self.radii, self.count, packed, len(ports), start, end,
            result.ctypes.data_as(_Doubles), result.size))
        for slot, pose, center in programmed:
            # The leading column is the Jolt sphere radius.
            result[slot, 1:4] += axes(pose.at(start)) @ center
            result[slot, 4:7] += axes(pose.at(end)) @ center
        if self.mounts:
            result[:, 1:4] += self.offsets
            result[:, 4:7] += self.offsets
            for batch, profile, track in self.batches:
                result[batch.slots, 1:4] += batch.offsets(profile, track, self.epoch+start, False)
                result[batch.slots, 4:7] += batch.offsets(profile, track, self.epoch+end, bool(end > start))
            for pose, profile, parts, fuel, track in self.moving:
                # Port edges can be NumPy scalars. The native fuel ABI takes
                # an integer flag, not a NumPy comparison result.
                for t, col, left in ((start, 1, False), (end, 4, bool(end > start))):
                    mass = fuel_at(track, profile.dry, self.epoch+t, left) if track else fuel
                    center = profile.center(mass)
                    basis = axes(pose.at(t))
                    for slot, p in parts:
                        result[slot, col:col+3] += basis @ (p-center)
        return result
