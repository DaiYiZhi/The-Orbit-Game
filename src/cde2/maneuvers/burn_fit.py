"""Convert an ideal impulse trajectory into a flyable, finite-thrust plan.

All propagations run in the prediction process from the same sealed state.
Only the final powered trajectory goes through the ordinary confirmation path.
"""
from __future__ import annotations

from dataclasses import replace
import math
import warnings

import numpy as np

from .dynamics import PAIR_DELTA
from .model import Direction, G0, ManeuverError, Segment, number, parse_plan, unit, vec
from .native import enabled
from .preview import budgeted_samples, calculate, restore


def burn_timing(mass, isp, thrust, dv):
    """Duration and acceleration-weighted mean time at constant thrust."""
    if enabled():
        from .native_fit import timing
        return timing(mass, isp, thrust, dv)
    exhaust = isp*G0
    ratio = dv/exhaust
    fraction = -math.expm1(-ratio)
    duration = mass*fraction*exhaust/thrust
    if not math.isfinite(duration) or duration <= 0.:
        raise ManeuverError("invalid_plan", "请设置非零 Δv 和有效推力")
    # Integrate t F/m(t) exactly. Avoid subtracting two large reciprocals
    # for a very small maneuver.
    center = (.5+ratio/12.-ratio**3/720. if ratio < .001 else 1./fraction-1./ratio)
    return duration, duration*center


def _powered(plan, vectors, mass, dry, thrust, limit, shift, nose=None):
    """Reference schedule for the explicit Python diagnostics backend."""
    timings = []
    for node, vector in zip(plan.segments, vectors, strict=True):
        dv = math.hypot(*vector)
        duration, center = burn_timing(mass, node.isp_s, thrust, dv)
        mass -= thrust*duration/(node.isp_s*G0)
        if mass < dry-1.e-9:
            raise ManeuverError("insufficient_fuel", "持续燃烧需要的燃料超过余量")
        timings.append((duration, center))
    # Reserve enough time for later burns before placing each centre.
    latest_starts = []
    for duration, _ in reversed(timings):
        start = limit-duration
        if start+duration > limit:
            start = math.nextafter(start, -math.inf)
        latest_starts.append(start)
        limit = start
    burns = []
    for index, (node, vector) in enumerate(zip(plan.segments, vectors, strict=True)):
        duration, center = timings[index]
        earliest = burns[-1].end_s if burns else 0.
        latest = latest_starts.pop()
        if latest < earliest:
            raise ManeuverError("time_coverage", "燃烧时间不足，请提早点火、增大推力或延后到达")
        start = max(earliest, min(latest, node.start_s-center+(shift if index==0 else 0.)))
        direction = nose(start, duration) if nose else Direction("vector", vector=unit(tuple(map(float, vector))))
        burns.append(Segment(node.id, "burn", start, duration, node.isp_s, direction,
                             ((0., thrust), (duration, thrust))))
    result = replace(plan, segments=tuple(burns))
    result.validate_times(0.)
    return result


def _solve(seed, build, residual, scale, timing, match_velocity):
    """Small, bounded least-squares correction against actual IAS15 states."""
    if enabled():
        from .native_fit import solve
        return solve(seed, build, residual, scale, timing, match_velocity)
    x = seed.ravel()
    if timing:
        x = np.append(x, 0.)
    plan = build(x)
    error = residual(plan)
    initial = error.copy()
    # Compare position and velocity on the characteristic time of the
    # maneuver. Keep the best feasible iterate, including the analytic seed.
    weights = np.array([1./scale]*3+[float(match_velocity)]*3)
    rounds = 0
    for _ in range(5):
        if np.linalg.norm(error[:3]) < .001 and (not match_velocity or np.linalg.norm(error[3:]) < 1.e-6):
            break
        jacobian = np.empty((6, len(x)))
        for j in range(len(x)):
            h = max(.001, abs(x[j])*1.e-6)
            for step in (h, -h):
                candidate = x.copy()
                candidate[j] += step
                try:
                    probe = build(candidate)
                except ManeuverError:
                    continue
                jacobian[:, j] = (residual(probe)-error)/step
                break
            else:
                jacobian[:, j] = 0.
        delta = np.linalg.lstsq(weights[:, None]*jacobian, -weights*error, rcond=1.e-9)[0]
        for gain in (1., .5, .125):
            candidate = x+gain*delta
            if timing and abs(candidate[-1]) > scale:
                continue
            try:
                trial = build(candidate)
            except ManeuverError:
                continue
            updated = residual(trial)
            if np.linalg.norm(weights*updated) < np.linalg.norm(weights*error):
                x, plan, error = candidate, trial, updated
                rounds += 1
                break
        else:
            break
    return plan, initial, error, rounds


