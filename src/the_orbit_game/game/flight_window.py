"""Read-only transfer estimates and continuous relative-trajectory queries.

The manual grid keeps its zero-revolution Lambert estimates. Matched transport
suggestions can compare an extra turn. Only the separate IAS15 preview and
Jolt review can authorize a plan.
"""
from __future__ import annotations

import bisect
import math

import numpy as np

from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.model import ManeuverError, cross, number, vec


def boundary(clearance, velocity=None):
    clearance = number(clearance, "clearance_m", minimum=0)
    if velocity is not None:
        vec(velocity, "relative_velocity_m_s")
        return "match" if clearance > 0 else "matched_contact"
    return "flyby" if clearance > 0 else "contact"


def periapsis_altitude(position, velocity, mu, radius):
    """Scalar diagnostic for the primary-relative osculating periapsis."""
    distance = math.hypot(*position)
    if not distance:
        return -radius
    h = math.hypot(*cross(position, velocity))
    p = h*(h/mu)
    radial_speed = math.fsum(r*v for r, v in zip(position, velocity))/distance
    # e cos(f) and e sin(f) avoid the loss of significance of 1 + 2 E h²/μ²
    # on nearly circular orbits. No division by the specific orbital energy.
    e = math.hypot(p/distance-1., radial_speed*(h/mu))
    return p/(1.+e)-radius


def minimum_periapsis(states, mu, radius):
    """Reduce ship and primary state pairs for a single preview branch, in SI."""
    import ctypes as ct
    from the_orbit_game.maneuvers.native import enabled, library

    rows = np.require(states, dtype=np.float64, requirements=["C", "A"])
    if rows.ndim != 4 or rows.shape[1:] != (2, 2, 3) or not len(rows):
        raise ValueError("缺少主星相对轨迹，无法核对近心点")
    if not enabled():
        return min(periapsis_altitude(p, v, mu, radius) for p, v in rows[:, 0]-rows[:, 1])
    minimum = ct.c_double()
    code = library().the_orbit_game_fc_min_periapsis(rows.ctypes.data_as(ct.POINTER(ct.c_double)), len(rows),
                                            mu, radius, ct.byref(minimum))
    if code:
        raise ValueError("近心点计算输入或结果无效")
    return minimum.value


def sample_preview(preview, body_id, time_s, side="left"):
    """Exact event limits and FP64 Hermite derivatives, no extrapolation."""
    times = preview.get("times_s", ())
    packed = preview.get("pair_delta", {}).get("states") if body_id == PAIR_DELTA else None
    points = packed if packed is not None else preview.get("tracks_m", {}).get(body_id)
    if not points or not times or not times[0] <= time_s <= times[-1] or side not in ("left", "right"):
        return None
    velocities = preview.get("velocities_m_s", {}).get(body_id)

    def state(i):
        if packed is not None:
            return points[i][:3], points[i][3:]
        return points[i], velocities[i] if velocities else ()

    i = bisect.bisect_right(times, time_s)-1
    j = i+1
    t0, t1 = times[i], times[j] if j < len(times) else time_s
    first = last = None
    for event in preview.get("trajectory_events", ()):
        t = event["time_s"]
        if not t0 <= t <= t1:
            continue
        limit = side if t == time_s else "right" if t < time_s else "left"
        value = (event.get("pair_delta", {}).get(limit) if packed is not None
                 else event.get(limit, {}).get(body_id))
        if value is None:
            continue
        if t == time_s:
            return [*value[0], *value[1]]
        if t < time_s:
            first, t0 = value, t
        else:
            last, t1 = value, t
    if time_s == times[i]:
        if side == "left":
            i = bisect.bisect_left(times, time_s)
        r, v = state(i)
        return [*r, *v]
    h = t1-t0
    u = (time_s-t0)/h
    first, last = first or state(i), last or state(j)
    a = np.array(first[0])
    dr = np.array(last[0])-a
    if packed is None and not velocities:
        return (a+u*dr).tolist()
    v, w = np.array(first[1]), np.array(last[1])
    p = a+dr*(u*u*(3-2*u))+h*u*(1-u)*((1-u)*v-u*w)
    d = dr*(6*u*(1-u)/h)+(1-u)*(1-3*u)*v+u*(3*u-2)*w
    return [*p.tolist(), *d.tolist()]


