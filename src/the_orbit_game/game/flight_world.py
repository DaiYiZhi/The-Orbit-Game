"""A disposable, single-owner Rail/IAS15 flight world with Jolt contact authority."""
from __future__ import annotations

from contextlib import closing
from copy import copy, deepcopy
from dataclasses import replace
from fractions import Fraction
from functools import lru_cache
import math
import time
from threading import Lock
from types import SimpleNamespace

import numpy as np

from the_orbit_game.maneuvers.native import NativeSampler
from the_orbit_game.maneuvers.model import G0, MAX_KEYS, orbital_basis
from the_orbit_game.maneuvers.preview import restore
from the_orbit_game.streams.rail_table import RailTable
from the_orbit_game.streams.rail_dynamics import RailDrivenReboundRuntime
from .contacts import JoltContacts, MAX_BATCH_FRAMES, MAX_BATCH_ROWS
from .flight_attitude import axes, nose_direction, pointing, rolled
from .flight_geometry import SweepLayout, fuel_at, fuel_tracks, port_state
from .flight_steering import Steering
from .flight_levels import deploy, level_file, scene_index
from .flight_planner import FlightService


# Maximum port-centre chord sagitta < 6 micrometres at a 14.65 m lever arm.
PORT_SWEEP_RAD = math.radians(.1)
# Keep the navigation anchor within roughly 2 micrometres per binary64
# coordinate step. Only select a Rail tangent that at least halves the radius.
REBASE_RADIUS_M = 2.**33
REALTIME_HZ = 20
# The native trajectory sampler bounds the product of epochs and body IDs.
MAX_TRAJECTORY_ROWS = 262144


