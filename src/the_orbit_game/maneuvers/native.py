"""Versioned C++ numeric adapter for the REBOUND library already in this process.

Installed payloads load the adjacent library. Managed diagnostics/tests may set
THE_ORBIT_GAME_FLIGHT_CORE to the exact build artifact. There is no search for an arbitrary
old installation and no second dynamically linked REBOUND implementation.
"""
from __future__ import annotations

import ctypes as ct
from functools import lru_cache
import math
from numbers import Real
import os
from pathlib import Path
import weakref

import rebound


from .plan_buffers import DirectionKey, SegmentInput, ThrustKey, plan_buffers


class SessionEntry(ct.Structure):
    _fields_ = ([("plan", ct.c_void_p), ("pending", ct.c_void_p)]
                + [(name, ct.c_double) for name in ("epoch", "replacement", "balance")]
                + [(name, ct.c_int32) for name in ("particle", "status", "cursor", "burn")])


class SessionChange(ct.Structure):
    _fields_ = ([("time", ct.c_double), ("balance", ct.c_double)]
                + [(name, ct.c_int32) for name in ("slot", "status", "burn", "replaced", "error", "cursor")])


class SessionNode(ct.Structure):
    _fields_ = ([("time", ct.c_double), ("state", ct.c_double*6), ("relative", ct.c_double*6),
                 ("direction", ct.c_double*3)]
                + [(name, ct.c_int32) for name in ("slot", "segment", "replaced")])


class SessionBatch(ct.Structure):
    _fields_ = [("version", ct.c_uint32), ("size", ct.c_uint32), ("next", ct.c_double),
                ("changes", ct.POINTER(SessionChange)), ("change_count", ct.c_size_t),
                ("nodes", ct.POINTER(SessionNode)), ("node_count", ct.c_size_t),
                ("event", ct.c_int32), ("force_changed", ct.c_int32)]


class BurnInput(ct.Structure):
    _fields_ = [("plan", ct.c_void_p), ("particle", ct.c_int32), ("segment", ct.c_int32),
                ("start", ct.c_double), ("meters", ct.c_double)]


class DisplayBody(ct.Structure):
    _fields_ = [("sorted_row", ct.c_size_t), ("gravity_row", ct.c_size_t),
                ("id_group", ct.c_int32), ("mass", ct.c_double), ("prefix", ct.c_char_p)]


class DisplayThrust(ct.Structure):
    _fields_ = [("acceleration", ct.c_double * 3), ("json_fields", ct.c_char_p)]


class DisplayJson(ct.Structure):
    _fields_ = [("data", ct.c_void_p), ("size", ct.c_size_t), ("owner", ct.c_void_p)]


def error_message(code):
    return {5: "Non-finite Rail state or thrust acceleration", 6: "Direction or orbital reference axes are undefined",
            7: "Opposite direction keys require an intermediate key", 8: "Reference body is unavailable",
            9: "Non-finite state during thrust integration", 10: "REBOUND checkpoint could not be restored",
            12: "Accepted-step trajectory exceeds its bounded workspace",
            13: "Requested time is outside sealed trajectory coverage"}.get(
                code, f"Native propagation failed (code {code})")


def enabled():
    backend = os.environ.get("THE_ORBIT_GAME_FLIGHT_BACKEND", "native")
    if backend not in {"native", "python"}:
        raise ValueError("THE_ORBIT_GAME_FLIGHT_BACKEND must be native or python")
    return backend == "native"