def sample_pair_preview(preview, time_s, side="left"):
    """Follower minus anchor, in the order of pair_delta.ids, including event sides."""
    state = sample_preview(preview, PAIR_DELTA, time_s, side)
    return state if state is not None and len(state) == 6 else None


def _stumpff(z):
    if abs(z) < 1e-5:
        return .5-z/24+z*z/720, 1/6-z/120+z*z/5040
    w = math.sqrt(abs(z))
    if z < 0:
        return (1-math.cosh(w))/z, (w-math.sinh(w))/(w*z)
    return 2*math.sin(w/2)**2/z, (w-math.sin(w))/(w*z)


def lambert(start, end, normal, seconds, mu):
    """Universal variables, prograde relative to the departure angular momentum."""
    r1, r2 = math.hypot(*start), math.hypot(*end)
    c = float(np.dot(start, end)/(r1*r2))
    cross = np.cross(start, end)
    if seconds <= 0 or mu <= 0 or abs(c) >= 1-1e-12 or not np.any(normal):
        raise ValueError("singular transfer")
    a = math.copysign(math.sqrt(r1*r2*(1+c)), float(cross@normal))

    def evaluate(z):
        c2, c3 = _stumpff(z)
        y = r1+r2+a*(z*c3-1)/math.sqrt(c2)
        if y <= 0:
            return 0., 0.
        return ((y/c2)**1.5*c3+a*math.sqrt(y))/math.sqrt(mu), y

    lo, hi = -4., 4*math.pi**2
    while evaluate(lo)[0] > seconds:
        lo *= 2
        if lo < -16384:
            raise ValueError("transfer out of range")
    for _ in range(64):
        mid = (lo+hi)/2
        t, y = evaluate(mid)
        if abs(t-seconds) < 1e-10:
            break
        if t < seconds:
            lo = mid
        else:
            hi = mid
    if not y or abs(t-seconds) > max(1e-5, 5e-12*seconds):
        raise ArithmeticError("Lambert iteration failed")
    g = a*math.sqrt(y/mu)
    return (end-(1-y/r1)*start)/g, ((1-y/r2)*end-start)/g


def impulse(node, offset, dv, isp):
    vector = list(map(float, dv))
    return _impulse(node, offset, vector, isp, math.hypot(*vector))


def _impulse(node, offset, vector, isp, magnitude):
    return dict(id=node, kind="impulse", start_s=offset, duration_s=0, isp_s=isp,
                delta_v_m_s=magnitude, direction=dict(mode="vector", vector=vector
                                                     if magnitude > 1e-14 else [1., 0., 0.]))


def estimate(initial, target, mu, radius, clearance, terminal, flight_s):
    r, v = initial[:3], initial[3:]
    target_r, target_v = target[:3], target[3:]
    normal = np.cross(r, v)
    radial = target_r/math.hypot(*target_r)
    offset = radial*(radius+clearance)
    if terminal is None:
        # At a local minimum the relative velocity is perpendicular to the
        # line of centres. At first contact it points into the contact surface.
        for _ in range(3):
            _, arrival = lambert(r, target_r+offset, normal, flight_s, mu)
            relative = arrival-target_v
            speed = math.hypot(*relative)
            if speed < 1e-8:
                break
            direction = relative/speed
            axis = radial-direction*float(radial@direction) if clearance > 0 else -direction
            if math.hypot(*axis) < 1e-8:
                axis = np.cross(target_r, target_v)
            offset = axis*((radius+clearance)/math.hypot(*axis))
    departure, arrival = lambert(r, target_r+offset, normal, flight_s, mu)
    relative = arrival-target_v
    corrections = [departure-v]
    if terminal is not None:
        corrections.append(np.array(terminal)-relative)
    return corrections, offset.tolist(), math.hypot(*relative)


