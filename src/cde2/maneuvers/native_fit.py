"""Private finite-burn workspaces. Only the prediction owner runs IAS15."""
from __future__ import annotations

import ctypes as ct
from dataclasses import replace
from functools import lru_cache

import numpy as np

from .model import Direction, ManeuverError, Segment
from .native import library


_DoublePtr = ct.POINTER(ct.c_double)
_Evaluate = ct.CFUNCTYPE(ct.c_int, _DoublePtr, _DoublePtr)


@lru_cache(maxsize=1)
def _api():
    lib = library()
    d, n = ct.c_double, ct.c_size_t
    lib.cde2_fc_burn_timing.argtypes = [d, d, d, d, _DoublePtr, n]
    lib.cde2_fc_burn_schedule.argtypes = [_DoublePtr, _DoublePtr, n, d, d, d, d, d, ct.c_int, _DoublePtr, n]
    lib.cde2_fc_burn_solve.argtypes = [_DoublePtr, n, d, ct.c_int, ct.c_int, _Evaluate, _DoublePtr, n]
    lib.cde2_fc_burn_timing.restype = lib.cde2_fc_burn_schedule.restype = lib.cde2_fc_burn_solve.restype = ct.c_int
    return lib


def _reject(status):
    if status == 2:
        raise ManeuverError("insufficient_fuel", "持续燃烧需要的燃料超过余量")
    if status == 3:
        raise ManeuverError("time_coverage", "燃烧时间不足，请提早点火、增大推力或延后到达")
    if status == 4:
        raise ManeuverError("undefined_direction", "Direction or orbital reference axes are undefined")
    raise ManeuverError("invalid_plan", "请设置非零 Δv 和有效推力")


def timing(mass, isp, thrust, dv):
    out = (ct.c_double*2)()
    status = _api().cde2_fc_burn_timing(mass, isp, thrust, dv, out, 2)
    if status:
        _reject(status)
    return out[0], out[1]


class BurnSchedule:
    """Reuse the numeric node table and staging arrays for an entire fit."""

    def __init__(self, plan, mass, dry, thrust):
        self.plan, self.mass, self.dry, self.thrust = plan, mass, dry, thrust
        count = len(plan.segments)
        nodes = np.array([(s.start_s, s.isp_s) for s in plan.segments], dtype=np.float64)
        self.nodes = nodes.ctypes.data_as(_DoublePtr)
        self.vectors = np.empty((count, 3))
        self.values = self.vectors.ctypes.data_as(_DoublePtr)
        self.rows = np.empty((count, 5))
        self.output = self.rows.ctypes.data_as(_DoublePtr)

    def build(self, limit, shift, nose=None):
        status = _api().cde2_fc_burn_schedule(self.nodes, self.values, len(self.rows), self.mass, self.dry,
                                               self.thrust, limit, shift, nose is not None,
                                               self.output, self.rows.size)
        if status:
            _reject(status)
        # Detach all values from the reusable numeric workspace before the
        # caller can retain the plan or evaluate a different candidate.
        burns = []
        for node, (start, duration, x, y, z) in zip(self.plan.segments, self.rows.tolist(), strict=True):
            direction = nose(start, duration) if nose else Direction("vector", vector=(x, y, z))
            burns.append(Segment(node.id, "burn", start, duration, node.isp_s, direction,
                                 ((0., self.thrust), (duration, self.thrust))))
        result = replace(self.plan, segments=tuple(burns))
        result.validate_times(0.)
        return result


def solve(seed, build, residual, scale, timing, match_velocity):
    """Native control loop, with a synchronous call per candidate to the owner.

    A rejected schedule can retry a one-sided difference. Any exception from
    propagation, including job cancellation, must terminate the loop instead.
    """
    x = np.require(seed, dtype=np.float64, requirements=["C", "A"]).ravel()
    if timing:
        x = np.append(x, 0.)
    width = x.size
    result = np.empty(width+13)
    failure = None
    first = True

    @_Evaluate
    def evaluate(parameters, output):
        nonlocal failure, first
        try:
            # The native parameter pointer is borrowed only during this call.
            try:
                candidate = build(np.array(parameters[:width]))
            except ManeuverError:
                if first:
                    raise
                return 1
            first = False
            value = residual(candidate)
            if np.shape(value) != (6,):
                raise ValueError("Expected six components of terminal error")
            for i in range(6):
                output[i] = value[i]
            return 0
        except BaseException as exc:
            # ctypes otherwise swallows callback exceptions. Re-raise on the
            # Python side immediately after the native stack has unwound.
            failure = exc
            return -1

    status = _api().cde2_fc_burn_solve(x.ctypes.data_as(_DoublePtr), width, scale, timing,
                                       match_velocity, evaluate, result.ctypes.data_as(_DoublePtr), result.size)
    if failure is not None:
        raise failure
    if status:
        raise ManeuverError("prediction_failed", "拟合未得到有效数值解")
    return build(result[:width]), result[width:width+6], result[width+6:width+12], int(result[-1])
