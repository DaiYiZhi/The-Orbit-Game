"""Review a complete isolated IAS15 trajectory before exposing its token."""
from __future__ import annotations

import bisect
import math

import numpy as np

from cde2.maneuvers.dynamics import PAIR_DELTA
from cde2.maneuvers.model import number, vec
from .flight_window import boundary, sample_pair_preview, sample_preview


def select_review_tracks(preview, request, snapshot):
    """Cull only provably separated Hermite curves before crossing worker IPC.

    Every physical participant was propagated. Test the same four Bezier
    controls as _curves, with both event limits and the complete port extents.
    The retained set is a superset of the candidates for isolated Jolt casts.
    """
    ids, required, rows = preview["_trajectory"]
    extents = snapshot["contact_extents_m"]
    player = request["body_id"]
    if set(ids) - {PAIR_DELTA} != set(extents) or set(ids) != set(required):
        raise ValueError("接触审核缺少参与者")
    pilot = ids.index(player)
    radius = np.array([extents[player]+extents.get(key, 0.)+.01 for key in ids])
    events = preview["trajectory_events"]
    states = dict(zip(preview["times_s"], rows, strict=True))
    left, right = states.copy(), states.copy()
    for event in events:
        for side, target in (("left", left), ("right", right)):
            target[event["time_s"]] = np.asarray([event[side][key] for key in ids]).reshape(len(ids), 6)
    times = sorted(left)
    keep = set(request["review_ids"])
    # The pair's inertial difference may lose submillimetre detail. Retain
    # its raw differential unconditionally for the downstream review.
    keep.update(snapshot.get("relative_pair") or snapshot.get("rigid_pair") or ())
    keep.add(PAIR_DELTA)
    nearby = np.zeros(len(ids), dtype=bool)
    for start, stop in zip(times, times[1:]):
        a, b = right[start], left[stop]
        h = (stop-start)/3.
        controls = np.stack((a[:, :3], a[:, :3]+h*a[:, 3:], b[:, :3]-h*b[:, 3:], b[:, :3]), axis=1)
        relative = controls[pilot]-controls
        if not np.isfinite(relative).all():
            raise ValueError("接触审核状态无效")
        nearby |= _lower_bounds(relative) <= radius
    keep.update(ids[i] for i in np.flatnonzero(nearby))
    selected = [i for i, key in enumerate(ids) if key in keep]
    retained = tuple(ids[i] for i in selected)
    preview["_trajectory"] = (retained, retained, np.ascontiguousarray(rows[:, selected]))
    preview["reviewed_body_ids"] = tuple(extents)
    for event in events:
        for side in ("left", "right"):
            event[side] = {key: event[side][key] for key in retained}
    preview["crafts"] = [item for item in preview["crafts"] if item["body_id"] in keep]
    preview["final_states"] = {key: state for key, state in preview["final_states"].items() if key in keep}
    requested = set(request["review_ids"])
    for node in preview["nodes"]:
        node["reference_states"] = {key: state for key, state in node["reference_states"].items() if key in requested}


def _curves(preview, key, times):
    """One cubic Bezier segment per continuous interval, with both event sides."""
    p = preview["tracks_m"][key]
    v = preview["velocities_m_s"][key]
    states = {t: (r, speed) for t, r, speed in zip(preview["times_s"], p, v, strict=True)}
    left, right = states.copy(), states.copy()
    for event in preview.get("trajectory_events", []):
        t = event["time_s"]
        left[t] = event["left"][key]
        right[t] = event["right"][key]
    a = np.array([right[t] for t in times[:-1]])
    b = np.array([left[t] for t in times[1:]])
    h = np.diff(times)[:, None]/3.
    return np.stack((a[:, 0], a[:, 0]+a[:, 1]*h, b[:, 0]-b[:, 1]*h, b[:, 0]), axis=1)


def _lower_bounds(curves):
    # The cubic stays inside the convex hull. This is only a conservative
    # rejection test. A chord intersection is never converted to an event.
    low = np.maximum(0., np.maximum(curves.min(axis=1), -curves.max(axis=1)))
    return np.linalg.norm(low, axis=1)