def estimate_row(inputs, physical, clearance, terminal):
    """One bounded native call per visible row, in departure order."""
    import ctypes as ct
    from the_orbit_game.maneuvers.native import library, NativeContext
    data = np.ascontiguousarray(inputs, dtype=np.float64)
    if data.shape != (len(inputs), 13) or len(inputs) > 21:
        raise ValueError("Invalid transfer grid")
    result = np.zeros((len(data), 10))
    status = (ct.c_int32*len(data))()
    velocity = None if terminal is None else (ct.c_double*3)(*terminal)
    pointer = ct.POINTER(ct.c_double)
    NativeContext.check(library().the_orbit_game_fc_lambert_row(data.ctypes.data_as(pointer), len(data),
        physical["mu"], physical["radius"], clearance, velocity, result.ctypes.data_as(pointer), result.size, status))
    return zip(status, result, strict=True)


def scan_rows(preview, spec, physical, *, preference=None):
    """Stream the original grid, then optionally refine without adding plot rows."""
    grid = []
    samples = {}
    for row, alternatives in _evaluate_rows(preview, spec, physical, samples, preference is not None):
        if preference is not None:
            grid.append(alternatives)
        yield row
    if preference is not None:
        from .flight_advisor import suggest

        def evaluate(departures, arrival):
            subgrid = dict(spec, departures_s=departures, arrivals_s=[arrival])
            return next(_evaluate_rows(preview, subgrid, physical, samples, True))[1]

        return (yield from suggest(preference, physical["fuel"], grid, evaluate))


def _evaluate_rows(preview, spec, physical, samples, compare_turn):
    """One row per yield. Cache the authoritative samples across the grid."""
    import ctypes as ct
    from the_orbit_game.maneuvers.native import library, NativeContext

    clearance = spec["clearance_m"]
    terminal = spec.get("relative_velocity_m_s")
    mode = boundary(clearance, terminal)
    primary = spec["reference_body_id"]
    now = preview["times_s"][0]
    pair = preview.get("pair_delta", {}).get("ids")

    def relative(key, t):
        if (key, t) not in samples:
            if pair and key == pair[0]:
                # Add the short baseline after subtracting the large common
                # translation, preserving the launch geometry near the primary.
                anchor = relative(pair[1], t)
                delta = sample_pair_preview(preview, t, "right")
                samples[key, t] = anchor+delta if anchor is not None and delta is not None else None
            else:
                p = sample_preview(preview, key, t, "right")
                q = sample_preview(preview, primary, t, "right")
                samples[key, t] = np.subtract(p, q) if p and q and len(p) == len(q) == 6 else None
        return samples[key, t]

    def endpoint(key, epoch, record):
        state = relative(key, epoch)
        record[0] = epoch
        record[1] = state is not None
        if state is not None:
            record[2:] = state

    # Pack each departure once. Keep the ctypes pointers and their owners
    # local to this generator, and detach every row before yielding it.
    epochs = spec["departures_s"]
    count = len(epochs)
    if not 1 <= count <= 21:
        raise ValueError("Invalid transfer grid")
    starts = np.zeros((count, 8))
    for departure, record in zip(epochs, starts, strict=True):
        endpoint(spec["body_id"], departure, record)
    end = np.zeros(8)
    result = np.empty((count, 15))
    pointer = ct.POINTER(ct.c_double)
    first, last, output = (a.ctypes.data_as(pointer) for a in (starts, end, result))
    codes = (ct.c_int32*count)()
    isp = physical["isp"]
    # Older callers have no surface model. Never treat a partial one as complete.
    if ("primary_radius" in physical) != ("ship_extent" in physical):
        raise ValueError("Incomplete transfer geometry")
    radius, extent = physical.get("primary_radius", 0.), physical.get("ship_extent", 0.)
    surface = radius > 0. or extent > 0.
    params = (ct.c_double*9)(physical["mu"], physical["radius"], clearance, radius, extent,
                              isp, physical["mass"], physical["fuel"], spec["budget_m_s"])
    velocity = None if terminal is None else (ct.c_double*3)(*terminal)
    statuses = ("estimate", "no_solution", "failed", "surface", "budget", "order", "coverage")
    scan = library().the_orbit_game_fc_window_row
    if compare_turn:
        if clearance <= 0. or tuple(terminal or ()) != (0., 0., 0.):
            raise ValueError("Extra turns require a positive-clearance, matched-speed transfer")
        solve_turn = library().the_orbit_game_fc_window_one_rev
        arcs = np.empty((count, 2, 15))
        arc_data = arcs.ctypes.data_as(pointer)
        arc_codes = (ct.c_int32*(count*2))()

    def decode(departure, arrival, code, values):
        status = statuses[code]
        cell = dict(departure_s=departure, arrival_s=arrival, status=status)
        if surface and status in ("surface", "estimate", "budget"):
            cell["periapsis_altitude_m"] = values[12]
        if status not in ("estimate", "budget"):
            return cell
        nodes = [_impulse("N01", departure-now, values[:3], isp, values[10])]
        if terminal is not None:
            nodes.append(_impulse("N02", arrival-now, values[3:6], isp, values[11]))
        cell.update(delta_v_m_s=values[13], fuel_kg=values[14],
                    speed_m_s=values[9], segments=nodes,
                    constraint=dict(mode=mode, departure_s=departure, arrival_s=arrival,
                        epoch_s=now, context_revision=physical.get("context_revision", 0),
                        target_body_id=spec["target_body_id"], offset_m=values[6:9],
                        relative_velocity_m_s=terminal, clearance_m=clearance,
                        position_tolerance_m=spec["position_tolerance_m"],
                        speed_tolerance_m_s=spec["speed_tolerance_m_s"], budget_m_s=spec["budget_m_s"]))
        return cell

    for arrival in spec["arrivals_s"]:
        endpoint(spec["target_body_id"], arrival, end)
        NativeContext.check(scan(first, count, last, params, velocity, output, result.size, codes))
        row = [decode(t, arrival, code, values)
               for t, code, values in zip(epochs, codes, result.tolist(), strict=True)]
        if not compare_turn:
            yield row, None
            continue
        NativeContext.check(solve_turn(first, count, last, params, arc_data, arcs.size, arc_codes, len(arc_codes)))
        # With the same arrival time the cheaper feasible arc dominates.
        # Break ties in favor of the original grid, then the first root.
        alternatives = row.copy()
        for i, cell in enumerate(row):
            cost = cell["fuel_kg"] if cell["status"] == "estimate" else math.inf
            for j in range(2):
                if arc_codes[2*i+j] == 0 and arcs[i, j, 14] < cost:
                    best = decode(epochs[i], arrival, 0, arcs[i, j].tolist())
                    best.update(revolutions=1, lambert_branch=j)
                    alternatives[i], cost = best, best["fuel_kg"]
        yield row, alternatives


