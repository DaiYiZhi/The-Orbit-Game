"""Borrow relative SI cubic controls for synchronous, read-only Flight review."""
from __future__ import annotations

import ctypes as ct
from functools import lru_cache

import numpy as np


_Doubles = ct.POINTER(ct.c_double)
_BATCH = 64


@lru_cache(maxsize=1)
def _kernel():
    from the_orbit_game.maneuvers.native import library

    lib = library()
    lib.the_orbit_game_fc_review_curves.argtypes = [_Doubles, ct.POINTER(ct.c_int32), ct.c_size_t,
        _Doubles, _Doubles, ct.c_size_t, _Doubles, ct.c_size_t, _Doubles, ct.c_size_t]
    lib.the_orbit_game_fc_review_curves.restype = ct.c_int
    prefix = [_Doubles, _Doubles, ct.c_size_t, ct.c_double, ct.c_double]
    lib.the_orbit_game_fc_review_closest.argtypes = [*prefix, _Doubles, _Doubles]
    lib.the_orbit_game_fc_review_closest.restype = ct.c_int
    lib.the_orbit_game_fc_review_chords.argtypes = [*prefix, ct.POINTER(ct.c_uint64), _Doubles,
                                        ct.c_size_t, ct.POINTER(ct.c_size_t)]
    lib.the_orbit_game_fc_review_chords.restype = ct.c_int
    return lib


class ReviewGrid:
    """Resolve coincident samples and event sides just once for all tracks."""
    def __init__(self, preview):
        self.preview = preview
        self.events = preview.get("trajectory_events", [])
        self.rows = len(preview["times_s"])
        indices = {t: i for i, t in enumerate(preview["times_s"])}
        indices.update((event["time_s"], -1-i) for i, event in enumerate(self.events))
        if not 2 <= len(indices) <= 262145:
            raise ValueError("预测覆盖不足")
        times = sorted(indices)
        self.times = np.asarray(times, dtype=np.float64)
        self._indices = np.fromiter(map(indices.__getitem__, times), dtype=np.int32, count=len(times))
        self._times_ptr = self.times.ctypes.data_as(_Doubles)
        self._map_ptr = self._indices.ctypes.data_as(ct.POINTER(ct.c_int32))

    def curves(self, key):
        positions = np.require(self.preview["tracks_m"][key], dtype=np.float64, requirements=["C", "A"])
        velocities = np.require(self.preview["velocities_m_s"][key], dtype=np.float64, requirements=["C", "A"])
        if positions.shape != (self.rows, 3) or velocities.shape != positions.shape:
            raise ValueError("接触审核位置或速度维数无效")
        events = None
        if self.events:
            sides = np.asarray([(e["left"][key], e["right"][key]) for e in self.events], dtype=np.float64)
            if sides.shape != (len(self.events), 2, 2, 3):
                raise ValueError("接触审核事件状态无效")
            events = sides.ctypes.data_as(_Doubles)
        result = np.empty((len(self.times)-1, 4, 3), dtype=np.float64)
        code = _kernel().the_orbit_game_fc_review_curves(self._times_ptr, self._map_ptr, len(result),
            positions.ctypes.data_as(_Doubles), velocities.ctypes.data_as(_Doubles), self.rows,
            events, len(self.events), result.ctypes.data_as(_Doubles), result.size)
        if code:
            raise ValueError("接触审核轨迹无效")
        return result


def _inputs(curves, times):
    data = np.require(curves, dtype=np.float64, requirements=["C", "A"])
    grid = np.require(times, dtype=np.float64, requirements=["C", "A"])
    if (grid.ndim != 1 or not 2 <= grid.size <= 262145 or data.shape != (grid.size-1, 4, 3)):
        raise ValueError("接触审核轨迹维数无效")
    # data_as keeps the underlying arrays alive across GIL release and yields.
    return data.ctypes.data_as(_Doubles), grid.ctypes.data_as(_Doubles), grid.size-1


def closest(curves, times, start, stop):
    """Minimum distance and its epoch within the requested closed interval."""
    distance, when = ct.c_double(), ct.c_double()
    code = _kernel().the_orbit_game_fc_review_closest(*_inputs(curves, times), start, stop,
                                            ct.byref(distance), ct.byref(when))
    if code:
        raise ValueError("未覆盖相遇区间" if code == 13 else "接触审核状态无效")
    return distance.value, when.value


def chords(curves, times, radius, until=None):
    """Yield bounded chronological chord batches, stopping on the caller's first Jolt hit."""
    data, grid, count = _inputs(curves, times)
    if until is None:
        until = grid[count]
    cursor, written = ct.c_uint64(), ct.c_size_t()
    query = _kernel().the_orbit_game_fc_review_chords
    while True:
        output = np.empty((_BATCH, 8), dtype=np.float64)
        code = query(data, grid, count, radius, until, ct.byref(cursor),
                     output.ctypes.data_as(_Doubles), _BATCH, ct.byref(written))
        if code:
            raise ValueError("接触审核状态无效")
        yield from output[:written.value]
        if written.value < _BATCH:
            return
