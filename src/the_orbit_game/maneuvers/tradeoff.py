"""Select from normalized resource and time costs without changing their scale."""
from __future__ import annotations

import ctypes as ct
from functools import lru_cache
from numbers import Real

import numpy as np

from .native import library


_Doubles = ct.POINTER(ct.c_double)


@lru_cache(maxsize=1)
def _kernel():
    fn = library().the_orbit_game_fc_tradeoff
    fn.argtypes = [_Doubles, ct.c_size_t, ct.c_double, ct.POINTER(ct.c_size_t), ct.c_size_t]
    fn.restype = ct.c_int
    return fn


def _numeric(value):
    return type(value) in (float, int) or (isinstance(value, Real) and not isinstance(value, bool))


def select(costs, time_weight) -> tuple[int, int, int, int]:
    """Return chosen, cheapest, earliest indices and the distinct Pareto count.

    Both input columns are minimized. The score is (1-w)*resource + w*time.
    Ties prefer lower resource cost, then lower time cost, then input order.
    """
    if not _numeric(time_weight) or not 0 <= time_weight <= 1:
        raise ValueError("Expected a time weight in [0, 1]")
    if isinstance(costs, np.ndarray):
        if (costs.ndim != 2 or costs.shape[1] != 2 or costs.dtype.kind not in "iuf"
                or np.ma.isMaskedArray(costs)):
            raise ValueError("Expected a real two-column array")
    elif not isinstance(costs, (tuple, list)):
        raise ValueError("Expected a sequence of resource and time pairs")
    if not 1 <= len(costs) <= 1024:
        raise ValueError("Expected 1 to 1024 cost pairs")
    if not isinstance(costs, np.ndarray):
        for pair in costs:
            if (not isinstance(pair, (tuple, list)) or len(pair) != 2
                    or not _numeric(pair[0]) or not _numeric(pair[1])):
                raise ValueError("Expected numeric resource and time pairs")
    try:
        with np.errstate(over="ignore"):
            rows = np.require(costs, dtype=np.float64, requirements=["C", "A"])
    except (TypeError, OverflowError) as exc:
        raise ValueError("Expected binary64 cost pairs") from exc
    result = (ct.c_size_t*4)()
    if _kernel()(rows.ctypes.data_as(_Doubles), len(rows), float(time_weight), result, len(result)):
        raise ValueError("Expected finite nonnegative resource and time costs")
    return tuple(result)
