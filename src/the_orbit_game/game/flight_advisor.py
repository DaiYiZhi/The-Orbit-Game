"""Read-only transfer suggestions. No simulation, credentials or player state."""
from __future__ import annotations

from copy import deepcopy
from dataclasses import dataclass

from the_orbit_game.maneuvers.model import number
from the_orbit_game.maneuvers.tradeoff import select


_REFINEMENTS_PER_ROUND = 24


@dataclass(frozen=True)
class Preference:
    time_weight: float
    reserve_kg: float

    @classmethod
    def from_window(cls, spec):
        options = spec.get("optimizer")
        if "optimizer" not in spec:
            return None
        if not isinstance(options, dict) or set(options) - {"time_weight", "reserve_kg"}:
            raise ValueError("无效的航线建议设置")
        if spec["clearance_m"] <= 0 or tuple(spec.get("relative_velocity_m_s") or ()) != (0., 0., 0.):
            raise ValueError("航线建议只用于正净距、到达同速的交会")
        weight = number(options.get("time_weight", .5), "time_weight", minimum=0.)
        if weight > 1.:
            raise ValueError("时间权重应在 0 和 1 之间")
        return cls(weight, number(options.get("reserve_kg", 0.), "reserve_kg", minimum=0.))


def _neighbors(axis, center):
    """Bisect on each side, keeping locked axes and the original bounds."""
    left = max((v for v in axis if v < center), default=center)
    right = min((v for v in axis if v > center), default=center)
    return sorted({left+(center-left)*.5, center, center+(right-center)*.5})


def _shortlist(pool, costs, weight, chosen, cheap, early, span):
    """Keep distinct time neighborhoods in case a finite burn fails review.

    An impulse-dominated option can be feasible with finite burns when the
    preferred one is not. After both extremes try one distant departure
    at the same arrival, then re-rank the remainder.
    """
    available = list(range(len(pool)))
    picks = []
    preferred = iter(dict.fromkeys((chosen, cheap, early)))
    primary = pool[chosen]
    seek_departure = span[0] > 0.
    while available and len(picks) < 4:
        seed = next(preferred, None)
        if seed is None and seek_departure:
            seek_departure = False
            seed = min((i for i in available if pool[i]["arrival_s"] == primary["arrival_s"]),
                       key=lambda i: (-abs(pool[i]["departure_s"]-primary["departure_s"]), pool[i]["fuel_kg"]),
                       default=None)
        if seed is None:
            local = select([costs[i] for i in available], weight)[0]
            seed = available[local]
        if seed not in available:
            continue
        picks.append(seed)
        anchor = pool[seed]
        available = [i for i in available if i != seed and (
            (span[0] > 0. and abs(pool[i]["departure_s"]-anchor["departure_s"]) >= span[0]/5.) or
            (span[1] > 0. and abs(pool[i]["arrival_s"]-anchor["arrival_s"]) >= span[1]/5.))]
    return picks


def _detached(cell, reserve):
    result = deepcopy(cell)
    if "revolutions" not in result:
        result.update(revolutions=0, lambert_branch=0)
    result["constraint"]["reserve_kg"] = reserve
    return result


def suggest(preference, fuel_kg, rows, evaluate):
    """Yield once per refinement level and return a detached suggestion.

    The adapter supplies an evaluator of rectangular subgrids. Reuse all
    available estimates, including the original grid. A point that violates
    the reserve can seed a cheaper search but can never be recommended.
    """
    points = {}
    departures, arrivals = set(), set()

    def collect(row):
        for cell in row:
            x, y = cell["departure_s"], cell["arrival_s"]
            points.setdefault((x, y), cell)
            departures.add(x)
            arrivals.add(y)

    for row in rows:
        collect(row)
    initial = len(points)
    scale = None
    for depth in range(4):
        estimates = [v for v in points.values() if v["status"] == "estimate"]
        allowed = [v for v in estimates if fuel_kg-v["fuel_kg"] >= preference.reserve_kg]
        if not estimates:
            break
        pool = allowed or estimates
        # Keep the same score throughout refinement. A very expensive outlier
        # must not make the time axis dominate a balanced recommendation.
        if scale is None:
            cheapest = min(pool, key=lambda c: (c["fuel_kg"], c["arrival_s"]))
            earliest = min(pool, key=lambda c: (c["arrival_s"], c["fuel_kg"]))
            scale = (earliest["fuel_kg"]-cheapest["fuel_kg"] or max(1., fuel_kg),
                     cheapest["arrival_s"]-earliest["arrival_s"] or max(1., max(arrivals)-min(arrivals)))
            origin = min(arrivals)
        costs = [(v["fuel_kg"]/scale[0], (v["arrival_s"]-origin)/scale[1]) for v in pool]
        chosen, cheap, early, frontier = select(costs, preference.time_weight if allowed else 0.)
        if depth == 3:
            break
        # Three seeds, at most eight new neighbors each. Spend only unused
        # slots on distant departures for the preferred arrival neighborhood.
        xs, ys = sorted(departures), sorted(arrivals)
        before = len(points)
        preferred_times = _neighbors(ys, pool[chosen]["arrival_s"])
        for index in dict.fromkeys((chosen, cheap, early)):
            x = _neighbors(xs, pool[index]["departure_s"])
            y = _neighbors(ys, pool[index]["arrival_s"])
            for at in y:
                missing = [t for t in x if (t, at) not in points]
                if missing:
                    collect(evaluate(missing, at))
        # A newly bisected arrival often has estimates only for nearby
        # departures. Keep both ends of the original axis in play.
        edges = sorted({xs[0], xs[-1]}, key=lambda t: (-abs(t-pool[chosen]["departure_s"]), t))
        for at in preferred_times:
            slots = _REFINEMENTS_PER_ROUND-(len(points)-before)
            missing = [t for t in edges if (t, at) not in points][:slots]
            if missing:
                collect(evaluate(missing, at))
        if len(points) == before:
            break
        yield None

    summary = dict(considered=len(points), feasible=len(allowed), refinements=len(points)-initial,
                   time_weight=preference.time_weight, reserve_kg=preference.reserve_kg)
    if not allowed:
        return dict(summary, status="no_feasible", candidate=None, frontier_count=0,
                    reason="reserve" if estimates else "window")
    span = max(departures)-min(departures), max(arrivals)-min(arrivals)
    picks = _shortlist(pool, costs, preference.time_weight, chosen, cheap, early, span)
    cell = _detached(pool[chosen], preference.reserve_kg)
    alternatives = [dict(candidate=_detached(pool[i], preference.reserve_kg),
                         remaining_kg=fuel_kg-pool[i]["fuel_kg"]) for i in picks[1:]]
    return dict(summary, status="recommended", candidate=cell, alternatives=alternatives, frontier_count=frontier,
                remaining_kg=fuel_kg-cell["fuel_kg"],
                saved_vs_earliest_kg=pool[early]["fuel_kg"]-cell["fuel_kg"],
                earlier_vs_cheapest_s=pool[cheap]["arrival_s"]-cell["arrival_s"])