@lru_cache(maxsize=1)
def library():
    path = Path(os.environ.get("THE_ORBIT_GAME_FLIGHT_CORE") or Path(__file__).with_name("libthe_orbit_game_flight_core.so"))
    lib = ct.CDLL(str(path.resolve(strict=True)))
    signatures = {
        "abi": (ct.c_uint32, []),
        "rebound_version": (ct.c_char_p, []),
        "rebound_header": (ct.c_char_p, []),
        "layout": (ct.c_size_t, [ct.POINTER(ct.c_size_t), ct.c_size_t]),
        "attach": (ct.c_int, [ct.POINTER(rebound.Simulation)]),
        "detach": (ct.c_int, [ct.POINTER(rebound.Simulation)]),
        "states": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_int32), ct.c_size_t,
                              ct.POINTER(ct.c_double), ct.c_size_t]),
        "contexts": (ct.c_uint64, []),
        "calls": (ct.c_uint64, [ct.POINTER(rebound.Simulation)]),
        "diagnostics_api": (ct.c_int, [ct.POINTER(ct.c_void_p), ct.c_size_t]),
        "trajectory_api": (ct.c_int, [ct.POINTER(ct.c_void_p), ct.c_size_t]),
        "trajectory_advance": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_double]),
        "trajectory_info": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_uint64), ct.c_size_t]),
        "trajectory_retain": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_void_p), ct.POINTER(ct.c_size_t)]),
        "trajectory_free": (None, [ct.c_void_p]),
        "trajectory_handles": (ct.c_uint64, []),
        "trajectory_read": (ct.c_int, [ct.c_void_p, ct.POINTER(ct.c_double), ct.c_size_t,
                             ct.POINTER(ct.c_int32), ct.c_size_t, ct.c_double, ct.POINTER(ct.c_double),
                             ct.c_size_t, ct.POINTER(ct.c_uint8)]),
        "trajectory_intervals": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_double), ct.c_size_t]),
        "trajectory_kinds": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_double), ct.c_size_t,
                             ct.POINTER(ct.c_uint8), ct.c_size_t]),
        "trajectory_sample": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_double), ct.c_size_t,
                             ct.POINTER(ct.c_int32), ct.c_size_t, ct.c_double, ct.POINTER(ct.c_double), ct.c_size_t]),
        "diagnostics": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int]),
        "force_specialization": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int]),
        "force_lanes": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_size_t]),
        "force_metrics": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_uint64), ct.c_size_t]),
        "metrics": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_uint64), ct.c_size_t]),
        "rail": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int, ct.c_size_t, ct.c_size_t,
                            ct.c_size_t, ct.c_double, ct.c_double, ct.c_double,
                            ct.POINTER(ct.c_int32), ct.POINTER(ct.c_double), ct.c_size_t]),
        "rail_sample": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_double,
                                   ct.POINTER(ct.c_double), ct.c_size_t]),
        "rail_v2": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int, ct.c_size_t, ct.c_size_t,
                               ct.c_size_t, ct.c_double, ct.c_double, ct.c_double,
                               ct.POINTER(ct.c_int32), ct.POINTER(ct.c_double), ct.c_size_t,
                               ct.c_double, ct.c_double]),
        "rail_selected": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_double, ct.c_size_t,
                                    ct.POINTER(ct.c_double), ct.c_size_t]),
        "relative_pair": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int32, ct.c_int32]),
        "bind": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_void_p]),
        "error": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_int]),
        "rebound_api": (ct.c_int, [ct.POINTER(ct.c_void_p), ct.c_size_t]),
        "plan_create": (ct.c_int, [ct.POINTER(SegmentInput), ct.c_size_t, ct.POINTER(ThrustKey), ct.c_size_t,
                                   ct.POINTER(DirectionKey), ct.c_size_t, ct.c_double, ct.c_double, ct.POINTER(ct.c_void_p)]),
        "plan_free": (None, [ct.c_void_p]),
        "plan_fuel": (ct.c_double, [ct.c_void_p, ct.c_double]),
        "plan_next": (ct.c_double, [ct.c_void_p, ct.c_double, ct.c_double, ct.c_double]),
        "plan_active": (ct.c_int, [ct.c_void_p, ct.c_double]),
        "plan_fuel_at": (ct.c_double, [ct.c_void_p, ct.c_double, ct.c_double, ct.c_int]),
        "plan_active_at": (ct.c_int, [ct.c_void_p, ct.c_double, ct.c_double]),
        "plan_due": (ct.c_int, [ct.c_void_p, ct.c_double, ct.c_double, ct.POINTER(ct.c_int32), ct.c_size_t]),
        "burns": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(BurnInput), ct.c_size_t]),
        "kick": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_void_p, ct.c_int32, ct.c_int32, ct.c_double]),
        "advance": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.c_double]),
        "group_api": (ct.c_int, [ct.c_void_p]),
        "group_mirror": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.POINTER(rebound.Simulation)),
            ct.c_size_t, ct.POINTER(ct.c_int32), ct.c_size_t, ct.c_int, ct.POINTER(ct.c_uint8)]),
        "group_advance": (ct.c_int, [ct.POINTER(ct.POINTER(rebound.Simulation)), ct.c_size_t,
                                   ct.c_double, ct.c_int, ct.c_size_t, ct.POINTER(ct.c_int32)]),
        "error_particle": (ct.c_int32, [ct.POINTER(rebound.Simulation)]),
        "sample": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_int32), ct.c_size_t,
                              ct.c_double, ct.POINTER(ct.c_double), ct.c_size_t]),
        "batch": (ct.c_int, [ct.POINTER(rebound.Simulation), ct.POINTER(ct.c_double), ct.c_size_t,
                             ct.POINTER(ct.c_int32), ct.c_size_t, ct.c_double,
                             ct.POINTER(ct.c_double), ct.c_size_t, ct.POINTER(ct.c_size_t)]),
        "display": (ct.c_int, [ct.POINTER(ct.c_double), ct.POINTER(ct.c_int32), ct.c_size_t,
                               ct.c_double, ct.c_double, ct.c_int32, ct.c_uint,
                               ct.POINTER(ct.c_double), ct.c_size_t]),
        "display_json": (ct.c_int, [ct.POINTER(DisplayBody), ct.POINTER(ct.c_double), ct.c_size_t,
                                    ct.c_double, ct.POINTER(DisplayThrust), ct.c_char_p,
                                    ct.POINTER(DisplayJson)]),
        "display_json_free": (None, [ct.c_void_p]),
    }
    sim = ct.POINTER(rebound.Simulation)
    doubles = ct.POINTER(ct.c_double)
    signatures.update(
        window_row=(ct.c_int, [doubles, ct.c_size_t, doubles, doubles, doubles, doubles,
                               ct.c_size_t, ct.POINTER(ct.c_int32)]),
        window_one_rev=(ct.c_int, [doubles, ct.c_size_t, doubles, doubles, doubles, ct.c_size_t,
                                   ct.POINTER(ct.c_int32), ct.c_size_t]),
        min_periapsis=(ct.c_int, [doubles, ct.c_size_t, ct.c_double, ct.c_double, doubles]),
        forecast_open=(ct.c_int, [ct.c_int, ct.c_size_t, ct.c_size_t, ct.c_size_t, ct.c_double, ct.c_int,
                                  ct.c_double, ct.c_double, ct.POINTER(ct.c_void_p)]),
        forecast_free=(None, [ct.c_void_p]),
        forecast_rail=(ct.c_int, [ct.c_void_p, doubles, ct.c_size_t, ct.POINTER(ct.c_int32),
                                  ct.c_size_t, ct.c_double, ct.c_int, doubles, ct.c_size_t]),
        forecast_refine=(ct.c_int, [doubles, ct.c_size_t, doubles, ct.c_size_t, doubles, ct.c_size_t,
                                    ct.POINTER(ct.c_int32), ct.c_size_t, doubles, ct.c_size_t, ct.POINTER(ct.c_size_t)]),
        sweep_candidates=(ct.c_int, [doubles, ct.c_size_t, ct.c_size_t, doubles, ct.POINTER(ct.c_uint32),
                                     ct.POINTER(ct.c_uint8), ct.c_size_t]),
        sweep_batch=(ct.c_int, [doubles, ct.c_size_t, ct.c_size_t, ct.POINTER(ct.c_int32), doubles,
            ct.c_size_t, doubles, ct.c_size_t, doubles, ct.POINTER(ct.c_int32), ct.c_size_t,
            ct.POINTER(ct.c_int32), doubles, ct.c_size_t, doubles, ct.c_size_t]),
        flight_coast=(ct.c_int, [sim, ct.c_double, ct.c_double, ct.c_double, ct.c_int32, ct.c_double,
            ct.POINTER(ct.c_int32), ct.c_size_t, doubles, ct.POINTER(ct.c_uint32), ct.POINTER(ct.c_size_t),
            doubles, ct.c_size_t]),
        sweep_rows=(ct.c_int, [doubles, doubles, ct.c_size_t, ct.c_size_t, ct.POINTER(ct.c_int32),
                               doubles, ct.c_size_t, doubles, ct.c_size_t, ct.c_double, ct.c_double, doubles, ct.c_size_t]),
        port_state=(ct.c_int, [doubles, doubles, doubles, ct.c_double, doubles, ct.c_size_t]),
        sample_thrust=(ct.c_int, [sim, ct.POINTER(BurnInput), ct.c_size_t, doubles, ct.c_size_t,
                                  ct.c_double, ct.c_double, doubles, ct.c_size_t]),
        trajectory_fill=(ct.c_int, [sim, ct.c_void_p, doubles, ct.c_size_t, ct.POINTER(ct.c_int32),
            ct.c_size_t, ct.c_double, doubles, ct.c_size_t, ct.POINTER(ct.c_uint8), ct.c_size_t, ct.c_int]),
        review_candidates=(ct.c_int, [ct.c_size_t, ct.c_size_t, ct.c_size_t,
            ct.POINTER(doubles), ct.POINTER(doubles), doubles, doubles, ct.POINTER(ct.c_uint8), ct.c_size_t]),
        lambert_row=(ct.c_int, [ct.POINTER(ct.c_double), ct.c_size_t, ct.c_double, ct.c_double, ct.c_double,
            ct.POINTER(ct.c_double), ct.POINTER(ct.c_double), ct.c_size_t, ct.POINTER(ct.c_int32)]),
        plan_frame=(ct.c_int, [ct.c_void_p, ct.c_double, ct.POINTER(ct.c_double)]),
        session_bind=(ct.c_int, [sim, ct.c_void_p, ct.c_double, ct.POINTER(SessionEntry),
                                  ct.c_size_t, ct.c_size_t, ct.c_int]),
        session_step=(ct.c_int, [sim, ct.c_double, ct.c_int, ct.POINTER(ct.c_int32), ct.c_size_t,
                                  ct.POINTER(ct.c_double), ct.c_size_t, ct.POINTER(SessionBatch)]),
        session_balances=(ct.c_int, [sim, doubles, ct.c_size_t]),
        session_abort=(ct.c_int, [sim, ct.c_int32, ct.c_int32, ct.POINTER(SessionBatch)]))
    signatures["stage"] = (ct.c_int, [sim])
    signatures["session_coast"] = (ct.c_int, [sim, ct.POINTER(ct.c_double), ct.c_size_t,
        ct.POINTER(ct.c_double), ct.c_size_t, ct.POINTER(ct.c_int32), ct.c_size_t,
        ct.POINTER(ct.c_double), ct.c_size_t, ct.POINTER(ct.c_uint8), ct.POINTER(ct.c_size_t)])
    signatures["finish_stage"] = (ct.c_int, [sim, ct.c_int])
    signatures["rail_inertial_v2"] = (ct.c_int, [*signatures["rail_v2"][1], ct.c_int32])
    frame_args = [ct.c_double, ct.POINTER(ct.c_double)]
    signatures["rail_frame_v2"] = (ct.c_int, [*signatures["rail_v2"][1], *frame_args])
    signatures["rebase"] = (ct.c_int, [ct.POINTER(rebound.Simulation), *frame_args])
    signatures["trajectory_pair_frame"] = signatures["trajectory_sample"]
    signatures["trajectory_read_parallel"] = (ct.c_int, [*signatures["trajectory_read"][1], ct.c_size_t])
    for name, (result, arguments) in signatures.items():
        function = getattr(lib, "the_orbit_game_fc_"+name)
        function.restype, function.argtypes = result, arguments
    version = ct.c_char_p.in_dll(rebound.clibrebound, "reb_version_str").value
    if lib.the_orbit_game_fc_abi() != 1 or lib.the_orbit_game_fc_rebound_version() != version:
        raise RuntimeError("Flight core / loaded REBOUND version mismatch; rebuild the runtime")
    expected = [ct.sizeof(rebound.Simulation), ct.sizeof(rebound.Particle)]
    expected.extend(getattr(rebound.Simulation, field).offset for field in (
        "t", "G", "N", "_particles", "_gravity", "_additional_forces", "_extras_cleanup", "extras",
        "force_is_velocity_dependent"))
    expected.extend(getattr(rebound.Particle, field).offset for field in ("x", "vx", "ax", "m"))
    actual = (ct.c_size_t*len(expected))()
    count = lib.the_orbit_game_fc_layout(actual, len(actual))
    if count != len(expected) or list(actual) != expected:
        raise RuntimeError("Flight core / loaded REBOUND structure ABI mismatch; rebuild the runtime")
    if (ct.sizeof(SegmentInput), ct.sizeof(ThrustKey), ct.sizeof(DirectionKey), ct.sizeof(BurnInput)) != (112, 16, 32, 32):
        raise RuntimeError("Flight core plan buffer ABI mismatch")
    required = ("reb_simulation_create", "reb_simulation_copy_with_messages", "reb_simulation_free",
                "reb_simulation_integrate", "reb_orbit_from_particle_err")
    checkpoint = ("reb_simulation_save_to_stream", "reb_simulation_output_free_stream",
                  "reb_simulation_free_pointers", "reb_simulation_init", "reb_input_fields")
    names = required + checkpoint if all(hasattr(rebound.clibrebound, n) for n in checkpoint) else required
    symbols = (ct.c_void_p*len(names))(*(ct.cast(getattr(rebound.clibrebound, n), ct.c_void_p).value for n in names))
    registration = lib.the_orbit_game_fc_rebound_api(symbols, len(names))
    if registration == 1 and len(names) > len(required):
        registration = lib.the_orbit_game_fc_rebound_api(symbols, len(required))
    if registration:
        raise RuntimeError("Flight core refused a second REBOUND library")
    try:
        diagnostic_symbols = (ct.c_void_p*2)(*(ct.cast(getattr(rebound.clibrebound, name), ct.c_void_p).value
            for name in ("reb_simulation_diagnostics_begin", "reb_simulation_diagnostics_end")))
    except AttributeError as exc:
        raise RuntimeError("Vendored REBOUND diagnostics missing; rebuild/install the matching vendored package") from exc
    if lib.the_orbit_game_fc_diagnostics_api(diagnostic_symbols, len(diagnostic_symbols)):
        raise RuntimeError("Flight core refused mismatched REBOUND diagnostics")
    trajectory_symbols = (ct.c_void_p*3)(*(ct.cast(getattr(rebound.clibrebound, name), ct.c_void_p).value
        for name in ("reb_simulation_trajectory_begin", "reb_simulation_trajectory_end", "reb_integrator_ias15_alloc")))
    if lib.the_orbit_game_fc_trajectory_api(trajectory_symbols, len(trajectory_symbols)):
        raise RuntimeError("Flight core refused mismatched REBOUND trajectory adapter")
    if lib.the_orbit_game_fc_group_api(ct.cast(rebound.clibrebound.reb_simulation_integrate_independent, ct.c_void_p)):
        raise RuntimeError("Flight core refused mismatched REBOUND group adapter")
    return lib


