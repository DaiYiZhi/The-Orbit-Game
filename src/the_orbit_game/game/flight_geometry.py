"""Numeric adapters for the local game's synchronous Jolt query and port telemetry."""
from __future__ import annotations

import ctypes as ct
from copy import deepcopy
import math

import numpy as np

from the_orbit_game.maneuvers.native import NativeContext, NativePlan, library
from the_orbit_game.maneuvers.dynamics import Execution
from the_orbit_game.maneuvers.model import parse_plan
from .flight_attitude import axes
from .ship_native import Mount, core


_Doubles = ct.POINTER(ct.c_double)
_Port = ct.c_double * 10
_PortState = ct.c_double * 14


def port_state(delta, a, pose_a, b, pose_b, speed):
    """Use the IAS15 differential directly, including the two rotating arms."""
    own = _Port(*a["position_m"], *pose_a.q, *pose_a.omega)
    other = _Port(*b["position_m"], *pose_b.q, *pose_b.omega)
    result = _PortState()
    NativeContext.check(library().the_orbit_game_fc_port_state((ct.c_double*6)(*delta), own, other,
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


class _ShipBatch:
    """Position-only rows for one sweep layout. Never copied to another world."""

    def __init__(self, mounts, keys, spacing):
        self.keys = keys
        self.rows = (Mount*sum(len(mounts[k][1]) for k in keys))()
        self.parts = {}
        self.pinned = {}
        self.fixed_q = {}
        self.programs = {}
        self.rotating = []
        self.edges = (ct.c_double*16)()
        offset = 0
        for key in keys:
            profile, shapes = mounts[key]
            entries = []
            for slot, arm in shapes:
                row = self.rows[offset]
                row.mass = ct.pointer(profile.native)
                row.slot = slot
                row.arm[:] = arm
                row.spacing = spacing[key]
                entries.append(row)
                offset += 1
            self.parts[key] = entries

    def unchanged(self, tracks, poses):
        """The steady burn path needs no buffer writes or repacking."""
        if len(self.fixed_q) != len(self.keys) or self.keys != tracks.keys():
            return False
        for key, track in tracks.items():
            if len(track) != 1:
                return False
            pinned = self.pinned.get(key)
            if not pinned or len(pinned) != 1:
                return False
            plan, epoch = pinned[0]
            exe, pose = track[0], poses[key]
            if (plan.plan is not exe.plan or plan.fuel != exe.initial_fuel_kg or epoch != exe.start_time_s
                    or pose.program is not None or pose.remaining or self.fixed_q[key] is not pose.q):
                return False
        return True

    def bind(self, key, pose, profile, fuel, track):
        rows = self.parts[key]
        if track:
            previous = self.pinned.get(key)
            # Keep an owner for every borrowed plan handle, including a
            # superseded revision until the last Jolt chord has been read.
            if previous is None or not _same_track(previous, track):
                pinned = tuple((_plan_for_geometry(e, profile.dry), e.start_time_s) for e in track)
                for row in rows:
                    row.plan, row.epoch = pinned[0][0].handle, pinned[0][1]
                    row.pending = pinned[1][0].handle if len(pinned) == 2 else None
                    row.replacement = pinned[1][1] if len(pinned) == 2 else 0.
                self.pinned[key] = pinned
        else:
            for row in rows:
                row.plan = row.pending = None
                row.fuel = fuel
            self.pinned.pop(key, None)

        program = pose.program
        self.fixed_q.pop(key, None)
        if pose.prefix is not None or (pose.remaining and program is None) or (
                program is not None and program.arcs and program.native_arcs is None):
            # A future handover can cross several nested programs. Evaluate
            # only these exceptional orientations through the existing cursor.
            self.rotating.append((pose, rows))
            self.programs.pop(key, None)
            for row in rows:
                row.count = 0
            return
        arcs = program.native_arcs if program else None
        if not arcs:
            self.fixed_q[key] = pose.q
            self.programs.pop(key, None)
        elif self.programs.get(key) is program:
            for row in rows:
                row.elapsed = pose.elapsed
            return
        else:
            self.programs[key] = program
        for row in rows:
            if arcs:
                row.q[:] = program.initial
                row.arcs, row.count, row.elapsed = arcs, len(arcs), pose.elapsed
            else:
                row.count = 0
                row.q[:] = row.end_q[:] = pose.q

    def boundaries(self, times, epoch, start, end):
        for pose, rows in self.rotating:
            times.update(min(end, max(start, epoch+t)) for t in
                         pose.edges(start-epoch, end-epoch, rows[0].spacing))
        n = ct.c_size_t()
        while True:
            code = core().the_orbit_game_fc_ship_edges(self.rows, len(self.rows), epoch, start, end,
                                             self.edges, len(self.edges), ct.byref(n))
            if code != 12:
                NativeContext.check(code)
                break
            self.edges = (ct.c_double*n.value)()
        if n.value:
            times.update(self.edges[:n.value])

    def apply(self, epoch, start, end, result):
        for pose, rows in self.rotating:
            first, last = pose.at(start), pose.at(end)
            for row in rows:
                row.q[:], row.end_q[:] = first, last
        NativeContext.check(core().the_orbit_game_fc_ship_sweep(self.rows, len(self.rows), epoch, start, end,
                                                      result.ctypes.data_as(_Doubles), result.size))


def _plan_for_geometry(exe, dry):
    # Detached review plans have no live handles. The fuel law uses no
    # particle references, so compile a private plan without binding a world.
    plan = exe._compiled
    if plan and plan.plan is exe.plan and plan.fuel == exe.initial_fuel_kg and plan.dry == dry:
        return plan
    return NativePlan(exe.plan, exe.initial_fuel_kg, dry, {})


def _same_track(pinned, track):
    return len(pinned) == len(track) and all(
        plan.plan is exe.plan and epoch == exe.start_time_s and plan.fuel == exe.initial_fuel_kg
        for (plan, epoch), exe in zip(pinned, track))


class SweepLayout:
    """Pin numeric columns for an immutable roster. Mutable output is call-local."""

    def __init__(self, indices, radii, mounts=None):
        self.count = len(indices)
        if (len(radii) != self.count or self.count > 65536
                or any(type(i) is not int or not 0 <= i < 2**31 for i in indices)):
            raise ValueError("Invalid sweep shape mapping")
        self.indices = (ct.c_int32*self.count)(*indices)
        self.radii = (ct.c_double*self.count)(*radii)
        self.fill = library().the_orbit_game_fc_sweep_rows
        self.mounts = mounts or {}
        # The legacy port sweep uses 0.1 degrees at 14.65 m. Bound the same
        # chord error for ship-specific arms, including off-centre hulls.
        self.spacing = {}
        for key, (profile, parts) in self.mounts.items():
            radius = max(math.dist(p, c) for _, p in parts for c in profile.centers)
            self.spacing[key] = min(math.pi, math.sqrt(8.*5.6e-6/radius)) if radius else math.pi
        self.dirty = set(self.mounts)
        self.batch = None
        if self.mounts:
            self.offsets = np.zeros((self.count, 3))

    def bind_bounds(self, bodies, owners, ports):
        """Enclose each shape about its sampled body for every attitude and fuel stage."""
        extents = (ct.c_double*bodies)()
        groups = (ct.c_uint32*bodies)()
        for slot, i in enumerate(self.indices):
            groups[i] = owners[slot]
            extents[i] = max(extents[i], self.radii[slot])
        for slot, _, arm in ports:
            i = self.indices[slot]
            extents[i] = max(extents[i], math.hypot(*arm)+self.radii[slot])
        for profile, parts in self.mounts.values():
            for slot, arm in parts:
                i = self.indices[slot]
                reach = max(math.dist(arm, center) for center in profile.centers)
                extents[i] = max(extents[i], reach+self.radii[slot])
        self.bounds = extents, groups

    def _check_rows(self, rows):
        if (rows.ndim != 3 or rows.shape[1:] != (len(self.bounds[0]), 6) or len(rows) < 2
                or rows.dtype != np.float64 or not rows.flags.c_contiguous or not rows.flags.aligned):
            raise ValueError("Invalid sweep trajectory")

    def candidates(self, rows):
        """Return all possible participating bodies per original chord."""
        self._check_rows(rows)
        extents, groups = self.bounds
        mask = np.empty((len(rows)-1, len(extents)), dtype=np.uint8)
        NativeContext.check(library().the_orbit_game_fc_sweep_candidates(
            rows.ctypes.data_as(_Doubles), len(rows), len(extents), extents, groups,
            mask.ctypes.data_as(ct.POINTER(ct.c_uint8)), mask.size))
        return mask

    def compact(self, rows, ports, poses, mask, chords, intervals, epoch):
        """Preserve roster order and all shapes belonging to each candidate."""
        self._check_rows(rows)
        if (mask.shape != (len(rows)-1, rows.shape[1]) or not len(chords)
                or len(chords) != len(intervals)):
            raise ValueError("Invalid sweep selection")
        active = mask[chords].any(axis=0)
        slots = np.flatnonzero(active[np.ctypeslib.as_array(self.indices)]).astype(np.int32)
        if self.batch is not None or any(poses[k].program is not None for _, k, _ in ports):
            # Time-varying centres and nested steering keep their existing
            # one-sided fuel samples and orientation cursors.
            return slots, np.stack([self.rows(rows[i], rows[i+1], ports, poses, a-epoch, b-epoch)[slots]
                                    for i, (a, b) in zip(chords, intervals, strict=True)])
        packed, _ = self._pack_ports(ports, poses)
        offsets = self.offsets.ctypes.data_as(_Doubles) if self.mounts else None
        out = np.empty((len(chords), len(slots), 7), dtype="<f8")
        times = np.ascontiguousarray(intervals, dtype=np.float64)-epoch
        indices = np.ascontiguousarray(chords, dtype=np.int32)
        if times.shape != (len(chords), 2) or indices.ndim != 1:
            raise ValueError("Invalid sweep intervals")
        ints = ct.POINTER(ct.c_int32)
        NativeContext.check(library().the_orbit_game_fc_sweep_batch(
            rows.ctypes.data_as(_Doubles), len(rows), rows.shape[1], self.indices, self.radii,
            self.count, packed, len(ports), offsets, slots.ctypes.data_as(ints), len(slots),
            indices.ctypes.data_as(ints), times.ctypes.data_as(_Doubles), len(chords),
            out.ctypes.data_as(_Doubles), out.size))
        return slots, out

    def prepare(self, poses, fuels, tracks, times, epoch, start, end, *, live=False):
        """Repack only changed bindings. Coast rows need no per-chord sampling."""
        self.epoch = epoch
        if (live and self.batch is not None and self.dirty == self.batch.keys
                and self.batch.unchanged(tracks, poses)):
            self.batch.boundaries(times, epoch, start, end)
            return
        pending = self.dirty | tracks.keys() if live else self.mounts
        moving = set()
        idle = []
        for k in pending:
            pose = poses[k]
            if pose.program is not None or pose.remaining or k in tracks:
                moving.add(k)
            else:
                idle.append(k)
        if idle:
            fixed = _ShipBatch(self.mounts, idle, self.spacing)
            for k in idle:
                fuel = fuels[k].fuel_mass_kg if live else fuels[k]
                fixed.bind(k, poses[k], self.mounts[k][0], fuel, None)
            scratch = np.zeros((self.count, 7))
            fixed.apply(epoch, 0., 0., scratch)
            for k in idle:
                for slot, _ in self.mounts[k][1]:
                    self.offsets[slot] = scratch[slot, 1:4]
        if not moving:
            self.dirty.clear()
            self.batch = None
            return
        self.dirty = moving.copy()
        if self.batch is None or self.batch.keys != moving:
            self.batch = _ShipBatch(self.mounts, moving, self.spacing)
            for k in moving:
                for slot, _ in self.mounts[k][1]:
                    self.offsets[slot] = 0.
        batch = self.batch
        batch.rotating.clear()
        for k in moving:
            fuel = fuels[k].fuel_mass_kg if live else fuels[k]
            batch.bind(k, poses[k], self.mounts[k][0], fuel, tracks.get(k))
        batch.boundaries(times, epoch, start, end)

    @staticmethod
    def _pack_ports(ports, poses):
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
        return packed, programmed

    def rows(self, before, after, ports, poses, start, end):
        before = np.require(before, dtype=np.float64, requirements=["C", "A"])
        after = np.require(after, dtype=np.float64, requirements=["C", "A"])
        if before.ndim != 2 or before.shape != after.shape or before.shape[1] not in (3, 6):
            raise ValueError("Invalid sweep endpoints")
        packed, programmed = self._pack_ports(ports, poses)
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
            if self.batch is not None:
                self.batch.apply(self.epoch, start, end, result)
        return result