def _trial_snapshot(snapshot, flight, body, reference):
    """Project only private inertial-burn probes of an independent Rail fleet.

    The ideal handle directions are already resolved in the full world. A
    projected IAS15 solve can change the adaptive grid, so the full solve
    always owns both reported residuals and the trajectory sent for review.
    """
    sim = flight.sim
    if (not snapshot.get("fleet") or not snapshot.get("rail") or not flight.native
            or flight.grouping_policy != "single-v1" or flight.rigid_offsets_m
            or flight.replacements or flight._forces or flight.native._callback_owner is not None
            or any(e.status in ("scheduled", "running") for e in flight.executions.values())
            or sim.G != 0 or sim.integrator != "ias15" or sim.collision != "none"
            or sim.N_var or sim._N_odes or sim.exit_min_distance or sim.exit_max_distance):
        return None
    # Native Rail binding has already verified zero particle masses. Retain
    # the comparison target as well if it is an independent coasting craft.
    keep = {body}
    if reference and reference not in flight.native.rail_indices:
        keep.add(reference)
    if (keep.intersection(flight.relative_pair or ()) or not keep.issubset(flight.crafts)
            or len(keep) >= sim.N):
        return None
    indices = {key: i for i, key in enumerate(sorted(keep, key=flight.body_indices.__getitem__))}
    with warnings.catch_warnings():
        warnings.filterwarnings("ignore", message=".*function pointers.*")
        reduced = sim.copy()
        del reduced.particles
        reduced.reset_integrator()
    for key in indices:
        reduced.add(particle=sim.particles[flight.body_indices[key]])
    return dict(snapshot, simulation=reduced.__reduce__()[1][0], body_indices=indices,
                crafts={k: replace(flight.crafts[k], index=i) for k, i in indices.items()},
                executions={}, replacements={}, replacement_origins={}, force_signature={},
                relative_pair=None, history=[])


def _cutoff_state(flight, snapshot, cache, body, reference, when, check_active):
    """Fork a completed event, never an interpolated display sample.

    The private coast must land on the exact comparison time. The preview
    keeps its own integrator, stops and event ledger, including the pair.
    """
    check_active()
    if flight.sim.t < when:
        restart = flight.snapshot()
        restart["rail"] = snapshot["rail"]
        flight, _ = restore(restart, cache)
        flight.advance(when)
    if reference:
        return np.array(flight._orbital_state(body, reference, when)).ravel()
    return np.array(flight.state(body, when)).ravel()


class _RetryFullFit(Exception):
    """A projected solution did not survive the full-fleet comparison."""