METRIC_NAMES = (
    "accepted_steps", "rejected_steps", "checkpoints", "checkpoint_bytes", "force_calls",
    "rail_queries", "rail_evaluations", "advances", "samples", "sampled_rows", "batches",
    "rollbacks", "checkpoint_wall_ns", "integrate_wall_ns", "integrate_cpu_ns", "sample_wall_ns",
)


def review_candidates(pilot, radii, times, right, left):
    """Borrow contiguous event rows for one synchronous conservative filter."""
    import numpy as np
    grid = np.require(times, dtype=np.float64, requirements=["C", "A"])
    bounds = np.require(radii, dtype=np.float64, requirements=["C", "A"])
    if grid.ndim != 1 or not len(grid) or bounds.ndim != 1 or not 0 <= pilot < len(bounds):
        raise ValueError("Invalid review dimensions")
    pointer = ct.POINTER(ct.c_double)
    table = pointer * (len(grid)-1)

    def address(row):
        if (row.shape != (len(bounds), 6) or row.dtype != np.float64
                or not row.flags.c_contiguous or not row.flags.aligned):
            raise ValueError("Invalid review state layout")
        return row.ctypes.data_as(pointer)

    # Both dictionaries own the NumPy arrays through the call, even when
    # ctypes releases the GIL. Event rows need not be adjacent in memory.
    starts = table(*(address(right[t]) for t in times[:-1]))
    ends = table(*(address(left[t]) for t in times[1:]))
    mask = np.empty(len(bounds), dtype=np.uint8)
    code = library().the_orbit_game_fc_review_candidates(len(bounds), pilot, len(grid)-1,
        starts, ends, grid.ctypes.data_as(pointer), bounds.ctypes.data_as(pointer),
        mask.ctypes.data_as(ct.POINTER(ct.c_uint8)), mask.size)
    if code:
        raise ValueError("接触审核状态无效")
    return mask