def closest(curves, times, start, stop):
    """Find all stationary distances of the relative cubic, plus endpoints."""
    best = math.inf
    when = None
    bounds = _lower_bounds(curves)
    for i in np.argsort(bounds):
        if bounds[i] > best:
            break
        if times[i+1] < start or times[i] > stop:
            continue
        h = times[i+1]-times[i]
        lo, hi = max(0., (start-times[i])/h), min(1., (stop-times[i])/h)
        a, b, c, d = curves[i]
        coeff = np.stack((a, 3*(b-a), 3*(a-2*b+c), d-a+3*(b-c)))
        derivative = sum(np.convolve(col, col[1:]*[1.,2.,3.]) for col in coeff.T)
        roots = np.polynomial.polynomial.polyroots(derivative)
        for u in [lo, hi, *(float(r.real) for r in roots if abs(r.imag) < 1.e-9 and lo < r.real < hi)]:
            distance = math.hypot(*np.polynomial.polynomial.polyval(u, coeff))
            if distance < best:
                best, when = distance, times[i]+h*u
    if when is None:
        raise ValueError("未覆盖相遇区间")
    return best, when


def _halves(p):
    a, b, c = (p[1:]+p[:-1])*.5
    d, e = (a+b)*.5, (b+c)*.5
    m = (d+e)*.5
    return np.array([p[0],a,d,m]), np.array([m,e,c,p[3]])


def _sweep(world, pair, t0, t1, delta, radius, depth=0):
    """Subdivide the relative curve, then cast both shapes in a common frame."""
    if _lower_bounds(delta[None])[0] > radius:
        return None
    deviation = delta[1:3]-(delta[0]+(delta[3]-delta[0])*np.array([[1/3], [2/3]]))
    if depth < 20 and np.max(np.abs(deviation)) > .00002 and t1-t0 > .00001:
        a, b = _halves(delta)
        mid = (t0+t1)*.5
        return (_sweep(world, pair, t0, mid, a, radius, depth+1)
                or _sweep(world, pair, mid, t1, b, radius, depth+1))
    origin = np.zeros(3)
    hits = world.query_contacts(t0, t1, {pair[0]: delta[0], pair[1]: origin},
                                {pair[0]: delta[3], pair[1]: origin})
    return min(hits, key=lambda hit: hit["time_s"], default=None)


def _trim(preview, t):
    """No dynamics are predicted after the first Jolt contact."""
    i = bisect.bisect_left(preview["times_s"], t)
    for key, points in preview["tracks_m"].items():
        state = sample_preview(preview, key, t)
        if not state:
            raise ValueError("接触时刻超出轨迹覆盖")
        points[i:] = [state[:3]]
        preview["velocities_m_s"][key][i:] = [state[3:]]
    preview["times_s"][i:] = [t]
    preview["sample_kinds"][i:] = [2]
    preview["coverage_end_s"] = t
    preview["trajectory_events"] = [e for e in preview["trajectory_events"] if e["time_s"] <= t]
    preview.pop("final_states", None)


