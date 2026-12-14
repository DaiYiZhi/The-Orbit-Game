"""Borrowed FP64 views for local ship calculations in the installed flight_core."""
from __future__ import annotations

import ctypes as ct
from functools import lru_cache
import math

import numpy as np

from the_orbit_game.maneuvers.native import library, NativeContext


_D = ct.c_double
_Vec = _D*3
_Quat = _D*4
_N = ct.c_size_t
_P = ct.POINTER(_D)


class Stage(ct.Structure):
    _fields_ = [("base", _D), ("limit", _D), ("initial", _D), ("center", _Vec),
                ("inertia", _D*6), ("tank", _Vec), ("specific", _Vec)]


class Control(ct.Structure):
    _fields_ = [("torque", _Vec), ("rate", _Vec)]

    @classmethod
    def from_hardware(cls, hardware):
        if hardware["max_torque_nm"]:
            return cls(_Vec(*hardware["max_torque_nm"]), _Vec(*map(math.radians, hardware["max_rate_deg_s"])))


class Mass(ct.Structure):
    _fields_ = [("stages", ct.POINTER(Stage)), ("count", _N), ("dry", _D)]

    @classmethod
    def pack(cls, profile):
        stages = (Stage*len(profile.stages))()
        for i, s in enumerate(profile.stages):
            stages[i] = Stage(s.fuel, profile.limits[i], s.tank.initial, _Vec(*s.center),
                              (_D*6)(*s.inertia), _Vec(*s.tank.center), _Vec(*s.tank.inertia))
        return cls(stages, len(stages), profile.dry)

    def sample(self, fuel, control=None, *, tanks=False):
        output = (_D*13)()
        amounts = (_D*self.count)() if tanks else None
        if core().the_orbit_game_fc_ship_sample(self, fuel, control, output, 13, amounts, self.count if tanks else 0):
            raise ValueError("Invalid ship mass properties or actuator limits")
        return output, amounts

    def center(self, fuel):
        output = _Vec()
        if core().the_orbit_game_fc_ship_sample(self, fuel, None, output, 3, None, 0):
            raise ValueError("Invalid ship balance")
        return tuple(output)

    def centers(self, fuels):
        n = len(fuels)
        amounts = np.fromiter(fuels, dtype=np.float64, count=n)
        out = np.empty((n, 3), dtype=np.float64)
        NativeContext.check(core().the_orbit_game_fc_ship_centers(self, amounts.ctypes.data_as(_P), n,
                                                        out.ctypes.data_as(_P), out.size))
        return out.tolist()

    def turn(self, control, fuel, axis=None, angle=0., speed=0.):
        output = (_D*5)()
        direction = _Vec(*axis) if axis is not None else None
        if core().the_orbit_game_fc_ship_turn(self, fuel, control, direction, angle, speed, output, 5):
            raise ValueError("Invalid ship turn or actuator limits")
        return output


class Arc(ct.Structure):
    _fields_ = [("start", _D), ("end", _D), ("q", _Quat), ("axis", _Vec),
                ("speed", _D), ("acceleration", _D)]

    @classmethod
    def from_arc(cls, a):
        return cls(a.start, a.end, _Quat(*a.q), _Vec(*a.axis), a.speed, a.acceleration)

    @classmethod
    def pack(cls, arcs):
        return (cls*len(arcs))(*(cls.from_arc(a) for a in arcs))

    def sample(self, time):
        result = (_D*7)()
        NativeContext.check(core().the_orbit_game_fc_ship_arc(self, time, result, 7))
        values = np.ctypeslib.as_array(result)
        return values[:4], values[4:]


class Mount(ct.Structure):
    _fields_ = [("mass", ct.POINTER(Mass)), ("plan", ct.c_void_p), ("pending", ct.c_void_p),
                ("epoch", _D), ("replacement", _D), ("fuel", _D), ("slot", _N),
                ("arm", _Vec), ("q", _Quat), ("end_q", _Quat), ("arcs", ct.POINTER(Arc)),
                ("count", _N), ("elapsed", _D), ("spacing", _D)]


@lru_cache(maxsize=1)
def core():
    lib = library()
    if tuple(map(ct.sizeof, (Stage, Mass, Control, Arc, Mount))) != (144, 24, 48, 88, 176):
        raise RuntimeError("Flight core ship buffer ABI mismatch")
    mass, control, mount = ct.POINTER(Mass), ct.POINTER(Control), ct.POINTER(Mount)
    for name, signature in (
        ("sample", [mass, _D, control, _P, _N, _P, _N]),
        ("centers", [mass, _P, _N, _P, _N]),
        ("turn", [mass, _D, control, _P, _D, _D, _P, _N]),
        ("arc", [ct.POINTER(Arc), _D, _P, _N]),
        ("sweep", [mount, _N, _D, _D, _D, _P, _N]),
        ("edges", [mount, _N, _D, _D, _D, _P, _N, ct.POINTER(_N)]),
    ):
        func = getattr(lib, "the_orbit_game_fc_ship_"+name)
        func.restype, func.argtypes = ct.c_int, signature
    return lib