def window_spec(cmd, world):
    spec = dict(cmd)
    craft, target, primary = (spec[k] for k in ("body_id", "target_body_id", "reference_body_id"))
    if (craft == target or not all(key in world.flight.crafts and world.bodies[key]["primary"] == primary
                                   for key in (craft, target)) or not world.bodies[primary]["mu"]):
        raise ManeuverError("ineligible_target", "请选择绕同一主星的两艘航天器")
    if world.bodies[craft].get("isp_s") is None and "hardware" in world.bodies[craft]:
        raise ManeuverError("ineligible_target", "本船没有主发动机")
    for k in ("departures_s", "arrivals_s"):
        values = spec[k]
        if not isinstance(values, list) or not 1 <= len(values) <= 21:
            raise ValueError("时间轴应有 1 至 21 个采样点")
        spec[k] = [number(t, k, minimum=0) for t in values]
    for k, default in (("clearance_m", 1000), ("budget_m_s", 12000), ("position_tolerance_m", 50),
                       ("speed_tolerance_m_s", .1)):
        spec[k] = number(spec.get(k, default), k, minimum=0)
    boundary(spec["clearance_m"], spec.get("relative_velocity_m_s"))
    c = world.flight.crafts[craft]
    physical = dict(context_revision=world.service.context_revision, mu=world.bodies[primary]["mu"],
                    primary_radius=world.bodies[primary]["radius"], ship_extent=world.bodies[craft]["extent"],
                    radius=world.bodies[craft]["radius"]+world.bodies[target]["radius"],
                    isp=world.bodies[craft].get("isp_s", 1200.), mass=c.dry_mass_kg+c.fuel_mass_kg, fuel=c.fuel_mass_kg)
    return spec, physical