class NativePlan:
    """Immutable compiled input. The bound C++ session owns execution state."""
    def __init__(self, plan, fuel, dry, references, origin=None):
        self.plan, self.fuel, self.dry = plan, fuel, dry
        self.references = references
        self.lib = library()
        self.segment_indices = {s.id: i for i, s in enumerate(plan.segments)}
        segments, thrust, directions = plan_buffers(plan, references)
        self.handle = ct.c_void_p()
        NativeContext.check(self.lib.the_orbit_game_fc_plan_create(segments, len(segments), thrust, len(thrust), directions, len(directions),
            fuel, dry, ct.byref(self.handle)))
        self._finalizer = weakref.finalize(self, self.lib.the_orbit_game_fc_plan_free, self.handle)
        self.origin = origin
        if origin is not None:
            NativeContext.check(self.lib.the_orbit_game_fc_plan_frame(self.handle, origin[0], (ct.c_double*6)(*origin[1])))
        self._due_buffer = (ct.c_int32*len(segments))()

    def remaining(self, now, epoch=0.0, *, left=False):
        return self.lib.the_orbit_game_fc_plan_fuel_at(self.handle, now, epoch, left)

    def active(self, now, epoch=0.0):
        index = self.lib.the_orbit_game_fc_plan_active_at(self.handle, now, epoch)
        return self.plan.segments[index] if index >= 0 else None

    def next_boundary(self, now, start, target):
        return self.lib.the_orbit_game_fc_plan_next(self.handle, now, start, target)

    def due(self, now, start):
        count = self.lib.the_orbit_game_fc_plan_due(self.handle, now, start, self._due_buffer, len(self._due_buffer))
        if count < 0:
            raise RuntimeError("Flight core rejected event buffer")
        return (self.plan.segments[i] for i in self._due_buffer[:count])


