"""Review a complete isolated IAS15 trajectory before exposing its token."""
from __future__ import annotations

import bisect
import math

import numpy as np

from the_orbit_game.maneuvers.dynamics import PAIR_DELTA
from the_orbit_game.maneuvers.model import number, parse_plan, vec
from .flight_window import boundary, minimum_periapsis, sample_pair_preview, sample_preview
from .native_review import ReviewGrid, chords, closest


def select_review_tracks(preview, request, snapshot):
    """Cull only provably separated Hermite curves before crossing worker IPC.

    Every physical participant was propagated. Test the same four Bezier
    controls as ReviewGrid, with both event limits and the complete port extents.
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
    keep = set(request["_review_tracks"])
    # The pair's inertial difference may lose submillimetre detail. Retain
    # its raw differential unconditionally for the downstream review.
    keep.update(snapshot.get("relative_pair") or snapshot.get("rigid_pair") or ())
    keep.add(PAIR_DELTA)
    from the_orbit_game.maneuvers.native import review_candidates
    nearby = review_candidates(pilot, radius, times, right, left)
    keep.update(ids[i] for i in np.flatnonzero(nearby))
    selected = [i for i, key in enumerate(ids) if key in keep]
    retained = tuple(ids[i] for i in selected)
    preview["_trajectory"] = (retained, retained, np.ascontiguousarray(rows[:, selected]))
    preview["reviewed_body_ids"] = tuple(extents)
    for event in events:
        for side in ("left", "right"):
            event[side] = {key: event[side][key] for key in retained}
    if not snapshot.get("fleet"):
        # Only fleet levels restrict the public roster and node metadata.
        return
    preview["crafts"] = [item for item in preview["crafts"] if item["body_id"] in keep]
    preview["final_states"] = {key: state for key, state in preview["final_states"].items() if key in keep}
    requested = set(request["review_ids"])
    for node in preview["nodes"]:
        node["reference_states"] = {key: state for key, state in node["reference_states"].items() if key in requested}


def _lower_bounds(curves):
    # The cubic stays inside the convex hull. This is only a conservative
    # rejection test. A chord intersection is never converted to an event.
    low = np.maximum(0., np.maximum(curves.min(axis=1), -curves.max(axis=1)))
    return np.linalg.norm(low, axis=1)


def _sweep(world, pair, times, relative, radius, until):
    """Only the isolated Jolt query can turn a candidate chord into a hit."""
    origin = np.zeros(3)
    for row in chords(relative, times, radius, until):
        hits = world.query_contacts(float(row[0]), float(row[1]), {pair[0]: row[2:5], pair[1]: origin},
                                    {pair[0]: row[5:], pair[1]: origin})
        if hits:
            return min(hits, key=lambda hit: hit["time_s"])
    return None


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


def _branch_periapsis(branch, epochs, player, primary, mu, radius):
    """Use exact right limits for the entire plan, including coincident nodes."""
    times = branch["times_s"]
    # sample_preview selects the first matching event. Index these once instead
    # of rescanning all events for both bodies at every cutoff.
    right = {}
    for event in branch.get("trajectory_events", ()):
        right.setdefault(event["time_s"], event["right"])
    rows = []
    for t in dict.fromkeys(epochs):
        if not times or not times[0] <= t <= times[-1]:
            raise ValueError("缺少主星相对轨迹，无法核对近心点")
        side = right.get(t)
        if side is not None and player in side and primary in side:
            rows.append((side[player], side[primary]))
            continue
        # Older previews can omit an event or retain only some columns.
        ship = sample_preview(branch, player, t, "right")
        ref = sample_preview(branch, primary, t, "right")
        if not ship or not ref or len(ship) != 6 or len(ref) != 6:
            raise ValueError("缺少主星相对轨迹，无法核对近心点")
        rows.append(((ship[:3], ship[3:]), (ref[:3], ref[3:])))
    return minimum_periapsis(rows, mu, radius)


def _window_clearance(world, preview, command, report, times, primary_path):
    """Recheck edited handles and the fitted burns before issuing a token.

    The pericentre is an orbital planning constraint. Only Jolt sweeps can
    report contact. A burn can dip below the surface between two safe coasts.
    """
    player = command["body_id"]
    ship = world.bodies[player]
    primary = ship["primary"]
    center = world.bodies[primary]
    radius, mu = center["radius"], center["mu"]

    epoch = command["effective_time_s"]
    cutoffs = [epoch+(s["start_s"]+s["duration_s"]) for s in command["plan"]["segments"]]
    peri = _branch_periapsis(preview, cutoffs, player, primary, mu, radius)
    minimum, _ = closest(primary_path, times, times[0], times[-1])
    report.update(primary_body_id=primary, periapsis_altitude_m=peri, min_altitude_m=minimum-radius)
    limiting = min(peri, minimum-radius)
    if limiting <= ship["extent"]:
        report["failures"].append("执行轨道近心点或沿途地表净空不足")
    if fit := preview.get("burn_fit"):
        ideal = fit["ideal"]
        expected = _branch_periapsis(ideal, (n["time_s"] for n in ideal["nodes"]), player, primary, mu, radius)
        report["ideal_periapsis_altitude_m"] = expected
        ideal_grid = ReviewGrid(ideal)
        ideal_times = ideal_grid.times
        path = ideal_grid.curves(player)-ideal_grid.curves(primary)
        ideal_minimum, _ = closest(path, ideal_times, ideal_times[0], ideal_times[-1])
        limiting = min(limiting, expected, ideal_minimum-radius)
        if min(expected, ideal_minimum-radius) <= ship["extent"]:
            report["failures"].append("手柄轨道近心点或沿途地表净空不足")
    report["surface_clearance_m"] = limiting-ship["extent"]


def review(world, preview, command):
    player = command["body_id"]
    plan = command["plan"]
    nodes = [n for n in preview["nodes"] if n["body_id"] == player and n["plan_id"] == plan["id"]
             and n["revision"] == plan["revision"]]
    if not preview["complete"] or [n["node_id"] for n in nodes] != [s["id"] for s in plan["segments"]]:
        raise ValueError("机动节点覆盖不完整")
    grid = ReviewGrid(preview)
    times = grid.times
    constraint = command.get("constraint") or {}
    target = constraint.get("target_body_id", command.get("target_body_id"))
    craft = world.flight.crafts[player]
    final = next(c for c in preview["crafts"] if c["body_id"] == player)
    if "burn_fit" in preview:
        delivered = preview["burn_fit"]["delivered_delta_v_m_s"]
    else:
        # Burn nodes carry an optional editor field. Only the actual thrust
        # curve and the mass at the start of this revision determine their Δv.
        fuel = preview.pop("_replacement_fuel_kg") if command.get("replace_active") else craft.fuel_mass_kg
        delivered = parse_plan(plan).delivered_delta_v_m_s(craft.dry_mass_kg + fuel)
    report = dict(delta_v_m_s=delivered, fuel_kg=craft.fuel_mass_kg-final["fuel_mass_kg"],
                  contact=None, failures=[])
    participants = preview.pop("reviewed_body_ids", None)
    if participants is not None:
        if set(participants) != set(world.bodies):
            raise ValueError("接触审核场景已更新")
        report["reviewed_bodies"] = len(participants)
    own = grid.curves(player)
    pair = preview.get("pair_delta", {}).get("ids", ())
    pair_curves = None
    primary = world.bodies[player]["primary"] if "mode" in constraint else None
    primary_path = None
    for body, item in world.bodies.items():
        if body == player or (participants is not None and body not in preview["tracks_m"]):
            continue
        if player in pair and body in pair:
            # Submillimetre gaps can be smaller than one ULP of either ship's
            # inertial position. Preserve the IAS15 differential through Jolt.
            relative = grid.curves(PAIR_DELTA)
            if player != pair[0]:
                relative *= -1.
        else:
            relative = own-grid.curves(body)
        radius = world.bodies[player]["radius"]+item["radius"]
        if body == target:
            pair_curves, target_radius = relative, radius
        if body == primary:
            primary_path = relative
        # Only Jolt may report a hit. Pad the broad phase for local port shapes.
        bound = sum(world.bodies[b].get("extent", world.bodies[b]["radius"]) for b in (player, body))+.01
        until = report["contact"]["time_s"] if report["contact"] else None
        hit = _sweep(world, (player, body), times, relative, bound, until)
        if hit and (until is None or hit["time_s"] < until):
            report["contact"] = hit
    hit = report["contact"]
    failures = report["failures"]
    if constraint:
        if "reserve_kg" in constraint:
            reserve = number(constraint["reserve_kg"], "reserve_kg", minimum=0.)
            report.update(reserve_kg=reserve, remaining_kg=final["fuel_mass_kg"])
            if final["fuel_mass_kg"] < reserve:
                failures.append("实际点火后余油低于保留量")
        if "arrival_kind" in constraint:
            from .flight_transfer import review_arrival
            review_arrival(world, preview, command, grid, report)
            if hit:
                failures.append("沿途提前接触")
                _trim(preview, hit["time_s"])
            return report
        if "mode" in constraint:
            if primary_path is None:
                raise ValueError("缺少主星相对轨迹，无法核对近心点")
            _window_clearance(world, preview, command, report, times, primary_path)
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
