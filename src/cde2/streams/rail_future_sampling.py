"""Select display times from rail-relative motion; integrations stay in their own backend."""
import numpy as np

from .rail_gravity import gravity_sources


def reference_indices(table, bodies, time_s):
    names = {str(body[key]).casefold(): i for i, body in enumerate(table.bodies)
             for key in ("body_id", "display_name") if body.get(key)}
    result = {}
    sources = gravity_sources(table)
    rows = None
    for body in bodies:
        tags = body.get("tags", {})
        idx = names.get(str(tags.get("frame_body_id") or body.get("frame_body_id")).casefold(),
                        tags.get("frame_idx", body.get("frame_idx")))
        if not isinstance(idx, int) or not 0 <= idx < table.body_count:
            if not sources:
                continue
            if rows is None:
                rows = table.sample_array(time_s)[:, :3]
            distance = rows - body["state"][:3]
            squared = np.einsum("ij,ij->i", distance, distance)
            idx = max(sources, key=lambda source: source[1] / max(squared[source[0]], 1e-30))[0]
        result[body["body_id"]] = idx
    return result


def refined_times(times, relative_states, limit):
    """Bisect the largest velocity/position turns first within the display budget."""
    if len(times) >= limit:
        return None
    grid = np.asarray(times)
    dt = np.diff(grid)
    score = np.zeros(len(dt))
    for rows in relative_states:
        p, v = rows[:, :3], rows[:, 3:]
        for vector in (p, v):
            left, right = vector[:-1], vector[1:]
            angle = np.arctan2(np.linalg.norm(np.cross(left, right), axis=1),
                               np.einsum("ij,ij->i", left, right))
            np.maximum(score, angle, out=score)
        # Indistinguishable endpoint directions can hide a whole revolution.
        radius_sq = np.einsum("ij,ij->i", p, p)
        rate = np.divide(np.linalg.norm(np.cross(p, v), axis=1), radius_sq,
                         where=radius_sq > 0, out=np.zeros_like(radius_sq))
        np.maximum(score, dt*np.minimum(rate[:-1], rate[1:]), out=score)
        # Radial acceleration can bend an eccentric arc while both directions
        # change little. Bound the step in units of the local dynamical time.
        radius = np.sqrt(np.minimum(radius_sq[:-1], radius_sq[1:]))
        bend = dt*np.linalg.norm(np.diff(v, axis=0), axis=1)
        np.maximum(score, np.sqrt(np.divide(bend, radius, where=radius > 0,
                                           out=np.zeros_like(radius))), out=score)
    indices = np.flatnonzero(score > .45)
    if not len(indices):
        return None
    room = limit-len(times)
    if len(indices) > room:
        indices = indices[np.argsort(-score[indices], kind="stable")[:room]]
    mids = grid[indices] + dt[indices]*.5
    result = np.union1d(grid, mids)
    return result.tolist() if len(result) > len(times) else None


def refined_prediction_times(prediction, frames, snapshot, table, budget):
    ids, _, states = prediction["_trajectory"]
    times = prediction["times_s"]
    limit = min(8192, budget // len(ids) - 2*len(prediction["trajectory_events"]))
    if len(times) >= limit:
        return None
    slots = {bid: i for i, bid in enumerate(ids)}
    # A craft can be admitted without its parent in a tight wire budget.
    # Read the parent from the same validated Rail used by the integration.
    centers = {}
    for ref in set(frames.values()):
        if ref in slots:
            centers[ref] = states[:, slots[ref]]
        else:
            index = next(i for i, body in enumerate(table.bodies) if body.get("body_id", f"rail_{i}") == ref)
            rows = [table.sample_selected(t, [index])[0] for t in times]
            centers[ref] = np.asarray(rows)*snapshot["units"].meters_per_unit
    return refined_times(times, (states[:, slots[bid]] - centers[ref] for bid, ref in frames.items() if bid in slots),
                         limit)