def _linear_frame(table, origin):
    """Detach the public SI descriptor and convert its six-vector to Rail units."""
    if (not table.hermite or not isinstance(origin, dict) or origin.get("kind") != "linear-v1"
            or not isinstance(origin.get("body_id"), str) or not origin["body_id"].strip()
            or type(origin.get("revision")) is not int or origin["revision"] < 0):
        raise ValueError("Invalid Hermite Rail inertial frame")

    def scalar(value):
        if not isinstance(value, Real) or isinstance(value, bool) or not math.isfinite(value):
            raise ValueError("Expected finite inertial frame component")
        return float(value)

    def vector(name):
        values = origin.get(name)
        if not isinstance(values, (list, tuple)) or len(values) != 3:
            raise ValueError("Expected three inertial frame components")
        return [scalar(x) for x in values]

    position, velocity = vector("position_ssb_m"), vector("velocity_ssb_m_s")
    epoch = scalar(origin.get("epoch_s"))
    frame = dict(kind="linear-v1", body_id=origin["body_id"], epoch_s=epoch,
                 position_ssb_m=position, velocity_ssb_m_s=velocity, revision=origin["revision"])
    meters = {"cm": .01, "m": 1., "km": 1000.}[table.header["units"]["position"]]
    return frame, (epoch, (ct.c_double*6)(*(x/meters for x in position+velocity)))


def _lanes(workers):
    import multiprocessing as mp
    if type(workers) is not int or not 1 <= workers <= 4:
        raise ValueError("Expected 1 to 4 native workers")
    if mp.current_process().name != "MainProcess":
        return 1
    return min(workers, max(1, len(os.sched_getaffinity(0)))) if hasattr(os, "sched_getaffinity") else workers