def review(world, preview, command):
    player = command["body_id"]
    plan = command["plan"]
    nodes = [n for n in preview["nodes"] if n["body_id"] == player and n["plan_id"] == plan["id"]
             and n["revision"] == plan["revision"]]
    if not preview["complete"] or [n["node_id"] for n in nodes] != [s["id"] for s in plan["segments"]]:
        raise ValueError("机动节点覆盖不完整")
    times = sorted(set(preview["times_s"]) | {e["time_s"] for e in preview["trajectory_events"]})
    if len(times) < 2:
        raise ValueError("预测覆盖不足")
    constraint = command.get("constraint") or {}
    target = constraint.get("target_body_id", command.get("target_body_id"))
    craft = world.flight.crafts[player]
    final = next(c for c in preview["crafts"] if c["body_id"] == player)
    report = dict(delta_v_m_s=sum(n["delta_v_m_s"] for n in nodes),
                  fuel_kg=craft.fuel_mass_kg-final["fuel_mass_kg"], contact=None, failures=[])
    participants = preview.pop("reviewed_body_ids", None)
    if participants is not None:
        if set(participants) != set(world.bodies):
            raise ValueError("接触审核场景已更新")
        report["reviewed_bodies"] = len(participants)
    own = _curves(preview, player, times)
    pair = preview.get("pair_delta", {}).get("ids", ())
    pair_curves = None
    for body, item in world.bodies.items():
        if body == player or (participants is not None and body not in preview["tracks_m"]):
            continue
        if player in pair and body in pair:
            # Submillimetre gaps can be smaller than one ULP of either ship's
            # inertial position. Preserve the IAS15 differential through Jolt.
            relative = _curves(preview, PAIR_DELTA, times)
            if player != pair[0]:
                relative *= -1.
        else:
            relative = own-_curves(preview, body, times)
        radius = world.bodies[player]["radius"]+item["radius"]
        if body == target:
            pair_curves, target_radius = relative, radius
        # Only Jolt may report a hit. Pad the broad phase for local port shapes.
        bound = sum(world.bodies[b].get("extent", world.bodies[b]["radius"]) for b in (player, body))+.01
        for i in np.flatnonzero(_lower_bounds(relative) <= bound):
            if report["contact"] and times[i] >= report["contact"]["time_s"]:
                break
            hit = _sweep(world, (player,body), times[i], times[i+1], relative[i], bound)
            if hit and (not report["contact"] or hit["time_s"] < report["contact"]["time_s"]):
                report["contact"] = hit
                break
    hit = report["contact"]
    failures = report["failures"]
    if constraint:
        if pair_curves is None:
            raise ValueError("比较对象不在本次预览中")
        arrival = number(constraint["arrival_s"], "arrival_s")
        departure = number(constraint["departure_s"], "departure_s")
        if not times[0] <= departure < arrival <= times[-1]:
            raise ValueError("相遇窗口超出预测覆盖")
        goal = constraint["clearance_m"]
        terminal = constraint.get("relative_velocity_m_s")
        mode = boundary(goal, terminal)
        tolerance = number(constraint["position_tolerance_m"], "position_tolerance_m", minimum=0)
        dv_tolerance = number(constraint["speed_tolerance_m_s"], "speed_tolerance_m_s", minimum=0)
        if player in pair and target in pair:
            delta = np.array(sample_pair_preview(preview, arrival, "right"))
            if player != pair[0]:
                delta *= -1.
        else:
            delta = np.subtract(sample_preview(preview, player, arrival, "right"),
                                sample_preview(preview, target, arrival, "right"))
        stop = times[-1] if mode == "flyby" else arrival
        if hit:
            stop = hit["time_s"] if goal == 0 else min(stop, hit["time_s"])
        minimum, at = closest(pair_curves, times, departure, max(departure, stop))
        report.update(mode=mode, closest_s=at, clearance_m=minimum-target_radius,
                      arrival_speed_m_s=math.hypot(*delta[3:]),
                      speed_error_m_s=math.hypot(*(delta[3:]-terminal)) if terminal is not None else None,
                      position_error_m=math.hypot(*(delta[:3]-vec(constraint["offset_m"]))))
        if mode == "flyby":
            if abs(report["clearance_m"]-goal) > tolerance or abs(at-arrival) > 1.:
                failures.append("最近净距或时刻超差")
        elif report["position_error_m"] > tolerance:
            failures.append("到达位置超差")
        if terminal is not None and report["speed_error_m_s"] > dv_tolerance:
            failures.append("相对速度向量超差")
        if report["delta_v_m_s"] > number(constraint["budget_m_s"], "budget_m_s", minimum=0):
            failures.append("Δv 超预算")
        if goal == 0 and (not hit or target not in hit["bodies"] or abs(hit["time_s"]-arrival) > .1):
            failures.append("Jolt 未确认指定时刻的首次接触")
    if hit:
        if not constraint or constraint["clearance_m"] != 0 or target not in hit["bodies"]:
            port = world.bodies[player].get("port")
            if (not command.get("port_mm_s") or target not in hit["bodies"]
                    or not port or hit["shapes"] != [port["id"]]*2):
                failures.append("沿途提前接触")
        if any(n["time_s"]+n["duration_s"] > hit["time_s"]+1.e-6 for n in nodes):
            failures.append("接触后仍有待执行节点")
        _trim(preview, hit["time_s"])
    return report
