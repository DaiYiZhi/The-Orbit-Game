"""Select display times from rail-relative motion. The physical grid is independent."""
import ctypes as ct
import math
import os
import weakref

import numpy as np

from .rail_gravity import gravity_sources


_Doubles = ct.POINTER(ct.c_double)
_Indices = ct.POINTER(ct.c_int32)


class _ForecastReader:
    """One immutable native mapping per open table. Never share force caches."""

    def __init__(self, lib, table, fd):
        self.handle = ct.c_void_p()
        self.sample = lib.the_orbit_game_fc_forecast_rail
        code = lib.the_orbit_game_fc_forecast_open(fd, table.data_offset, table.frame_count, table.body_count,
            table.sample_dt, table.hermite, table.start, table.end, ct.byref(self.handle))
        if code:
            raise ValueError(f"Invalid Rail forecast mapping (code {code})")
        self._finalizer = weakref.finalize(self, lib.the_orbit_game_fc_forecast_free, self.handle)


def forecast_rows(table, times, columns, scale=1., *, tracks=False):
    """Borrow the verified descriptor while building a private forecast batch."""
    from the_orbit_game.maneuvers.native import enabled, library
    from .rail_table import RailTable

    grid = np.require(times, dtype=np.float64, requirements=["C", "A"])
    count = len(columns)
    if (grid.ndim != 1 or not math.isfinite(scale) or count*len(grid) > 262144
            or any(type(i) is not int or not 0 <= i < min(table.body_count, 2**31) for i in columns)):
        raise ValueError("Invalid Rail forecast request")
    shape = (count, len(grid), 7) if tracks else (len(grid), count, 6)
    result = np.empty(shape, dtype="<f8")
    if not result.size:
        return result
    if not isinstance(table, RailTable) or not enabled():
        # Explicit diagnostic backend and protocol-only table adapters.
        if tracks:
            result[:, :, 0] = grid
        for i, at in enumerate(grid):
            dest = result[:, i, 1:] if tracks else result[i]
            np.multiply(table.sample_selected(at, columns), scale, out=dest)
        return result
    ids = np.asarray(columns, dtype=np.int32)
    with table._read_lock:
        fd = table._file.fileno()
        if table._stat_key(os.fstat(fd)) != table.file_stat:
            raise ValueError("Rail changed after validation")
        reader = table._forecast_reader
        if reader is None:
            table._forecast_reader = reader = _ForecastReader(library(), table, fd)
    # A local reference pins the mapping even if the table closes during
    # a GIL-free read. Other callers may sample it into their own arrays.
    code = reader.sample(reader.handle, grid.ctypes.data_as(_Doubles), len(grid),
                         ids.ctypes.data_as(_Indices), count, scale, tracks,
                         result.ctypes.data_as(_Doubles), result.size)
    if code:
        raise ValueError(f"Invalid Rail forecast data or coverage (code {code})")
    return result


def refine_columns(times, states, centers, pairs, limit):
    """Score selected pairs without materialising one relative array per craft."""
    from the_orbit_game.maneuvers.native import enabled, library

    if len(times) < 2 or len(times) >= limit or not pairs:
        return None
    if not enabled():
        return refined_times(times, (states[:, i]-centers[:, j] for i, j in pairs), limit)
    grid, values, refs = (np.require(a, dtype=np.float64, requirements=["C", "A"])
                          for a in (times, states, centers))
    indices = np.require(pairs, dtype=np.int32, requirements=["C", "A"])
    if (grid.ndim != 1 or limit > 8192 or indices.shape != (len(pairs), 2)
            or any(a.ndim != 3 or a.shape[0] != len(grid) or a.shape[2] != 6 for a in (values, refs))):
        raise ValueError("Invalid refinement grid")
    result = np.empty(limit, dtype=np.float64)
    written = ct.c_size_t()
    code = library().the_orbit_game_fc_forecast_refine(
        grid.ctypes.data_as(_Doubles), len(grid), values.ctypes.data_as(_Doubles), values.shape[1],
        refs.ctypes.data_as(_Doubles), refs.shape[1], indices.ctypes.data_as(_Indices), len(pairs),
        result.ctypes.data_as(_Doubles), limit, ct.byref(written))
    if code:
        raise ValueError(f"Invalid trajectory refinement (code {code})")
    return result[:written.value].tolist() if written.value else None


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
    included = [(slots[bid], ref) for bid, ref in frames.items() if bid in slots]
    refs = list(dict.fromkeys(ref for _, ref in included))
    missing = [ref for ref in refs if ref not in slots]
    if not missing:
        return refine_columns(times, states, states, [(i, slots[ref]) for i, ref in included], limit)
    if (snapshot.get("rail") or {}).get("inertial_origin") is not None:
        raise ValueError("Translated Rail forecasts require their local reference columns")
    by_name = {body.get("body_id", f"rail_{i}"): i for i, body in enumerate(table.bodies)}
    columns = [by_name[ref] for ref in missing]
    centers = forecast_rows(table, times, columns, snapshot["units"].meters_per_unit)
    present = [ref for ref in refs if ref in slots]
    if present:
        centers = np.concatenate((centers, states[:, [slots[k] for k in present]]), axis=1)
    indices = {key: i for i, key in enumerate(missing+present)}
    return refine_columns(times, states, centers, [(i, indices[ref]) for i, ref in included], limit)
