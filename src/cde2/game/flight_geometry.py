"""Numeric adapters for the local game's synchronous Jolt query and port telemetry."""
from __future__ import annotations

import ctypes as ct

import numpy as np

from cde2.maneuvers.native import NativeContext, library
from .flight_attitude import axes


_Doubles = ct.POINTER(ct.c_double)
_Port = ct.c_double * 10
_PortState = ct.c_double * 14


def port_state(delta, a, pose_a, b, pose_b, speed):
    """Use the IAS15 differential directly, including the two rotating arms."""
    own = _Port(*a["position_m"], *pose_a.q, *pose_a.omega)
    other = _Port(*b["position_m"], *pose_b.q, *pose_b.omega)
    result = _PortState()
    NativeContext.check(library().cde2_fc_port_state((ct.c_double*6)(*delta), own, other,
                                                     speed, result, len(result)))
    return dict(gap_m=-result[2], closing_m_s=result[5], offset_m=result[:2], drift_m_s=result[3:5],
                angle_deg=result[6], roll_deg=result[7], align_direction=result[8:11],
                suggested_mm_s=result[11:14])


class SweepLayout:
    """Pin numeric columns for an immutable roster. Mutable output is call-local."""

    def __init__(self, indices, radii):
        self.count = len(indices)
        if (len(radii) != self.count or self.count > 65536
                or any(type(i) is not int or not 0 <= i < 2**31 for i in indices)):
            raise ValueError("Invalid sweep shape mapping")
        self.indices = (ct.c_int32*self.count)(*indices)
        self.radii = (ct.c_double*self.count)(*radii)
        self.fill = library().cde2_fc_sweep_rows

    def rows(self, before, after, ports, poses, start, end):
        before = np.require(before, dtype=np.float64, requirements=["C", "A"])
        after = np.require(after, dtype=np.float64, requirements=["C", "A"])
        if before.ndim != 2 or before.shape != after.shape or before.shape[1] not in (3, 6):
            raise ValueError("Invalid sweep endpoints")
        packed = None
        programmed = []
        if ports:
            packed = (ct.c_double*(17*len(ports)))()
            for j, (slot, key, center) in enumerate(ports):
                pose = poses[key]
                if pose.program is not None:
                    # The native constant-rate shortcut cannot span a timed
                    # multi-arc attitude. Add the arm to the relative row below.
                    programmed.append((slot, pose, center))
                    center = (0., 0., 0.)
                    packed[17*j:17*(j+1)] = (slot, *center, *pose.q, *pose.q, 0., 0., 0., 0., pose.rate)
                    continue
                packed[17*j:17*(j+1)] = (slot, *center, *pose.q, *pose.goal, *pose.omega, pose.remaining, pose.rate)
        result = np.empty((self.count, 7), dtype="<f8")
        NativeContext.check(self.fill(before.ctypes.data_as(_Doubles), after.ctypes.data_as(_Doubles),
            *before.shape, self.indices, self.radii, self.count, packed, len(ports), start, end,
            result.ctypes.data_as(_Doubles), result.size))
        for slot, pose, center in programmed:
            # The leading column is the Jolt sphere radius.
            result[slot, 1:4] += axes(pose.at(start)) @ center
            result[slot, 4:7] += axes(pose.at(end)) @ center
        return result