class NativeContext:
    """Keep the Simulation alive; REBOUND frees the C++ context with its particles."""
    def __init__(self, sim):
        self.sim = sim
        self.lib = library()
        self.check(self.lib.the_orbit_game_fc_attach(ct.byref(sim)))
        self._callback = None
        self._callback_owner = None
        self._rail_buffer = None
        self.rail_indices = {}
        self.has_gravity = False
        self._burn_key = None
        self.groups = None
        self._rail_settings = None
        self._diagnostics_enabled = False
        self._force_specialization_enabled = False
        self.session_calls = 0

    @staticmethod
    def check(code):
        if code:
            raise RuntimeError(f"Flight core rejected operation (code {code})")

    def states(self, indices):
        indices = (ct.c_int32*len(indices))(*indices)
        result = (ct.c_double*(6*len(indices)))()
        self.check(self.lib.the_orbit_game_fc_states(ct.byref(self.sim), indices, len(indices), result, len(result)))
        return result

    def configure_rail(self, table, g, sources, softening, inertial_origin=None):
        if table._stat_key(os.fstat(table._file.fileno())) != table.file_stat:
            raise ValueError("Rail changed after validation")
        indices = (ct.c_int32*len(sources))(*(i for i, _ in sources))
        masses = (ct.c_double*len(sources))(*(mass for _, mass in sources))
        slots = {str(body.get("body_id", f"rail_{i}")): i for i, body in enumerate(table.bodies)}
        configure = self.lib.the_orbit_game_fc_rail_v2 if table.hermite else self.lib.the_orbit_game_fc_rail
        extra = (table.start, table.end) if table.hermite else ()
        if isinstance(inertial_origin, dict):
            inertial_origin, frame = _linear_frame(table, inertial_origin)
            configure = self.lib.the_orbit_game_fc_rail_frame_v2
            extra += frame
        elif inertial_origin is not None:
            if not table.hermite or not isinstance(inertial_origin, str) or inertial_origin not in slots:
                raise ValueError("Missing inertial origin in Hermite Rail")
            configure = self.lib.the_orbit_game_fc_rail_inertial_v2
            extra += (slots[inertial_origin],)
        self.check(configure(ct.byref(self.sim), table._file.fileno(), table.data_offset,
            table.frame_count, table.body_count, table.sample_dt, float(g or 0), max(0., softening),
            indices, masses, len(sources), *extra))
        self._rail_buffer = (ct.c_double*(table.body_count*6))()
        self.rail_indices = slots
        self.has_gravity = bool(g and g > 0 and sources)
        self._rail_settings = (table, g, sources, softening, inertial_origin)

    def rebase(self, origin: dict):
        """Atomically translate the live Rail and IAS15 state at an accepted boundary."""
        if self._rail_settings is None or self.groups is not None:
            raise ValueError("Rebasing requires a single native Rail integrator")
        table = self._rail_settings[0]
        if table._stat_key(os.fstat(table._file.fileno())) != table.file_stat:
            raise ValueError("Rail changed after validation")
        frame, args = _linear_frame(table, origin)
        settings = (*self._rail_settings[:-1], frame)
        self.check(self.lib.the_orbit_game_fc_rebase(ct.byref(self.sim), *args))
        self._rail_settings = settings

    def rail_sample(self, t):
        output = self._rail_buffer
        if output is None:
            raise RuntimeError("Flight core has no Rail table")
        self.check(self.lib.the_orbit_game_fc_rail_sample(ct.byref(self.sim), t, output, len(output)))
        return output

    def relative_pair(self, follower, anchor):
        """Register the existing particle layout, including after an IAS15 restore."""
        self.check(self.lib.the_orbit_game_fc_relative_pair(ct.byref(self.sim), follower, anchor))

    def external_state(self, body_id, t):
        index = self.rail_indices.get(body_id)
        if index is None:
            return None
        output = (ct.c_double*6)()
        self.check(self.lib.the_orbit_game_fc_rail_selected(ct.byref(self.sim), t, index, output, 6))
        return tuple(output)

    def bind(self, callback=None):
        if callback != self._callback_owner:
            self._callback_owner = callback
            self._callback = ct.CFUNCTYPE(None, ct.POINTER(rebound.Simulation))(callback) if callback else None
        self.check(self.lib.the_orbit_game_fc_bind(ct.byref(self.sim), ct.cast(self._callback, ct.c_void_p) if self._callback else None))

    def error(self, clear=False):
        return self.lib.the_orbit_game_fc_error(ct.byref(self.sim), clear)

    def set_burns(self, burns, meters):
        # Plan objects remain alive in Execution; C++ additionally shares their
        # immutable ownership, so changing revisions cannot leave a raw pointer.
        key = tuple((plan, index, segment_id, start, meters) for plan, index, segment_id, start in burns)
        if key == self._burn_key:
            return
        inputs = (BurnInput*len(burns))(*(BurnInput(plan.handle, index, plan.segment_indices[segment_id], start, meters)
                                         for plan, index, segment_id, start in burns))
        self.check(self.lib.the_orbit_game_fc_burns(ct.byref(self.sim), inputs, len(inputs)))
        self._burn_key = key

    def kick(self, plan, segment_id, index, meters):
        code = self.lib.the_orbit_game_fc_kick(ct.byref(self.sim), plan.handle, plan.segment_indices[segment_id], index, meters)
        if code:
            from .model import ManeuverError
            raise ManeuverError("undefined_direction", error_message(code))

    def advance(self, target):
        if self.groups is not None:
            return self.groups.advance(target, record=False)
        code = self.lib.the_orbit_game_fc_advance(ct.byref(self.sim), target)
        self.sim.process_messages()
        return code

    def diagnostics(self, enabled=True):
        """Opt-in counters for this context; enabling resets, disabling retains."""
        self.check(self.lib.the_orbit_game_fc_diagnostics(ct.byref(self.sim), int(enabled)))
        self._diagnostics_enabled = enabled
        if self.groups is not None:
            if enabled:
                self.groups.retired_metrics.clear()
            for group in self.groups.sessions:
                group.native.diagnostics(enabled)

    def force_specialization(self, enabled=True):
        """Select the experimental force kernel for this context only."""
        self.check(self.lib.the_orbit_game_fc_force_specialization(ct.byref(self.sim), int(enabled)))
        self._force_specialization_enabled = bool(enabled)
        if self.groups is not None:
            for group in self.groups.sessions:
                group.native.force_specialization(enabled)

    def force_lanes(self, workers):
        """Diagnostic only. Independent workspaces cannot start a nested pool."""
        if self.groups is not None:
            raise ValueError("Cannot nest native workers")
        self.check(self.lib.the_orbit_game_fc_force_lanes(ct.byref(self.sim), _lanes(workers)))

    def force_metrics(self):
        """H3 exclusive sections; force wall time contains Rail and burn time."""
        output = (ct.c_uint64*6)()
        self.check(self.lib.the_orbit_game_fc_force_metrics(ct.byref(self.sim), output, len(output)))
        return dict(zip(("prepare_calls", "prepare_wall_ns", "force_calls", "force_wall_ns",
                         "rail_wall_ns", "burn_wall_ns"), output))

    def advance_to_boundary(self, target):
        if self.groups is not None:
            return self.groups.advance(target, record=True)
        code = self.lib.the_orbit_game_fc_trajectory_advance(ct.byref(self.sim), target)
        self.sim.process_messages()
        return code

    def trajectory_info(self):
        if self.groups is not None and self.groups.sessions:
            return self.groups.trajectory_info()
        values = (ct.c_uint64*4)()
        self.check(self.lib.the_orbit_game_fc_trajectory_info(ct.byref(self.sim), values, len(values)))
        return dict(zip(("accepted_steps", "step_hash", "cache_bytes", "cache_steps"), values))

    def trajectory_intervals(self):
        import numpy as np
        if self.groups is not None and self.groups.sessions:
            return np.concatenate([group.native.trajectory_intervals() for group in self.groups.sessions])
        out = np.empty((self.trajectory_info()["cache_steps"], 2), dtype=np.float64)
        self.check(self.lib.the_orbit_game_fc_trajectory_intervals(ct.byref(self.sim),
            out.ctypes.data_as(ct.POINTER(ct.c_double)), out.size))
        return out

    def metrics(self):
        output = (ct.c_uint64*len(METRIC_NAMES))()
        self.check(self.lib.the_orbit_game_fc_metrics(ct.byref(self.sim), output, len(output)))
        result = dict(zip(METRIC_NAMES, output))
        result["particle_force_evaluations"] = result["force_calls"]*self.sim.N
        if self.groups is not None:
            for key, value in self.groups.retired_metrics.items():
                result[key] += value
            for group in self.groups.sessions:
                for key, value in group.native.metrics().items():
                    result[key] += value
        return result

    @property
    def failed_particle(self):
        if self.groups is not None:
            return self.groups.failed_particle
        return self.lib.the_orbit_game_fc_error_particle(ct.byref(self.sim))

    @property
    def calls(self):
        if self.groups is not None:
            return sum(group.native.calls for group in self.groups.sessions)
        return self.lib.the_orbit_game_fc_calls(ct.byref(self.sim))