class FlightWorld:
    def __init__(self, scene_id=None, *, seed=None, scenes=None, data_root=None, ship_templates=None):
        levels = scene_index() if scenes is None else scenes
        scene = next((deepcopy(s) for s in levels if s["source"] == "rail" and
                      (scene_id is None or s["id"] == scene_id)), None)
        if not scene or scene["source"] != "rail":
            raise ValueError("Unsupported local flight scene")
        if seed is not None:
            if type(seed) is not int:
                raise ValueError("Invalid scene seed")
            scene["seed"] = seed
        self.scene, self.end_s = scene, float(scene["coverage_s"])
        self.epoch, self.axes = scene["epoch"], scene["axes"]
        self.events = []
        self.event_sink = None
        self.paused = True
        self.frame = 1
        self._tick_epoch = 0.
        self._ticks = 0
        self.motion_revision = 0
        self.window_timings = None
        self.changed_poses = set()
        self.changed_centers = set()
        self.locked = {}
        self.allowed = set()
        self.nose_plans = set()
        self.capture_plan = None
        self.tour_schedule = None
        self.tour_goal = None
        self._touching = set()
        self.jolt = None
        self._prediction_jolt = None
        self._prediction_lock = Lock()
        from .flight_ephemeris import RECIPES, journey_rail
        self.expedition = scene["id"] in RECIPES
        if self.expedition:
            path = journey_rail(scene)
        else:
            path = level_file(scene["rail"])
        self.table = RailTable(path, verify_all=True)
        self.service = FlightService(lambda: self.flight, end_time=self.end_s, snapshot=self._snapshot)
        self.session_id = self.service.instance_id
        try:
            self.ship_templates = {} if ship_templates is None else ship_templates
            self.bodies, ships, self._attitudes = deploy(
                scene, self.table, data_root=data_root, templates=self.ship_templates)
            self.service.attitude_for_burn = self._attitudes.__getitem__
            self.service.steering_for_burn = self.steering_initial
            self.inertial_origin = self._rail_tangent(scene["primary"], 0., 0)
            args = SimpleNamespace(_maneuver_service=self.service, rail_grouping="single-v1")
            runtime = RailDrivenReboundRuntime(self.table, args, ships, 0., inertial_origin=self.inertial_origin)
            self.flight = runtime.flight
            if self.flight is None or self.flight.native is None:
                raise RuntimeError("Local flight requires native Rail IAS15")
            for ship in ships:
                if "relative_to" in ship:
                    self.flight.bind_pair((ship["body_id"], ship["relative_to"]))
            self._pair = self.flight.relative_pair
            self._anchor_id = self._pair[1] if self._pair else ships[0]["body_id"]
            self.reader = NativeSampler(self.flight, self.bodies)
            self.jolt = JoltContacts()
            self._shapes = self._layout(self.bodies)
            self._prepare_hulls(0., 0., set(), {})
            initial = self.state_rows()[:, :3]
            if self._contacts(self._shapes, 0., 0., initial, initial):
                raise ValueError("Flight scene starts in contact")
        except BaseException:
            self.close()
            raise

    def close(self):
        try:
            self.service.close(wait=True)
        finally:
            if self.jolt is not None:
                self.jolt.close()
                self.jolt = None
            if self._prediction_jolt is not None:
                self._prediction_jolt.close()
                self._prediction_jolt = None
            self.table.close()

    @property
    def stopped(self):
        return self.time_s >= self.end_s

    @property
    def time_s(self):
        return float(self.flight.sim.t)

    @property
    def origin_revision(self):
        return self.inertial_origin["revision"]

    def _rail_tangent(self, key, epoch, revision):
        state = self.table.sample_selected(epoch, [self.bodies[key]["index"]])[0]
        return dict(kind="linear-v1", body_id=key, epoch_s=epoch, revision=revision,
                    position_ssb_m=list(state[:3]), velocity_ssb_m_s=list(state[3:]))

    def _anchor_tangent(self, particle):
        old = self.inertial_origin
        # This path runs only at a migration in deep space. Round the SSB
        # descriptor once, even if a very long extrapolation cancels out.
        dt = Fraction(self.time_s) - Fraction(old["epoch_s"])
        velocity = old["velocity_ssb_m_s"]
        position = [float(Fraction(x) + dt*Fraction(v) + dx)
                    for x, v, dx in zip(old["position_ssb_m"], velocity, map(Fraction, particle.xyz))]
        return dict(kind="linear-v1", body_id=self._anchor_id, epoch_s=self.time_s,
                    position_ssb_m=position, velocity_ssb_m_s=[v+dv for v, dv in zip(velocity, particle.vxyz)],
                    revision=self.origin_revision+1)

    def _maybe_rebase(self):
        """Run only between completed Jolt transactions, including after lock."""
        flight = self.flight
        if self.stopped or flight._forces:
            return
        # The anchor is an ordinary particle before docking and the shared
        # centre of mass afterwards. Never include the differential particle.
        p = flight.sim.particles[flight.body_indices[self._anchor_id]]
        if math.hypot(p.x, p.y, p.z) < REBASE_RADIUS_M:
            return
        rails = flight.native.rail_sample(self.time_s)
        nearest, radius = None, REBASE_RADIUS_M/2
        for key, i in flight.native.rail_indices.items():
            distance = math.dist(p.xyz, rails[6*i:6*i+3])
            if distance < radius and self.bodies[key]["mu"] > 0:
                nearest, radius = key, distance
        origin = (self._rail_tangent(nearest, self.time_s, self.origin_revision+1)
                  if nearest else self._anchor_tangent(p))
        flight.native.rebase(origin)
        self.inertial_origin = origin
        self.motion_revision += 1
        self.service.invalidate_origin()

    def _checkpoint(self):
        snapshot = self.flight.snapshot()
        snapshot["rail"] = dict(path=str(self.table.path), softening=0., descriptor=self.table.descriptor.to_dict(),
                                inertial_origin=deepcopy(self.inertial_origin))
        return snapshot

    def step_preview(self):
        """Fork a paused step without sharing integrator, contacts or event sinks."""
        preview = copy(self)
        preview.flight, preview.table = restore(self._checkpoint())
        preview.jolt = preview._prediction_jolt = None
        preview._prediction_lock = Lock()
        preview.service = FlightService(lambda: preview.flight, end_time=self.end_s)
        preview.service.context_revision = self.service.context_revision
        try:
            # Deployment metadata is immutable. Everything a step may change,
            # including a port lock or a rebase, belongs to the private world.
            preview.events = []
            if self.expedition:
                preview.bodies = {k: dict(body) for k, body in self.bodies.items()}
            preview.event_sink = preview.window_timings = None
            preview._attitudes = deepcopy(self._attitudes)
            preview.changed_poses = set()
            preview.changed_centers = set()
            preview.locked = self.locked.copy()
            preview.allowed = self.allowed.copy()
            preview.nose_plans = self.nose_plans.copy()
            preview._touching = self._touching.copy()
            preview.inertial_origin = deepcopy(self.inertial_origin)
            preview.reader = NativeSampler(preview.flight, self.bodies)
            preview._shapes = preview._layout(self.bodies)
            preview.jolt = JoltContacts()
            return preview
        except BaseException:
            preview.close()
            raise

    def _snapshot(self):
        snapshot = self._checkpoint()
        snapshot.update(origin_revision=self.origin_revision, context_revision=self.service.context_revision,
                        motion_revision=self.motion_revision)
        if self.expedition:
            snapshot["journey"] = True
            if self.tour_schedule and self.time_s<self.tour_schedule[2]:
                snapshot["tour_schedule"] = self.tour_schedule
        if self.scene.get("fleet"):
            snapshot["fleet"] = True
        snapshot["contact_extents_m"] = {k: v["extent"] for k, v in self.bodies.items()}
        if self._pair and self.locked:
            snapshot["rigid_pair"] = self._pair
        snapshot["render_indices"] = {k: v["index"] for k, v in self.bodies.items()}
        snapshot["rail_future_frames"] = {k: v["primary"] for k, v in self.bodies.items() if v["ship"]}
        return snapshot

    def state_rows(self):
        """FP64 metres and metres/second in the scene's translating inertial frame."""
        return self.reader.sample()

    def attitudes(self, keys=None):
        result = {key: dict(self._attitudes[key].packet(), locked_to=self.locked.get(key))
                  for key in (self._attitudes if keys is None else keys)}
        mounts = self._shapes[1].mounts
        if mounts:
            for key in result.keys() & mounts.keys():
                result[key]["com_body_m"] = mounts[key][0].center(self.flight.crafts[key].fuel_mass_kg)
        return result

    def steering_initial(self, body, epoch):
        pose = deepcopy(self._attitudes[body])
        pose.advance(epoch-self.time_s)
        return pose.q.copy(), pose.omega.copy(), self.bodies[body]["hardware"].copy(), pose.nozzle()

    def center_updates(self, fuel_delta):
        """Sample each distinct balance once, in one bulk call per type."""
        groups = {}
        mounts = self._shapes[1].mounts
        for k, fuel in fuel_delta.items():
            if k not in mounts or k in self.changed_poses:
                continue
            profile = mounts[k][0]
            key = id(profile)
            if key not in groups:
                groups[key] = profile, {}
            groups[key][1].setdefault(fuel, []).append(self.bodies[k]["index"])
        updates = []
        for profile, balances in groups.values():
            if len(balances) == 1:
                fuel, slots = next(iter(balances.items()))
                updates.append(dict(com_body_m=profile.center(fuel), slots=slots))
            else:
                updates.extend(dict(com_body_m=c, slots=slots) for c, slots in
                               zip(profile.native.centers(balances), balances.values(), strict=True))
        return updates

    def _emit(self, kind, *, time_s=None, **fields):
        sequence = self.events[-1]["sequence"] + 1 if self.events else 1
        event = dict(kind=kind, sequence=sequence, time_s=self.time_s if time_s is None else time_s, **fields)
        self.events.append(event)
        del self.events[:-512]
        if self.event_sink is not None:
            self.event_sink(event)

    def _point_goal(self, body_id, tracking, *, following=False):
        """Resolve the original snap in the current simulation frame."""
        kind, key = tracking["kind"], tracking["id"]
        pose = self._attitudes[body_id]
        # Carry the commanded dorsal direction along the target path. The
        # physical hull may still be partway through the preceding roll.
        q = pose.goal if following else pose.q
        if not isinstance(key, str):
            raise ValueError("无效的持续对准目标")
        if kind in ("body", "align") and key in self.bodies and key != body_id:
            if kind == "body":
                return pointing(q, self._relative_state(key, body_id)[:3])
            self._ports(body_id, key)
            target = axes(self._attitudes[key].q)
            aligned = pointing(q, target[:, 2], up=target[:, 1])
            return rolled(aligned, tracking["roll_deg"]) if "roll_deg" in tracking else aligned
        if kind in ("rtn", "xyz") and key in ("0", "1", "2", "3", "4", "5"):
            axis = int(key)
            basis = np.eye(3)
            if kind == "rtn":
                relative = self._relative_state(body_id, self.bodies[body_id]["primary"])
                basis = np.asarray(orbital_basis(relative[:3], relative[3:], "RTN"))
            return pointing(q, basis[axis % 3] * (1 if axis < 3 else -1))
        raise ValueError("无法持续对准该目标")

    def point(self, body_id, direction=None, *, q=None, sequence=None, align_to=None, tracking=None,
              roll_delta_deg=None):
        if body_id not in self._attitudes or body_id in self.locked or self.stopped:
            raise ValueError("航天器无法转向")
        hardware = self.bodies[body_id]["hardware"]
        if not hardware["turn_deg_s"]:
            raise ValueError("本船没有姿控系统")
        pose = self._attitudes[body_id]
        if pose.program is not None and pose.program.automatic:
            raise ValueError("自动机动正在控制船体，请先中止计划再手动转向")
        if sum(x is not None for x in (direction, q, align_to, tracking, roll_delta_deg)) != 1:
            raise ValueError("Specify one pointing target")
        if roll_delta_deg is not None:
            if type(roll_delta_deg) not in (int, float) or not 0. < abs(roll_delta_deg) <= 180.:
                raise ValueError("滚转调整量应在 ±180° 以内且非零")
            goal = rolled(pose.goal, roll_delta_deg)
            tracking = pose.tracking
            if tracking and tracking["kind"] == "align":
                offset = math.remainder(tracking.get("roll_deg", 0.) + roll_delta_deg, 360.)
                tracking = dict(tracking, roll_deg=offset)
        elif tracking is not None:
            if not isinstance(tracking, dict) or tracking.keys() != {"kind", "id"}:
                raise ValueError("无效的持续对准目标")
            goal = self._point_goal(body_id, tracking)
        elif align_to is not None:
            goal = self._point_goal(body_id, dict(kind="align", id=align_to))
        elif q is not None:
            goal = q
        else:
            goal = pointing(pose.q, direction)
        steered = self._turn(body_id, goal, sequence, tracking)
        pose = self._attitudes[body_id]
        if self.bodies[body_id]["port"] or steered or "profile" in hardware:
            # Even an ordinary burn preview reviews the swept docking ports.
            self.service.invalidate()
        self.frame += 1
        extra = {}
        if "profile" in hardware:
            extra["com_body_m"] = hardware["profile"].center(self.flight.crafts[body_id].fuel_mass_kg)
        self._emit("point", bodies=[body_id], q=pose.q.tolist(), goal=pose.goal.tolist(), **extra)
        return pose.packet()

    def _turn(self, body_id, goal, sequence, tracking):
        hardware = self.bodies[body_id]["hardware"]
        pose = self._attitudes[body_id]
        updated = deepcopy(pose)
        updated.command(goal, sequence)
        if hardware.get("turn_delay_s") or "torque_nm" in hardware or "profile" in hardware:
            initial = self.steering_initial(body_id, self.time_s)
            fuel = self.flight.crafts[body_id].fuel_mass_kg
            updated.follow(Steering(initial, None, fuel, manual_goal=updated.goal), 0.)
        if tracking:
            updated.tracking = tracking.copy()
        steered = self.nose_plans and self._steer_burn(body_id, updated)
        self._attitudes[body_id] = updated
        if "profile" in hardware:
            self._shapes[1].dirty.add(body_id)
        self.changed_poses.add(body_id)
        return steered

    def _refresh_tracking(self, key):
        pose = self._attitudes[key]
        if not pose.tracking or self.time_s < pose.tracking_due:
            return
        try:
            goal = self._point_goal(key, pose.tracking, following=True)
            if goal @ pose.goal < 0.:
                goal = -goal
            if math.hypot(*(goal-pose.goal)) < 1.e-12:
                return
            if pose.program is not None:
                # Restarting a delayed, torque-limited slew every tick would
                # keep braking the ship. Finish the arc before correcting it.
                pose.goal = goal
                pose.remaining = 2.*math.acos(min(1., abs(float(pose.q @ goal))))
                return
            self._turn(key, goal, None, pose.tracking)
        except ValueError as exc:
            pose.tracking = None
            self.changed_poses.add(key)
            self._emit("tracking_ended", bodies=[key], reason=str(exc))

    def _steer_burn(self, body, pose):
        """Follow manual steering without changing burn timing or fuel."""
        flight = self.flight
        execution = flight.executions.get(body)
        if not execution or execution.status not in ("scheduled", "running"):
            return
        changes = []
        for epoch, plan in [(execution.start_time_s, execution.plan), flight.replacements.get(body, (0., None))]:
            if plan is None or (body, plan.id, plan.revision) not in self.nose_plans:
                continue
            segments = []
            for s in plan.segments:
                if epoch+s.end_s > self.time_s:
                    direction = nose_direction(pose, epoch+s.start_s-self.time_s, s.duration_s, s.direction)
                    if pose.tracking and epoch+s.start_s <= self.time_s:
                        # Keep the flown direction keys. Budget a start and a
                        # stop per correction, plus room for a 180° manual turn.
                        reserve = math.ceil(180./5.) + 4
                        corrections = max(1, (MAX_KEYS-reserve-len(direction.keys))//2)
                        pose.tracking_due = self.time_s + (epoch+s.end_s-self.time_s)/corrections
                    s = replace(s, direction=direction)
                segments.append(s)
            revised = replace(plan, segments=tuple(segments))
            revised.validate_times(epoch)
            changes.append((epoch, revised))
        if not changes:
            return
        for epoch, plan in changes:
            if plan.revision == execution.plan.revision:
                execution.plan = plan
                if body in flight._forces:
                    flight._forces[body] = execution.active(self.time_s)
                    flight._reset_forces = True
            else:
                flight.replacements[body] = epoch, plan
        flight.rebind()
        self.motion_revision += 1
        return True

    def _ports(self, own, target):
        a, b = self.bodies[own]["port"], self.bodies[target]["port"]
        if not a or not b or own == target or a["id"] != b["id"]:
            raise ValueError("没有兼容接口")
        return a, b

    def can_maneuver(self, body_id):
        return (not self.stopped and body_id in self.flight.crafts and body_id not in self.locked
                and self.bodies[body_id]["thrust_n"] is not None
                and not any(body_id in pair for pair in self.allowed))

    def _conflict(self, pair):
        for key, execution in self.flight.executions.items():
            if execution.status not in {"scheduled", "running"}:
                continue
            plans = [execution.plan]
            if key in self.flight.replacements:
                plans.append(self.flight.replacements[key][1])
            for plan in plans:
                for node in plan.segments:
                    if key in pair or node.direction.reference_body_id in pair:
                        return node.id
        return None

    def arm_lock(self, body_id, target_id, allowed=True):
        self._ports(body_id, target_id)
        pair = frozenset((body_id, target_id))
        if type(allowed) is not bool or self.stopped or pair.intersection(self.locked):
            raise ValueError("接口不可用")
        if allowed:
            conflict = self._conflict(pair)
            if conflict:
                raise ValueError("待执行节点与锁定冲突 " + conflict)
            if any(other != pair and pair.intersection(other) for other in self.allowed):
                raise ValueError("已有其他锁定授权")
            self.allowed.add(pair)
        else:
            self.allowed.discard(pair)
        self.frame += 1
        self.service.invalidate()

    def translation(self, body_id, target_id, port_mm_s):
        """Transform a proposed local mm/s correction without moving either body."""
        self._ports(body_id, target_id)
        delta = np.asarray(port_mm_s, dtype=float)
        if delta.shape != (3,) or not np.isfinite(delta).all():
            raise ValueError("无效平移量")
        return (axes(self._attitudes[target_id].q) @ (delta*.001)).tolist()

    def _relative_state(self, body_id, target_id):
        pair = self.flight.relative_pair
        if pair and (body_id, target_id) in (pair, pair[::-1]):
            # Read the differential IAS15 particle directly, even if both
            # members have moved far from their original deployment planet.
            p = self.flight.sim.particles[self.flight.body_indices[pair[0]]]
            delta = np.array([p.x, p.y, p.z, p.vx, p.vy, p.vz])
            if body_id != pair[0]:
                delta *= -1.
        elif self.locked.get(body_id) == target_id:
            offsets = self.flight.rigid_offsets_m
            delta = np.zeros(6)
            delta[:3] = np.subtract(offsets[body_id], offsets[target_id])
        else:
            # Unrelated ships need only two rows, even in a large fleet.
            rows = NativeSampler(self.flight, (body_id, target_id)).sample()
            delta = rows[0] - rows[1]
        return delta

    def pair_delta(self):
        if self._pair:
            return dict(ids=list(self._pair), state=self._relative_state(*self._pair).tolist())
        return None

    def proximity(self, body_id, target_id):
        delta = self._relative_state(body_id, target_id)
        distance = math.hypot(*delta[:3])
        try:
            a, b = self._ports(body_id, target_id)
        except ValueError:
            return dict(distance_m=distance, compatible=False)
        adjusted = []
        for key, port, sign in ((body_id, a, -1.), (target_id, b, 1.)):
            if mount := self._shapes[1].mounts.get(key):
                profile = mount[0]
                fuel = self.flight.crafts[key].fuel_mass_kg
                center = profile.center(fuel)
                port = dict(port, position_m=np.subtract(port["position_m"], center))
                exe = self.flight.executions.get(key)
                segment = exe.active(self.time_s) if exe else None
                if segment and fuel > 0.:
                    flow = segment.thrust(segment.elapsed_at(self.time_s, exe.start_time_s))/(G0*segment.isp_s)
                    arm = np.subtract(profile.stage(fuel).tank.center, center)
                    dc = -flow * arm / (profile.dry + fuel)
                    delta[3:] += sign * (axes(self._attitudes[key].q) @ dc)
            adjusted.append(port)
        reading = port_state(delta, adjusted[0], self._attitudes[body_id], adjusted[1], self._attitudes[target_id],
                             .6 * self.scene["capture"]["closing_m_s"])
        return dict(distance_m=distance, compatible=True, **reading,
                    allowed=frozenset((body_id, target_id)) in self.allowed,
                    locked=self.locked.get(body_id) == target_id)

    def _layout(self, ids, locked=None):
        if locked is None:
            locked = self.locked
        keys, indices, owners, radii, ports = [], [], [], [], []
        mounts = {}
        for i, key in enumerate(ids):
            meta = self.bodies[key]
            if not meta["extent"]:
                continue
            owner = min(meta["index"], self.bodies[locked.get(key, key)]["index"]) + 1 if meta["ship"] else 0
            keys.append((key, "hull" if meta["ship"] else "surface"))
            indices.append(i)
            owners.append(owner)
            radii.append(meta["radius"])
            if meta["ship"] and "profile" in meta["hardware"]:
                hw = meta["hardware"]
                mounts[key] = hw["profile"], [(len(keys)-1, np.asarray(hw["collision_center_m"]))]
            port = meta["port"]
            if port:
                # The axial tip is position_m. The contact sphere's centre is
                # one radius behind it. The larger visual extent is never cast.
                center = np.array(port["position_m"]) - port["radius_m"]*np.array(port["normal"])
                if key in mounts:
                    mounts[key][1].append((len(keys), center))
                else:
                    ports.append((len(keys), key, center))
                keys.append((key, port["id"]))
                indices.append(i)
                owners.append(owner)
                radii.append(port["radius_m"])
        geometry = SweepLayout(indices, radii, mounts)
        geometry.bind_bounds(len(ids), owners, ports)
        return keys, geometry, np.asarray(owners, dtype="<u4"), ports

    def _prepare_hulls(self, start, end, times, tracks):
        geometry = self._shapes[1]
        if geometry.mounts:
            geometry.prepare(self._attitudes, self.flight.crafts, tracks, times, start, start, end, live=True)

    def _contacts(self, layout, start, end, before, after, *, epoch=0., poses=None, engine=None):
        keys, geometry, owners, ports = layout
        frame = geometry.rows(before, after, ports, self._attitudes if poses is None else poses,
                              start-epoch, end-epoch)
        return (engine or self.jolt).shapes(keys, owners, frame, start, end)

    def _window_contacts(self, times, rows, epoch, batch):
        """Yield only nonempty candidates, with their original chord indices."""
        if not batch:
            for i, t in enumerate(times[1:]):
                yield i, self._contacts(self._shapes, times[i], t, rows[i], rows[i+1], epoch=epoch)
            return
        keys, geometry, owners, ports = self._shapes
        if self.jolt.process.poll() is not None:
            raise RuntimeError("Jolt Flight process exited before the sweep")
        mask = geometry.candidates(rows)
        indices = np.flatnonzero(mask.any(axis=1)).tolist()
        limit = min(MAX_BATCH_FRAMES, MAX_BATCH_ROWS // len(keys))
        for offset in range(0, len(indices), limit):
            group = indices[offset:offset+limit]
            intervals = [(times[i], times[i+1]) for i in group]
            slots, frames = geometry.compact(rows, ports, self._attitudes, mask, group, intervals, epoch)
            catalog = [keys[i] for i in slots]
            with self.jolt.batch(catalog, owners[slots], intervals, frames) as replies:
                yield from zip(group, replies, strict=True)

    def contact_snapshot(self, steering=None, proposal=None):
        """Freeze port motion on the simulation thread before preview review.

        Prediction uses its own stateless Jolt process, opened only if a
        candidate survives the conservative trajectory bounds check.
        """
        epoch = self.time_s
        locked = self.locked.copy()
        poses = {k: deepcopy(self._attitudes[k]) for _, k, _ in self._shapes[-1]}
        mounts = self._shapes[1].mounts
        if mounts:
            poses.update({k: deepcopy(self._attitudes[k]) for k in mounts})
            tracks = fuel_tracks(self.flight, mounts, proposal)
            fuels = {k: self.flight.crafts[k].fuel_mass_kg for k in mounts}
        if steering is not None:
            body, pose = steering
            if body in poses:
                poses[body] = deepcopy(pose)

        @lru_cache(maxsize=1)
        def layout_for(ids):
            # Adjacent chords share the ordered pair and the frozen owners.
            # The positions and sweep rows stay private to each call.
            return self._layout(ids, locked)

        def query(start_s, end_s, before, after):
            if set(before) != set(after) or not epoch <= start_s <= end_s <= self.end_s:
                raise ValueError("Invalid prediction interval")
            with self._prediction_lock:
                if self._prediction_jolt is None or self._prediction_jolt.process.poll() is not None:
                    self._prediction_jolt = JoltContacts()
                engine = self._prediction_jolt
            first = np.array(list(before.values()))
            last = np.array([after[k] for k in before])
            layout = layout_for(tuple(before))
            # Split the short centre-line chord again if port rotation is
            # significant. A turn can finish inside this interval.
            times = {start_s, end_s}
            if layout[1].mounts:
                layout[1].prepare(poses, fuels, tracks, times, epoch, start_s, end_s)
            for _, key, _ in layout[-1]:
                pose = poses[key]
                times.update(max(start_s, min(end_s, epoch+t))
                             for t in pose.edges(start_s-epoch, end_s-epoch, PORT_SWEEP_RAD))
            if len(times) <= 2:
                return self._contacts(layout, start_s, end_s, first, last, epoch=epoch, poses=poses, engine=engine)
            t0, p0 = start_s, first
            for t1 in sorted(times)[1:]:
                p1 = first + ((t1-start_s)/(end_s-start_s))*(last-first)
                hits = self._contacts(layout, t0, t1, p0, p1, epoch=epoch, poses=poses, engine=engine)
                if hits:
                    return hits
                t0, p0 = t1, p1
            return []
        return query

    def query_contacts(self, start_s, end_s, before, after):
        """Stateless isolated query, no changes to the live contact or fuel ledger."""
        return self.contact_snapshot()(start_s, end_s, before, after)

    def _capture_error(self, hit):
        first, second = hit["bodies"]
        if "surface" in hit["shapes"]:
            return "天体表面接触"
        if "hull" in hit["shapes"]:
            return "船体接触"
        pair = frozenset((first, second))
        if pair not in self.allowed or self._conflict(pair):
            return "接口未获授权或存在冲突计划"
        p = self.proximity(first, second)
        limits = self.scene["capture"]
        if not 0 <= p["closing_m_s"] <= limits["closing_m_s"]:
            return "闭合速度超差"
        if math.hypot(*p["drift_m_s"]) > limits["drift_m_s"]:
            return "横向速度超差"
        if math.hypot(*p["offset_m"]) > limits["offset_m"]:
            return "横向偏心超差"
        if p["angle_deg"] > limits["angle_deg"] or abs(p["roll_deg"]) > limits["roll_deg"]:
            return "轴线或滚转超差"
        return None

    def _lock(self, first, second):
        flight = self.flight
        a = self.state_rows()[self.bodies[first]["index"]]
        delta = self._relative_state(second, first)
        ma, mb = (flight.crafts[k].dry_mass_kg + flight.crafts[k].fuel_mass_kg for k in (first, second))
        offset = delta * (mb / (ma+mb))
        center = a + offset
        keep, remove = sorted((flight.body_indices[first], flight.body_indices[second]))
        flight.bind_pair(None)
        p = flight.sim.particles[keep]
        p.x, p.y, p.z, p.vx, p.vy, p.vz = center
        flight.sim.remove(index=remove, keep_sorted=True)
        for key, idx in list(flight.body_indices.items()):
            updated = keep if idx == remove else idx - int(idx > remove)
            flight.crafts[key].index = flight.body_indices[key] = updated
        for key, member in ((first, -offset), (second, delta-offset)):
            flight.rigid_offsets_m[key] = tuple(member[:3].tolist())
            pose = self._attitudes[key]
            pose.command(pose.q, None)
            self.changed_poses.add(key)
        flight.sim.reset_integrator()
        flight.bind()
        self.reader = NativeSampler(flight, self.bodies)
        self.allowed.discard(frozenset((first, second)))
        self.locked.update({first: second, second: first})
        self._shapes = self._layout(self.bodies)

    def _contact_starts(self, hits, touching, end, begins):
        """Collect first Jolt hits per body pair until a possible docking boundary.

        Keep only Jolt's endpoint overlaps for the next chord. A sweep that
        enters and leaves within one chord still generates a begin event.
        """
        following = set()
        seen = set()
        for hit in hits:
            pair = frozenset(hit["bodies"])
            if hit["touching"] or hit["time_s"] == end:
                following.add(pair)
            if pair in touching or pair in seen:
                continue
            seen.add(pair)
            begins.append(hit)
            if pair in self.allowed and "hull" not in hit["shapes"] and "surface" not in hit["shapes"]:
                # The original endpoint belongs to the discarded suffix.
                # Recheck previously reported pairs at the rewind boundary.
                return touching | seen, hit
        return following, None

    def rail(self, snapshot):
        """The private rewind uses the already-open, verified read-only table."""
        if (snapshot["rail"]["descriptor"] != self.table.descriptor.to_dict()
                or snapshot["rail"].get("inertial_origin") != self.inertial_origin):
            raise ValueError("Invalid flight checkpoint")
        return self.table

    def _window(self, end, tick_edges=(), *, batch_after_s=math.inf):
        """Stage an accepted window privately until every Jolt interval has an answer."""
        start = self.time_s
        flight = self.flight
        touching = self._touching
        begins = []
        capture = None
        timed = self.window_timings is not None
        if timed:
            t0 = time.perf_counter()
        session = flight._session
        mounts = self._shapes[1].mounts
        tracks = fuel_tracks(flight, mounts, live=True) if mounts else None
        staged = session is not None and session.stage(flight)
        # A newly scheduled epoch can change velocities before the inner
        # transaction starts. Keep both rollback positions distinct then.
        if not staged:
            checkpoint = self._checkpoint()
            history = (flight.nodes.copy(), flight.history.copy(), flight.events.copy())

        def rewind():
            if staged:
                session.finish_stage(flight, False)
            else:
                self.flight, _ = restore(checkpoint, cache=self)
                self.flight.nodes, self.flight.history, self.flight.events = history
                self.reader = NativeSampler(self.flight, self.bodies)

        try:
            if timed:
                t1 = time.perf_counter()
            boundary = flight.advance_to_boundary(end, event_body_ids=())
            if timed:
                t2 = time.perf_counter()
            stop = self.time_s
            if stop <= start:
                raise RuntimeError("IAS15 did not advance")
            # Never bridge an accepted integrator step, a Rail knot, a burn,
            # or a large change of port orientation in one linear cast.
            times = {start, stop}
            if mounts:
                self._prepare_hulls(start, stop, times, tracks)
            times.update(t for t in tick_edges if start < t < stop)
            times.update(float(t) for t in flight.native.trajectory_intervals()[:, 1] if start < t < stop)
            dt = self.table.sample_dt
            knot = (math.floor(start/dt)+1)*dt
            while knot < stop:
                times.add(knot)
                knot += dt
            max_dt = 1.
            for _, key, _ in self._shapes[-1]:
                pose = self._attitudes[key]
                if pose.program is not None:
                    times.update(min(stop, start+t) for t in pose.edges(0., stop-start, PORT_SWEEP_RAD))
                elif pose.remaining:
                    max_dt = min(max_dt, PORT_SWEEP_RAD/pose.rate)
                    times.add(min(start + pose.remaining/pose.rate, stop))
            if (self.tour_schedule and stop-start>120. and not mounts and not self._touching
                    and not tick_edges and self.paused and not self._shapes[-1]):
                from .tour_clock import cruise_is_clear
                if cruise_is_clear(self.reader,self.bodies,start,stop,dt):
                    max_dt = stop-start
            count = math.ceil((stop-start)/max_dt)
            times.update(start+(stop-start)*i/count for i in range(1, count))
            grid = sorted(times)
            # Decide on the accepted interval, which can end early at a
            # maneuver event. A single chord keeps the direct Jolt query.
            batch = stop-start > batch_after_s and len(grid) > 2
            if timed:
                t3 = time.perf_counter()
            # A turning port can require hundreds of casts in a single
            # transaction. Share the endpoint between bounded sampler calls.
            stride = MAX_TRAJECTORY_ROWS // len(self.bodies) - 1
            for offset in range(0, len(grid)-1, stride):
                chunk = grid[offset:offset+stride+1]
                if timed:
                    sample_start = time.perf_counter()
                rows = self.reader.sample_trajectory(chunk, pair_frame=flight.relative_pair is not None)
                if timed:
                    t3 += time.perf_counter()-sample_start
                # A certified empty chord ends any prior overlap. Gaps between
                # retained chords must re-arm the pair just like empty replies.
                following = 0
                with closing(self._window_contacts(chunk, rows, start, batch)) as replies:
                    for i, hits in replies:
                        if i != following:
                            touching = set()
                        following = i+1
                        if hits or touching:
                            touching, capture = self._contact_starts(hits, touching, chunk[following], begins)
                        if capture:
                            break
                if not capture and following != len(chunk)-1:
                    touching = set()
                if capture:
                    rewind()
                    if staged:
                        session = flight.session
                        if not session.stage(flight):
                            raise RuntimeError("Cannot stage Jolt first contact")
                    self.flight.advance(capture["time_s"])
                    if len(touching) > 1:
                        # Another pair may have passed through and separated
                        # before capture. Keep simultaneous begins, but never
                        # consume an unreported hit from the upcoming suffix.
                        at = self.time_s
                        point = self.reader.sample_trajectory(
                            [at], pair_frame=self.flight.relative_pair is not None)[0]
                        overlaps = self._contacts(self._shapes, at, at, point, point, epoch=start)
                        active = {frozenset(h["bodies"]) for h in overlaps if h["touching"]}
                        active.update(frozenset(h["bodies"]) for h in begins if h["time_s"] == at)
                        touching = touching.intersection(active)
                    break
            if staged:
                session.finish_stage(flight, session.batch is not None)
        except BaseException:
            if not staged or session.staged:
                rewind()
            self.paused = True
            raise
        elapsed = self.time_s-start
        if timed:
            t4 = time.perf_counter()
            self.window_timings.append(tuple((b-a)*1000 for a,b in ((t0,t1),(t1,t2),(t2,t3),(t3,t4))))
        # No notification or overlap state escapes a failed transaction.
        # Ordinary contacts leave the accepted IAS15 path completely intact.
        self._touching = touching
        for hit in begins:
            dt = hit["time_s"]-start
            hit["attitudes"] = {k: self._attitudes[k].at(dt).tolist() for k in hit["bodies"] if k in self._attitudes}
            for k in hit["attitudes"].keys() & mounts.keys():
                fuel = self.flight.crafts[k].fuel_mass_kg
                if k in tracks:
                    fuel = fuel_at(tracks[k], mounts[k][0].dry, hit["time_s"], False)
                hit["attitudes"][k] = dict(q=hit["attitudes"][k], com_body_m=mounts[k][0].center(fuel))
        tracking = []
        for key, pose in self._attitudes.items():
            if pose.program is not None or pose.remaining:
                pose.advance(elapsed)
                self.changed_poses.add(key)
            if pose.tracking:
                tracking.append(key)
        if tracks:
            self.changed_centers.update(tracks)
        if boundary is not None and not capture:
            self.motion_revision += 1
        if self.capture_plan:
            body, target, plan_id, revision = self.capture_plan
            active = flight.executions.get(body)
            if (active and active.plan.id == plan_id and active.plan.revision == revision
                    and active.status == "completed"):
                self.capture_plan = None
                position, velocity = flight._orbital_state(body, target, stop)
                # Switching the osculating reference is presentation metadata.
                # All gravitational bodies stay in the same IAS15 world.
                if .5*math.hypot(*velocity)**2*math.hypot(*position) < self.bodies[target]["mu"]:
                    self.bodies[body]["primary"] = target
                    self.motion_revision += 1
        for hit in begins:
            fields = dict(bodies=hit["bodies"], shapes=hit["shapes"], source="Jolt",
                          time_s=hit["time_s"], attitudes=hit["attitudes"])
            reason = self._capture_error(hit)
            if reason:
                self._emit("contact", reason=reason, **fields)
            else:
                self.service.invalidate()
                self.motion_revision += 1
                self._lock(*hit["bodies"])
                self._emit("locked", **fields)
        # All ships and ports now belong to the same accepted epoch.
        for key in tracking:
            self._refresh_tracking(key)

    def step(self, dt_s=.125):
        if not math.isfinite(dt_s) or dt_s <= 0:
            raise ValueError("Invalid step")
        if dt_s == 1/REALTIME_HZ:
            # The fixed-step benchmark uses the original per-chord protocol.
            return self.step_ticks(1, batch_maneuvers=False)
        self._advance(min(self.end_s, self.time_s+dt_s))

    def step_ticks(self, count, *, batch_maneuvers=True):
        """Share IAS15 work across due ticks, retaining the full Jolt grid."""
        if type(count) is not int or not 1 <= count <= 10:
            raise ValueError("Invalid real-time tick count")
        # Form each deadline from its tick number. Adding 0.05 to a
        # multi-year clock repeatedly otherwise accumulates a biased error.
        if self.time_s != self._tick_epoch+self._ticks/REALTIME_HZ:
            self._tick_epoch, self._ticks = self.time_s, 0
        end = self._tick_epoch+(self._ticks+count)/REALTIME_HZ
        edges = tuple(self._tick_epoch+(self._ticks+i)/REALTIME_HZ for i in range(1, count))
        # A guided port can sweep 150 chords in a 10x tick batch. Keep
        # every endpoint, but share the same candidate pass and Jolt pipe
        # transaction as a long paused step, including the pre-ignition turn.
        active = batch_maneuvers and (bool(self.flight.replacements) or any(
            e.status in ("scheduled", "running") for e in self.flight.executions.values()))
        self._advance(min(self.end_s, end), edges, batch_after_s=0. if active else math.inf)
        if self.time_s == end:
            self._ticks += count

    def _window_limit(self):
        return max(4, min(30, 30000//len(self.bodies)))

    def step_towards(self, until):
        """Advance at most one native coast batch or one ordinary transaction."""
        if self.tour_schedule and self.paused and self.time_s < until <= self.end_s:
            from .tour_clock import next_stop
            epoch,dates,end = self.tour_schedule
            if self.time_s<end:
                # Preserve the preview's inertial frame through the encounter
                # chain. A coordinate change here would alter later flybys.
                self._window(next_stop(epoch,self.time_s,min(end,until),dates),batch_after_s=1.)
                self.frame += 1
                return
            self.tour_schedule = None
        if self.expedition and self.paused and self.time_s < until <= self.end_s:
            # The single, spherical explorer has no docking ports. Keep the
            # ordinary IAS15 event, Rail knot and <=1 s Jolt sweep boundaries
            # but amortize Python transactions over longer paused advances.
            self._window(min(until, self.time_s+10800.), batch_after_s=1.)
            self._maybe_rebase()
            self.frame += 1
            return
        f, geometry = self.flight, self._shapes[1]
        session = f._session
        limit = self._window_limit()
        if (self.paused and self.time_s+limit < until <= self.end_s
                and session is not None and not session.staged and session.synced == self.time_s
                and not session.initial and not session.burns and not f.node_reference_ids
                and f.native.groups is None and not self._touching and not self.reader.offsets
                and not any(p.remaining or p.program is not None or p.tracking for p in self._attitudes.values())):
            if self.jolt.process.poll() is not None:
                raise RuntimeError("Jolt Flight process exited before the coast")
            completed, code = self.reader.flight_coast(
                until, limit, self.table.sample_dt, f.body_indices[self._anchor_id],
                REBASE_RADIUS_M, geometry.bounds, self.window_timings)
            if completed:
                # Preserve earlier successful windows even if a later one failed.
                self.frame += completed
                session.synced = self.time_s
                f._window_burns = session.burns
                self._maybe_rebase()
            f.sim.process_messages()
            f.native.check(code)
            if completed:
                return
        self.step_window(until)

    def step_window(self, until, *, realtime_sweeps=False):
        """One paused transaction, returning control even at a successful lock."""
        if not self.paused or self.stopped or not self.time_s < until <= self.end_s:
            raise ValueError("Invalid paused flight interval")
        # Limit pipe traffic per turn, including fine angular sweeps. Long
        # coasts retain the ordinary offline one-second maximum Jolt chord.
        casts = self._window_limit()
        limit = float(casts)
        geometry = self._shapes[1]
        for key in geometry.dirty:
            pose = self._attitudes[key]
            if pose.remaining or pose.program is not None:
                limit = min(limit, casts*geometry.spacing[key]/pose.rate)
        for _, key, _ in self._shapes[-1]:
            pose = self._attitudes[key]
            if pose.program is not None:
                # A guided ship can coast for hours between two short turns.
                # Charge only the actual moving chords against this window.
                for i, edge in enumerate(pose.edges(0., limit, PORT_SWEEP_RAD)):
                    if i >= casts:
                        limit = min(limit, edge)
                        break
            elif pose.remaining:
                limit = min(limit, casts*PORT_SWEEP_RAD/pose.rate)
        end = min(until, self.time_s+limit)
        edges = ()
        if realtime_sweeps:
            # A fleet trial starts at epoch zero. Keep every live cast edge
            # without turning the rendering cadence into IAS15 stop times.
            first = math.floor(self.time_s*REALTIME_HZ)+1
            edges = tuple(i/REALTIME_HZ for i in range(first, math.ceil(end*REALTIME_HZ)))
        self._advance(end, edges, single_window=True, batch_after_s=math.inf if realtime_sweeps else 1.)

    def _advance(self, end, tick_edges=(), *, single_window=False, batch_after_s=math.inf):
        limit = 60.
        if end-self.time_s > 1. and any(p.tracking for p in self._attitudes.values()):
            limit = 1.
        while self.time_s < end:
            self._window(min(end, self.time_s+limit), tick_edges, batch_after_s=batch_after_s)
            self._maybe_rebase()
            if single_window:
                break
        self.frame += 1
        if self.time_s >= self.end_s:
            self.paused = True