def fit(snapshot, request, cache, check_active):
    """Keep handle nodes impulsive, but return only burns for scheduling."""
    options = request["burn_fit"]
    plan = parse_plan(request["plan"])
    body = plan.body_id
    craft = snapshot["crafts"][body]
    fuel = craft.fuel_mass_kg
    epoch = request["effective_time_s"]
    replacing = bool(request.get("replace_active"))
    if replacing:
        fuel = snapshot["executions"][body].committed_fuel_at(epoch, craft.dry_mass_kg)
    mass = craft.dry_mass_kg + fuel
    thrust = options["thrust_n"]
    constraint = request.get("constraint") or {}
    arrival = number(constraint["arrival_s"], "arrival_s") if constraint else request["end_time_s"]
    if not epoch+plan.duration_s <= arrival <= request["end_time_s"]:
        raise ManeuverError("time_coverage", "到达时刻必须覆盖所有手柄节点且在星历范围内")
    limit = arrival-epoch
    # The timing seed only needs the magnitudes. Cover the same time range
    # on both branches even when the burn extends past the requested horizon.
    impulses = [(n.delta_v_m_s, 0., 0.) for n in plan.segments]
    schedule = None
    if enabled():
        from .native_fit import BurnSchedule
        schedule = BurnSchedule(plan, mass, craft.dry_mass_kg, thrust)
        schedule.vectors[:] = impulses
        seed = schedule.build(limit, 0.)
    else:
        seed = _powered(plan, impulses, mass, craft.dry_mass_kg, thrust, limit, 0.)
    scale = max(1., seed.segments[-1].duration_s)
    when = arrival if constraint else min(arrival, epoch+max(plan.duration_s, seed.duration_s)+scale)
    limit = when-epoch
    horizon = max(request["horizon_s"], when-snapshot["time_s"])
    # The ideal overlay needs only the ship and its display references.
    # Limiting output columns never removes particles or scheduled forces.
    display = snapshot.get("render_indices", snapshot["body_indices"])
    ids = list(dict.fromkeys(k for k in (body, request.get("reference_body_id"),
               request.get("view_reference_body_id"), request.get("target_body_id"),
               *request.get("watch_ids", [])[:16], *(s.direction.reference_body_id for s in plan.segments))
               if k and (k in display or k in request["required_body_ids"])))
    pair = snapshot.get("relative_pair")
    if pair and set(pair) <= set(ids):
        ids.append(PAIR_DELTA)
    reference = constraint.get("target_body_id")
    if not reference and pair and body in pair:
        reference = pair[1] if body == pair[0] else pair[0]

    projected = None
    if options["mode"] != "nose" and not replacing and snapshot.get("fleet"):
        check_active()
        source, _ = restore(snapshot, cache)
        projected = _trial_snapshot(snapshot, source, body, reference)
        del source
    ideal_state = None

    def compare_ideal(flight):
        nonlocal ideal_state
        ideal_state = _cutoff_state(flight, snapshot, cache, body, reference, when, check_active)

    ideal_request = dict(request, command="ideal", required_body_ids=ids, review_ids=[], horizon_s=horizon,
                         samples=min(request["samples"], 1024))
    ideal = calculate(dict(snapshot, render_indices=dict.fromkeys(ids)), ideal_request,
                      cache=cache, check_active=check_active, on_fit_cutoff=compare_ideal if projected else None)
    nodes = [n for n in ideal["nodes"] if n["body_id"] == body and n["plan_id"] == plan.id
             and n["revision"] == plan.revision]
    if [n["node_id"] for n in nodes] != [s.id for s in plan.segments]:
        raise ManeuverError("prediction_failed", "理想轨道未覆盖全部机动节点")
    vectors = np.array([np.multiply(n["direction_inertial"], n["delta_v_m_s"]) for n in nodes])
    nose = None
    if options["mode"] == "nose":
        from cde2.game.flight_attitude import nose_direction
        pose = options["attitude"]
        def nose(offset, duration):
            return nose_direction(pose, epoch-snapshot["time_s"]+offset, duration)

    # Keep the propagation count bounded for long plans. Each earlier node
    # keeps its own impulse direction and acceleration-weighted timing.
    tail = vectors[-2:]
    if schedule is not None:
        schedule.vectors[:] = vectors

    def build(x):
        trial = schedule.vectors if schedule is not None else vectors.copy()
        trial[-len(tail):] = x[:tail.size].reshape(tail.shape)
        shift = float(x[-1]) if len(x) > tail.size else 0.
        if schedule is not None:
            return schedule.build(limit, shift, nose)
        return _powered(plan, trial, mass, craft.dry_mass_kg,
                        thrust, limit, shift, nose)

    def state(candidate, source=snapshot):
        check_active()
        flight, _ = restore(source, cache)
        flight.schedule(candidate, epoch, replace=replacing)
        flight.advance(when)
        if flight.executions[body].status != "completed":
            raise ManeuverError("prediction_failed", "拟合时刻前未能完成所有节点")
        if reference:
            return np.array(flight._orbital_state(body, reference, when)).ravel()
        return np.array(flight.state(body, when)).ravel()

    if ideal_state is None:
        ideal_state = state(plan)
    goal = ideal_state.copy()
    match_velocity = True
    if constraint:
        goal[:3] = vec(constraint["offset_m"])
        match_velocity = constraint.get("relative_velocity_m_s") is not None
        if match_velocity:
            goal[3:] = vec(constraint["relative_velocity_m_s"])

    def solve(source):
        return _solve(tail, build, lambda candidate: state(candidate, source)-goal,
                      scale, len(nodes)==1, match_velocity)

    def predict(powered, on_cutoff=None):
        check_active()
        actual = dict(request, plan=powered.to_dict(), horizon_s=horizon)
        if snapshot.get("fleet"):
            actual["samples"] = budgeted_samples(snapshot, len(snapshot["render_indices"]), actual["samples"],
                snapshot["time_s"], snapshot["time_s"]+horizon, (epoch, powered))
        return calculate(snapshot, actual, cache=cache, array_output=True,
                         check_active=check_active, on_fit_cutoff=on_cutoff)

    def agrees(delta):
        return np.linalg.norm(delta[:3]) < .001 and np.linalg.norm(delta[3:]) < 1.e-6

    def projected_fit():
        try:
            candidate, first, last, steps = solve(projected)
        except ManeuverError as exc:
            raise _RetryFullFit from exc
        initial_full = state(build(tail.ravel()))-goal
        if not agrees(first-initial_full):
            raise _RetryFullFit
        weights = np.array([1./scale]*3+[float(match_velocity)]*3)
        final_full = None

        def verify(value):
            nonlocal final_full
            if (not agrees(last-value)
                    or not np.linalg.norm(weights*value) <= np.linalg.norm(weights*initial_full)):
                raise _RetryFullFit
            final_full = value

        def compare_candidate(flight):
            # A discrepancy aborts before the branch can be retained or sent.
            verify(_cutoff_state(flight, snapshot, cache, body, reference, when, check_active)-goal)

        preview = None
        if not steps:
            verify(initial_full)
        elif (epoch+candidate.duration_s <= snapshot["time_s"]+300.
              and parse_plan(candidate.to_dict()) == candidate):
            # Only reuse a trajectory with the exact same normalized direction.
            preview = predict(candidate, compare_candidate)
        if final_full is None:
            # A cached trajectory or a resource/window stop has no exact fork.
            verify(state(candidate)-goal)
        return candidate, initial_full, final_full, steps, preview

    preview = None
    if nose:
        powered, rounds = build(tail.ravel()), 0
        initial = error = state(powered)-goal
    elif projected is not None:
        try:
            powered, initial, error, rounds, preview = projected_fit()
        except _RetryFullFit:
            powered, initial, error, rounds = solve(snapshot)
    else:
        powered, initial, error, rounds = solve(snapshot)
    # Report the actual departure from the handle trajectory, even when
    # rendezvous constraints or a free flyby velocity drove the optimizer.
    initial = initial + (goal-ideal_state)
    error = error + (goal-ideal_state)
    check_active()
    if preview is None:
        preview = predict(powered)
    if not preview["complete"] or preview["coverage_end_s"] < epoch+powered.duration_s:
        raise ManeuverError("time_coverage", "持续燃烧超出预测范围")
    overlay = {k: ideal[k] for k in ("times_s", "tracks_m", "velocities_m_s", "trajectory_events",
                                      "trajectory_id", "snapshot_id")}
    overlay["nodes"] = nodes
    if PAIR_DELTA in ids:
        overlay["pair_delta"] = {"ids": list(pair)}
    delivered = 0.
    for burn in powered.segments:
        exhaust = G0*burn.isp_s
        used = burn.impulse_ns(burn.duration_s)/exhaust
        delivered -= exhaust*math.log1p(-used/mass)
        mass -= used
    preview["burn_fit"] = dict(mode=options["mode"], plan=powered.to_dict(), ideal=overlay,
        delivered_delta_v_m_s=delivered,
        target_delta_v_m_s=sum(n.delta_v_m_s for n in plan.segments), comparison_s=when, iterations=rounds,
        initial_position_error_m=math.hypot(*initial[:3]), initial_velocity_error_m_s=math.hypot(*initial[3:]),
        position_error_m=math.hypot(*error[:3]), velocity_error_m_s=math.hypot(*error[3:]))
    return preview
