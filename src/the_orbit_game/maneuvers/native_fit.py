"""Private finite-burn workspaces. Only the prediction owner runs IAS15."""
from __future__ import annotations

import ctypes as ct
from dataclasses import replace
from functools import lru_cache

import numpy as np
import rebound

from .model import Direction, ManeuverError, Segment
from .native import library


_DoublePtr = ct.POINTER(ct.c_double)
_Evaluate = ct.CFUNCTYPE(ct.c_int, _DoublePtr, _DoublePtr)
_PARAMETER_COUNT = 4+2*(6+5*6)


@lru_cache(maxsize=1)
def _api():
    lib = library()
    d, n = ct.c_double, ct.c_size_t
    lib.the_orbit_game_fc_burn_timing.argtypes = [d, d, d, d, _DoublePtr, n]
    lib.the_orbit_game_fc_burn_schedule.argtypes = [_DoublePtr, _DoublePtr, n, d, d, d, d, d, ct.c_int, _DoublePtr, n]
    lib.the_orbit_game_fc_burn_solve.argtypes = [_DoublePtr, n, d, ct.c_int, ct.c_int, _Evaluate, _DoublePtr, n]
    lib.the_orbit_game_fc_burn_solve_match.argtypes = [_DoublePtr, n, d, d, d, _Evaluate, _DoublePtr, n]
    lib.the_orbit_game_fc_burn_solve_variational.argtypes = [_DoublePtr, n, d, d, d, _Evaluate, _Evaluate, _DoublePtr, n]
    lib.the_orbit_game_fc_burn_parameters.argtypes = [_DoublePtr, _DoublePtr, d, d, d, d, d, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_schedule.argtypes = [_DoublePtr, n, _DoublePtr, n, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_solve.argtypes = [_DoublePtr, n, d, d, _Evaluate, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_solve_variational.argtypes = [_DoublePtr, n, d, d, _Evaluate, _Evaluate, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_parameters.argtypes = [_DoublePtr, n, _DoublePtr, n, d, d, d, d, d, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_parameters.restype = lib.the_orbit_game_fc_curve_solve_variational.restype = ct.c_int
    lib.the_orbit_game_fc_curve_schedule.restype = lib.the_orbit_game_fc_curve_solve.restype = ct.c_int
    sim = ct.POINTER(rebound.Simulation)
    lib.the_orbit_game_fc_burn_variation.argtypes = [sim, sim, _DoublePtr, n, _DoublePtr, n]
    lib.the_orbit_game_fc_curve_variation.argtypes = lib.the_orbit_game_fc_burn_variation.argtypes
    lib.the_orbit_game_fc_curve_variation.restype = ct.c_int
    lib.the_orbit_game_fc_variation_api.argtypes = [ct.c_void_p]
    lib.the_orbit_game_fc_variation_api.restype = lib.the_orbit_game_fc_burn_variation.restype = ct.c_int
    lib.the_orbit_game_fc_burn_parameters.restype = lib.the_orbit_game_fc_burn_solve_variational.restype = ct.c_int
    if lib.the_orbit_game_fc_variation_api(ct.cast(rebound.clibrebound.reb_integrator_ias15_reset, ct.c_void_p)):
        raise RuntimeError("Flight core refused mismatched REBOUND variation adapter")
    lib.the_orbit_game_fc_burn_timing.restype = lib.the_orbit_game_fc_burn_schedule.restype = lib.the_orbit_game_fc_burn_solve.restype = ct.c_int
    lib.the_orbit_game_fc_burn_solve_match.restype = ct.c_int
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
    status = _api().the_orbit_game_fc_burn_timing(mass, isp, thrust, dv, out, 2)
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

    def variation_parameters(self, x, epoch, arrival):
        """Return the smooth local schedule, without overwriting the working plan."""
        controls = np.require(x, dtype=np.float64, requirements=["C", "A"])
        if len(self.rows) != 2 or controls.size != 6:
            return None
        out = np.empty(_PARAMETER_COUNT)
        code = _api().the_orbit_game_fc_burn_parameters(self.nodes, controls.ctypes.data_as(_DoublePtr),
            self.mass, self.dry, self.thrust, epoch, arrival, out.ctypes.data_as(_DoublePtr), out.size)
        return None if code else out

    def build(self, limit, shift, nose=None):
        status = _api().the_orbit_game_fc_burn_schedule(self.nodes, self.values, len(self.rows), self.mass, self.dry,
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


def solve_curve(plan, total_s, thrust, epoch, limits, residual, *, jacobian=None, validate=None):
    """Keep the first ignition, final cutoff and total thrust time fixed."""
    first, last = plan.segments
    split = first.duration_s/(first.duration_s+last.duration_s)
    base = (ct.c_double*10)(first.start_s, last.end_s, total_s, total_s*split,
                            *first.direction.vector, *last.direction.vector)
    failure = None

    def build(rows):
        burns = []
        for i, node in enumerate(plan.segments):
            start, dt, *directions = rows[8*i:8*i+8]
            left, right = tuple(directions[:3]), tuple(directions[3:])
            steering = Direction("curve", vector=left, keys=((0., left), (dt, right)))
            burns.append(replace(node, start_s=start, duration_s=dt, direction=steering,
                                 thrust_curve=((0., thrust), (dt, thrust))))
        result = replace(plan, segments=tuple(burns))
        result.validate_times(epoch)
        if validate is not None:
            validate(result)
        return result

    @_Evaluate
    def evaluate(rows, output):
        nonlocal failure
        try:
            try:
                trial = build(rows)
            except ManeuverError:
                return 1
            value = residual(trial)
            if np.shape(value) != (6,):
                raise ValueError("Expected six components of terminal error")
            for j in range(6):
                output[j] = value[j]
            return 0
        except BaseException as exc:
            failure = exc
            return -1

    def derivative(parameters, output):
        nonlocal failure
        try:
            jac = jacobian(np.array(base), np.array(parameters[:9]))
            if jac is None:
                return 1
            if np.shape(jac) != (6, 9):
                raise ValueError("Expected a 6x9 terminal Jacobian")
            np.ctypeslib.as_array(output, shape=(6, 9))[:] = jac
            return 0
        except BaseException as exc:
            failure = exc
            return -1

    result = (ct.c_double*23)()
    if jacobian is None:
        status = _api().the_orbit_game_fc_curve_solve(base, len(base), *limits, evaluate, result, len(result))
    else:
        status = _api().the_orbit_game_fc_curve_solve_variational(base, len(base), *limits, _Evaluate(derivative),
                                                       evaluate, result, len(result))
    if failure is not None:
        raise failure
    if status:
        return None
    return build(result), np.array(result[16:22]), int(result[22])


def variation(flight, body, schedule, x, epoch, arrival):
    """One private IAS15 propagation of a craft and six control derivatives.

    Only the craft responds to these controls. The coasting reference has
    zero partials, so this is also the relative terminal-state Jacobian.
    """
    if schedule.plan.body_id != body:
        return None
    params = schedule.variation_parameters(x, epoch, arrival)
    if params is None:
        return None
    return _propagate(flight, body, epoch, params, 6, _api().the_orbit_game_fc_burn_variation)


def curve_variation(flight, body, base, controls, epoch, arrival, mass, thrust, isp):
    """Propagate the duration split, both centres and both bends together."""
    base, x = (np.require(v, dtype=np.float64, requirements=["A", "C"]) for v in (base, controls))
    params = np.empty(4+2*(9+8*9))
    if _api().the_orbit_game_fc_curve_parameters(base.ctypes.data_as(_DoublePtr), base.size,
            x.ctypes.data_as(_DoublePtr), x.size, epoch, arrival, mass, thrust, isp,
            params.ctypes.data_as(_DoublePtr), params.size):
        return None
    return _propagate(flight, body, epoch, params, 9, _api().the_orbit_game_fc_curve_variation)


def _propagate(flight, body, epoch, params, width, propagate):
    source = flight.sim
    if (not flight.native or not flight.native.rail_indices or not flight.native._rail_settings[0].hermite
            or flight.units.meters_per_unit != 1.
            or flight.relative_pair or flight.rigid_offsets_m or flight.grouping_policy != "single-v1"
            or flight._forces or flight.replacements or flight.native._callback_owner is not None
            or any(e.status in ("scheduled", "running") for e in flight.executions.values())
            or body not in flight.crafts or source.t > epoch):
        return None
    scratch = rebound.Simulation()
    scratch.G = 0.
    scratch.gravity = "none"
    scratch.integrator = "ias15"
    scratch.t, scratch.dt = source.t, source.dt
    scratch.ri_ias15.adaptive_mode = source.ri_ias15.adaptive_mode
    scratch.ri_ias15.epsilon = source.ri_ias15.epsilon
    scratch.ri_ias15.min_dt = source.ri_ias15.min_dt
    p = source.particles[flight.body_indices[body]]
    scratch.add(x=p.x, y=p.y, z=p.z, vx=p.vx, vy=p.vy, vz=p.vz)
    for _ in range(width):
        scratch.add_variation(order=1, testparticle=0)
    output = np.empty(6*(1+width))
    status = propagate(ct.byref(source), ct.byref(scratch),
        params.ctypes.data_as(_DoublePtr), params.size, output.ctypes.data_as(_DoublePtr), output.size)
    if status == 26:  # 20 + REB_STATUS_SIGINT, never retry a cancelled propagation.
        raise InterruptedError("Interrupted IAS15 variation")
    scratch.process_messages()
    if status:
        return None
    return output[:6], output[6:].reshape(6, width)


def solve(seed, build, residual, scale, timing, match_velocity, continuation=None, jacobian=None):
    """Native control loop, with a synchronous call per candidate to the owner.

    A rejected schedule can retry a one-sided difference. Any exception from
    propagation, including job cancellation, must terminate the loop instead.
    """
    x = np.require(seed, dtype=np.float64, requirements=["C", "A"]).ravel()
    if jacobian is not None and continuation is None:
        raise ValueError("A variational fit requires terminal tolerances")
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

    def derivative(parameters, output):
        nonlocal failure
        try:
            jac = jacobian(np.array(parameters[:width]))
            if jac is None:
                return 1
            if np.shape(jac) != (6, 6):
                raise ValueError("Expected a 6x6 terminal Jacobian")
            np.ctypeslib.as_array(output, shape=(6, 6))[:] = jac
            return 0
        except BaseException as exc:
            failure = exc
            return -1

    args = x.ctypes.data_as(_DoublePtr), width, scale
    outputs = evaluate, result.ctypes.data_as(_DoublePtr), result.size
    if continuation is None:
        status = _api().the_orbit_game_fc_burn_solve(*args, timing, match_velocity, *outputs)
    else:
        if timing or not match_velocity or width != 6:
            raise ValueError("Continuation requires a two-burn velocity match")
        position, speed = continuation
        if jacobian is None:
            status = _api().the_orbit_game_fc_burn_solve_match(*args, position, speed, *outputs)
        else:
            status = _api().the_orbit_game_fc_burn_solve_variational(*args, position, speed, _Evaluate(derivative), *outputs)
    if failure is not None:
        raise failure
    if status:
        raise ManeuverError("prediction_failed", "拟合未得到有效数值解")
    return build(result[:width]), result[width:width+6], result[width+6:width+12], int(result[-1])