def _fill_window(lib, sim, handle, times, ids, meters, output, with_kinds, pair_frame=False):
    """On failure the unpublished workspace must be discarded by its owner."""
    import numpy as np
    targets = np.require(times, dtype=np.float64, requirements=["C", "A"])
    if (targets.ndim != 1 or output.shape != (len(targets), len(ids), 6) or output.dtype != np.float64
            or not output.flags.c_contiguous or not output.flags.writeable or not output.flags.aligned
            or np.shares_memory(output, targets)):
        raise ValueError("Invalid trajectory workspace")
    kinds = np.empty(len(targets), dtype=np.uint8) if with_kinds else None
    doubles = ct.POINTER(ct.c_double)
    NativeContext.check(lib.the_orbit_game_fc_trajectory_fill(
        sim, handle, targets.ctypes.data_as(doubles), len(targets), ids, len(ids), meters,
        output.ctypes.data_as(doubles), output.size,
        kinds.ctypes.data_as(ct.POINTER(ct.c_uint8)) if with_kinds else None, len(targets), pair_frame))
    return kinds


class SealedTrajectory:
    """Own a native read-only window without retaining FlightDynamics/Simulation."""
    def __init__(self, sampler):
        self.lib = sampler.core.lib
        self.ids = sampler.ids
        self.offsets = sampler.offsets
        self.meters = sampler.meters
        self.handle = ct.c_void_p()
        size = ct.c_size_t()
        NativeContext.check(self.lib.the_orbit_game_fc_trajectory_retain(
            ct.byref(sampler.core.sim), ct.byref(self.handle), ct.byref(size)))
        self.nbytes = size.value
        self.end = float(sampler.core.sim.t)

    def close(self):
        if self.handle:
            self.lib.the_orbit_game_fc_trajectory_free(self.handle)
            self.handle = ct.c_void_p()

    def __del__(self):
        self.close()

    def sample(self, times, *, workers=1, workspace=None):
        import numpy as np
        output = np.empty((len(times), len(self.ids), 6)) if workspace is None else workspace
        if workers == 1:
            kinds = _fill_window(self.lib, None, self.handle, times, self.ids, self.meters, output, True)
        else:
            targets = np.require(times, dtype=np.float64, requirements=["C", "A"])
            if workspace is not None or targets.ndim != 1:
                raise ValueError("Invalid parallel trajectory query")
            kinds = np.empty(len(targets), dtype=np.uint8)
            NativeContext.check(self.lib.the_orbit_game_fc_trajectory_read_parallel(self.handle,
                targets.ctypes.data_as(ct.POINTER(ct.c_double)), len(targets), self.ids, len(self.ids), self.meters,
                output.ctypes.data_as(ct.POINTER(ct.c_double)), output.size,
                kinds.ctypes.data_as(ct.POINTER(ct.c_uint8)), _lanes(workers)))
        for i, offset in self.offsets:
            output[:, i, :3] += offset
        return output, kinds


