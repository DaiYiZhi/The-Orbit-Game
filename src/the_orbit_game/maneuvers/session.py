"""Views over the single-writer flight_core maneuver session.

No borrowed span survives a second context mutation. Only stable IDs, compiled
input descriptions and detached accepted state cross a process boundary.
"""
from __future__ import annotations

import ctypes as ct
import math

import rebound

from .dynamics import Execution, PAIR_DELTA
from .model import ManeuverError, orbital_basis
from .native import NativeSampler, SessionBatch, SessionEntry, error_message


STATUS = ("scheduled", "running", "completed", "failed", "aborted")


def _states(ids, rows):
    return {key: (tuple(row[:3]), tuple(row[3:])) for key, row in zip(ids, rows.tolist(), strict=True)}


class Session:
    def __init__(self, flight):
        self.core = core = flight.native
        self.next = math.inf
        self.synced = None
        self.bodies = sorted(body for body, execution in flight.executions.items()
                             if execution.status in STATUS[:2] or body in flight.replacements)
        self.watched = set(self.bodies)
        self._balances = (ct.c_double*len(self.bodies))() if len(self.bodies) >= 64 else None
        self.slots = {body: i for i, body in enumerate(self.bodies)}
        self.pending = {}
        self.meters = flight.units.meters_per_unit
        entries = (SessionEntry*len(self.bodies))()
        for i, body in enumerate(self.bodies):
            execution = flight.executions[body]
            craft = flight.crafts[body]
            plan = flight._native_plan(execution)
            replacement = 0.
            pending = None
            if body in flight.replacements:
                replacement, revision = flight.replacements[body]
                inherited = execution.committed_fuel_at(replacement, craft.dry_mass_kg)
                candidate = Execution(revision, replacement, inherited, origin=flight.replacement_origins.get(body))
                pending = flight._native_plan(candidate).handle
                self.pending[body] = candidate
            burn = flight._forces.get(body)
            cursor = len(execution.observed)
            entries[i] = SessionEntry(plan.handle, pending, execution.start_time_s, replacement,
                craft.fuel_mass_kg, craft.index, STATUS.index(execution.status), cursor,
                plan.segment_indices[burn.id] if burn else -1)
        reset = ct.cast(rebound.clibrebound.reb_simulation_reset_integrator, ct.c_void_p)
        core.check(core.lib.the_orbit_game_fc_session_bind(ct.byref(core.sim), reset, self.meters,
                   entries, len(entries), ct.sizeof(SessionEntry), flight._reset_forces))
        flight._reset_forces = False
        core.session_calls += 1
        self.initial = True
        self.staged = False
        self.batch = None

    def stage(self, f):
        """Borrow the numeric rollback storage only after admission of due events."""
        if self.synced != f.sim.t or self.core.groups is not None or f.node_reference_ids or self.staged:
            return False
        self.core.check(self.core.lib.the_orbit_game_fc_stage(ct.byref(f.sim)))
        self.staged = True
        return True

    def finish_stage(self, f, accept):
        if not self.staged:
            raise RuntimeError("No Jolt transaction is staged")
        self.core.check(self.core.lib.the_orbit_game_fc_finish_stage(ct.byref(f.sim), accept))
        self.staged = False
        if accept:
            self._accept(f, self.batch, {})
        else:
            # The command/ledger view was never advanced. Reconstruct the
            # numeric cursors and force binding without resetting IAS15.
            f.rebind()
            f.session.synchronize(f)
        self.batch = None

    def _accept(self, f, batch, left, reason=None):
        self.next = batch.next
        self.synced = float(f.sim.t)
        # A synchronized fleet can have thousands of identical *kinds* of
        # updates, with different fuel values. Keep all transitions on the
        # ordinary path, including any revision, failure or partial batch.
        if (self._balances is not None and not self.initial and not batch.event and not batch.force_changed
                and batch.change_count == len(self.bodies) and not batch.node_count
                and self.core.lib.the_orbit_game_fc_session_balances(ct.byref(f.sim), self._balances, len(self.bodies)) == 1):
            for key, balance in zip(self.bodies, self._balances[:], strict=True):
                f.crafts[key].fuel_mass_kg = balance
            return
        # A change describes a committed transition, including balance at
        # cutoff. Intermediate IAS15 stages never surface here.
        for i in range(batch.change_count):
            row = batch.changes[i]
            key = self.bodies[row.slot]
            execution = f.executions[key]
            if self.core.groups is not None and (row.status >= 2 or (row.replaced and key in self.pending)):
                self.core.groups.invalidate_dependencies()
            if row.replaced and key in self.pending:
                f.history.append(dict(plan=execution.plan.to_dict(), start_time_s=execution.start_time_s,
                                      replaced_at_s=f.replacements.pop(key)[0]))
                f.replacement_origins.pop(key, None)
                execution = f.executions[key] = self.pending.pop(key)
            f.crafts[key].fuel_mass_kg = row.balance
            status = STATUS[row.status]
            if row.status >= 2 and execution.status != status:
                event = dict(body_id=key, plan_id=execution.plan.id, revision=execution.plan.revision,
                             status=status, time_s=row.time)
                if row.status >= 3:
                    event["error"] = execution.error = reason or error_message(row.error)
                    f.replacements.pop(key, None)
                    f.replacement_origins.pop(key, None)
                    self.pending.pop(key, None)
                if key not in self.pending:
                    self.watched.discard(key)
                f.events.append(event)
            execution.status = status
            if row.burn >= 0:
                f._forces[key] = execution.plan.segments[row.burn]
            else:
                f._forces.pop(key, None)
        if batch.node_count:
            refs = {key: {"position_m": left[key][0], "velocity_m_s": left[key][1]}
                    for key in f.node_reference_ids if key != PAIR_DELTA}
            for i in range(batch.node_count):
                row = batch.nodes[i]
                execution = f.executions[self.bodies[row.slot]]
                segment = execution.plan.segments[row.segment]
                basis = (orbital_basis(row.relative[:3], row.relative[3:], "RTN")
                         if segment.direction.reference_body_id else None)
                f._append_node(execution, segment, row.time, tuple(row.state[:3]), tuple(row.state[3:]),
                               tuple(row.direction), basis, refs)
                if segment.kind == "impulse":
                    execution.applied.add(segment.id)
            # Never truncate the current ignition batch before FlightPlanner
            # can emit its events, even for custom levels with >2048 engines.
            del f.nodes[:-max(2048, batch.node_count)]
        del f.history[:-256]
        if self.initial or batch.force_changed:
            # Read-only descriptors for grouped workspaces and display telemetry.
            self.core._burn_key = tuple((f.executions[k]._compiled, f.crafts[k].index, s.id,
                f.executions[k].start_time_s, self.meters) for k, s in sorted(f._forces.items()))
            self.burns = tuple((k, f.executions[k], s) for k, s in f._forces.items())
            self.initial = False

    def abort(self, f, body, reason):
        batch = SessionBatch(1, ct.sizeof(SessionBatch))
        self.core.check(self.core.lib.the_orbit_game_fc_session_abort(ct.byref(f.sim), self.slots[body],
                        int(reason != "user_abort"), ct.byref(batch)))
        self.core.session_calls += 1
        self._accept(f, batch, {}, reason)
        self.synced = None

    def _step(self, f, target, record, columns):
        import numpy as np
        batch = SessionBatch(1, ct.sizeof(SessionBatch))
        ids = ()
        sampler = buffer = output = None
        if self.initial or self.next <= target:
            ids = tuple(dict.fromkeys((*columns, *f.node_reference_ids)))
            if ids:
                sampler = NativeSampler(f, ids)
                buffer = np.empty((len(ids), 6))
                output = buffer.ctypes.data_as(ct.POINTER(ct.c_double))
        code = self.core.lib.the_orbit_game_fc_session_step(ct.byref(f.sim), target, record,
            sampler.ids if sampler else None, len(ids), output, len(ids)*6, ct.byref(batch))
        self.core.session_calls += 1
        left = _states(ids, sampler._members(buffer)) if batch.event and ids else {}
        if self.staged:
            self.batch = batch
        elif not code or batch.change_count:
            self._accept(f, batch, left)
        f.sim.process_messages()
        if code:
            raise ManeuverError("propagation_failed", error_message(code))
        if batch.event:
            event = {"time_s": float(f.sim.t), "kind": "exact-event"}
            if columns:
                right = _states(ids, sampler.sample())
                event.update(left={k: left[k] for k in columns}, right={k: right[k] for k in columns})
                event["continuous"] = event["left"] == event["right"]
            return event
        return None

    def synchronize(self, f, columns=()):
        if self.synced != f.sim.t:
            if self.core.groups is not None:
                self.core.groups.prepare()
            return self._step(f, float(f.sim.t), False, columns)

    def advance(self, f, target, *, record=False, event_body_ids=None):
        self.synchronize(f)
        groups = self.core.groups
        while f.sim.t < target:
            before = float(f.sim.t)
            columns = ()
            if record:
                f._window_burns = self.burns
                if self.next <= target:
                    columns = tuple(f.crafts) if event_body_ids is None else tuple(event_body_ids)
            if groups is not None:
                # Independent IAS15 contexts commit as one before their parent
                # mirror admits an event. Never integrate the parent here.
                code = groups.advance(min(target, self.next), record=record)
                if code:
                    failed = [k for k in f._forces if groups.failed_particle == f.crafts[k].index or code == 9]
                    if code >= 10 or not failed:
                        raise ManeuverError("propagation_failed", error_message(code))
                    for key in failed:
                        self.abort(f, key, error_message(code))
                    continue
                event = self._step(f, float(f.sim.t), False, columns)
            else:
                event = self._step(f, target, record, columns)
            if not before < f.sim.t <= target:
                raise ManeuverError("propagation_failed", "IAS15 made no accepted progress toward the boundary")
            if record:
                return event
        return None