class NativeSampler:
    """Stable body mapping and owned contiguous results, never shared scratch."""
    def __init__(self, flight, body_ids):
        from .dynamics import PAIR_DELTA
        from .model import ManeuverError
        self.flight = flight
        self.core = flight.native
        self.meters = flight.units.meters_per_unit
        self.body_ids = tuple(body_ids)
        ids = []
        for body_id in self.body_ids:
            if body_id == PAIR_DELTA:
                if not flight.relative_pair:
                    raise ManeuverError("reference_missing", "No active differential pair")
                ids.append(-(1 << 31))  # THE_ORBIT_GAME_FC_PAIR_DELTA
            elif body_id in flight.body_indices:
                ids.append(flight.body_indices[body_id])
            elif body_id in self.core.rail_indices:
                ids.append(-2-self.core.rail_indices[body_id])
            else:
                raise ManeuverError("reference_missing", f"Body {body_id!r} is not present in this runtime")
        self.ids = (ct.c_int32*len(ids))(*ids)
        self._particle_order = all(index == i for i, index in enumerate(ids))
        self._telemetry = None
        offsets = getattr(flight, "rigid_offsets_m", {})
        self.offsets = tuple((i, offsets[key]) for i, key in enumerate(self.body_ids) if key in offsets)

    def _members(self, rows):
        for i, offset in self.offsets:
            rows[..., i, :3] += offset
        return rows

    def sample_thrust(self, rows, time_s, factor):
        """Use the window's immutable plans even after an endpoint replacement."""
        import numpy as np
        f = self.flight
        if (not self._particle_order or len(self.ids) != f.sim.N or self.meters != 1.
                or f.relative_pair or self.offsets or f._session is None):
            return None
        if f._session.initial:
            return None
        burns = f._session.burns if time_s == f.sim.t else f._window_burns
        if not burns:
            self._telemetry = None
            return {}
        if self._telemetry is None or self._telemetry[0] is not burns:
            if any(s.direction.mode == "target" and e.origin is not None for _, e, s in burns):
                return None  # Translated target points use the compensated origin calculation.
            plans = tuple(e._compiled for _, e, _ in burns)
            inputs = (BurnInput*len(burns))(*(BurnInput(p.handle, f.crafts[key].index,
                p.segment_indices[s.id], e.start_time_s, f.units.meters_per_unit)
                for p, (key, e, s) in zip(plans, burns, strict=True)))
            # Retain the exact NativePlan objects whose pointers are in inputs.
            self._telemetry = burns, plans, inputs
        inputs = self._telemetry[2]
        values = np.require(rows, dtype=np.float64, requirements=["C", "A"])
        if values.shape != (len(self.ids), 6):
            raise ValueError("Unexpected telemetry state layout")
        output = np.empty((len(inputs), 3))
        doubles = ct.POINTER(ct.c_double)
        self.core.check(self.core.lib.the_orbit_game_fc_sample_thrust(ct.byref(f.sim), inputs, len(inputs),
            values.ctypes.data_as(doubles), len(values), time_s, factor, output.ctypes.data_as(doubles), output.size))
        return {key: tuple(v) for (key, _, _), v in zip(burns, output.tolist(), strict=True)}

    def sample(self):
        import numpy as np
        output = np.empty((len(self.ids), 6), dtype=np.float64)
        self.core.check(self.core.lib.the_orbit_game_fc_sample(ct.byref(self.core.sim), self.ids, len(self.ids),
            self.meters, output.ctypes.data_as(ct.POINTER(ct.c_double)), output.size))
        return self._members(output)

    def flight_coast(self, until, limit, knot_dt, anchor, rebase_radius, bounds, timings):
        """Return committed window count before propagating a possible later error."""
        if (self.offsets or self.meters != 1. or len(bounds) != 2 or
                any(len(column) != len(self.ids) for column in bounds)):
            raise ValueError("Invalid flight coast mapping")
        completed = ct.c_size_t()
        stats = (ct.c_double*64)() if timings is not None else None
        code = self.core.lib.the_orbit_game_fc_flight_coast(
            ct.byref(self.flight.sim), until, limit, knot_dt, anchor, rebase_radius, self.ids, len(self.ids),
            *bounds, ct.byref(completed), stats, len(stats) if stats is not None else 0)
        self.core.session_calls += 1
        if stats is not None:
            timings.extend(tuple(stats[i:i+4]) for i in range(0, 4*completed.value, 4))
        return completed.value, code

    def predict_coast(self, stops, times, output):
        """Fill private prediction rows. The caller discards the whole job on error."""
        import numpy as np
        f = self.flight
        if (self.core.groups is not None or f.session.watched or f.session.staged or
                output.dtype != np.float64 or not output.flags.c_contiguous or not output.flags.writeable or
                output.shape != (len(times), len(self.ids), 6)):
            raise ValueError("Invalid prediction coast workspace")
        windows = (ct.c_double*len(stops))(*stops)
        targets = np.ascontiguousarray(times, dtype=np.float64)
        kinds = np.empty(len(times), dtype=np.uint8)
        written = ct.c_size_t()
        double_p = ct.POINTER(ct.c_double)
        code = self.core.lib.the_orbit_game_fc_session_coast(ct.byref(f.sim), windows, len(stops),
            targets.ctypes.data_as(double_p), len(times), self.ids, len(self.ids),
            output.ctypes.data_as(double_p), output.size,
            kinds.ctypes.data_as(ct.POINTER(ct.c_uint8)), ct.byref(written))
        self.core.session_calls += 1
        f.sim.process_messages()
        if code:
            from .model import ManeuverError
            raise ManeuverError("propagation_failed", error_message(code))
        self._members(output[:written.value])
        f.session.synced = float(f.sim.t)
        return kinds[:written.value]

    def batch(self, times):
        """At most eight event-free stops; failure returns no committed rows."""
        import numpy as np
        if self.core.groups is not None:
            # The compatibility caller falls back to event-bounded advance.
            # Never integrate the parent mirror with a stale single workspace.
            return np.empty((0, len(self.ids), 6)), 14
        if len(times) > 8:
            raise ValueError("A native trajectory transaction supports at most 8 samples")
        targets = (ct.c_double*len(times))(*times)
        output = np.empty((len(times), len(self.ids), 6), dtype=np.float64)
        completed = ct.c_size_t()
        code = self.core.lib.the_orbit_game_fc_batch(ct.byref(self.core.sim), targets, len(times), self.ids, len(self.ids),
            self.meters, output.ctypes.data_as(ct.POINTER(ct.c_double)), output.size, ct.byref(completed))
        self.core.sim.process_messages()
        return self._members(output[:completed.value]), code

    def sample_trajectory(self, times, *, with_kinds=False, pair_frame=False, workspace=None):
        """Read sealed steps into fresh or unpublished storage. No extrapolation."""
        import numpy as np
        if pair_frame and not self.flight.relative_pair:
            raise ValueError("No active pair for contact samples")
        if self.core.groups is not None and self.core.groups.sessions:
            return self.core.groups.sample(self.body_ids, times, meters=self.meters,
                                           with_kinds=with_kinds, workspace=workspace)
        output = np.empty((len(times), len(self.ids), 6)) if workspace is None else workspace
        kinds = _fill_window(self.core.lib, ct.byref(self.core.sim), None, times, self.ids,
                             self.meters, output, with_kinds, pair_frame)
        self._members(output)
        return (output, kinds) if with_kinds else output
