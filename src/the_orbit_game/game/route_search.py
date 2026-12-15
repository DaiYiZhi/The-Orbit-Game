"""Search the time-expanded encounter graph from a destination and a time budget.

Only instantaneous ephemeris states, vehicle bounds and the player's constraints
enter this search. Its output is a set of guesses for the finite-burn solver.
"""
from __future__ import annotations

from dataclasses import dataclass
from functools import lru_cache
import math

import numpy as np

from the_orbit_game.maneuvers.model import G0, number
from .gravity_assist import optimize
from .transfer_geometry import DAY, bounded, length, rel


def constraints(raw, spec, epoch):
    if raw.get("route"):
        raise ValueError("自动规划只需目的地和时间范围，请移除预填航段或使用手动模式")
    goal = spec["goal"]
    target = goal["target_body_id"]
    center = spec["primary"]
    if goal["arrival_kind"]=="return" or spec["replan"]:
        raise ValueError("请单独规划自由返回或剩余航段")
    available = (spec["end_s"]-epoch-goal.get("period_s",7200.)-600.)/DAY
    lo = bounded(raw.get("min_days", .5), "最短航程", .1, 7300.)
    hi = min(available, bounded(raw.get("max_days",min(7300.,available)), "最长航程", lo,7300.))
    if hi < lo:
        raise ValueError("可用星历不足以覆盖最短航程与到达复核")
    minimum = number(raw.get("min_assists",0),"最少借力次数",minimum=0)
    maximum = number(raw.get("max_assists",3),"最多借力次数",minimum=minimum)
    if not minimum.is_integer() or not maximum.is_integer():
        raise ValueError("借力次数必须是整数")
    if target==center and maximum<1:
        raise ValueError("返回出发天体需要至少一次借力")
    family = "jupiter" if center=="jupiter" else "sun"
    pool = sorted(k for k,b in spec["bodies"].items() if b["primary"]==family and b["mu"]>0)
    if "allowed_bodies" in raw:
        allowed = raw["allowed_bodies"]
        if not isinstance(allowed,list) or not all(k in pool for k in allowed):
            raise ValueError("候选借力天体须来自同一系统的星历")
        pool = sorted(set(allowed))
    if center=="earth" and target=="moon":
        raise ValueError("月球借力请使用地月飞掠模式")
    if minimum and not pool:
        raise ValueError("没有可选的借力天体")
    if raw.get("preference","fuel") not in ("fuel","time","balanced"):
        raise ValueError("未知航线偏好")
    available_dv = spec["isp"]*G0*math.log(spec["mass"]/(spec["mass"]-spec["fuel"]+goal["reserve_kg"]))
    spec.update(auto_route=True,scan=raw["command"]=="flight.transfer_windows",
                low=lo,high=hi,assist_min=int(minimum),assist_limit=int(maximum),pool=pool,
                preference=raw.get("preference","fuel"),capacity=min(available_dv,goal["budget_m_s"]),
                min_alt=bounded(raw.get("min_altitude_m",100000.),"最低借力高度 m",100.,1.e9),
                flexibility=bounded(raw.get("flex_days",min(180.,hi/12.)),"日期调整范围",0.,180.))


def lambert_batch(p, v, q, dt, mu):
    """Vectorized zero-revolution universal-variable screen, rechecked by scalar Lambert."""
    r1 = length(p)
    r2 = np.linalg.norm(q,axis=1)
    cos = (q@p)/(r1*r2)
    sign = np.cross(p,q)@np.cross(p,v)
    a = np.copysign(np.sqrt(r1*r2*np.maximum(0.,1.+cos)),sign)
    left = np.full_like(r2,-64.)
    right = np.full_like(r2,4*math.pi**2)
    root = math.sqrt(mu)
    with np.errstate(all="ignore"):
        for _ in range(33):
            z = (left+right)*.5
            u = np.sqrt(abs(z))
            s = np.where(z<0,np.sinh(u/2),np.sin(u/2))
            c = np.where(z<0,np.cosh(u/2),np.cos(u/2))
            y = np.maximum(0.,r1+r2-math.sqrt(2)*a*c)
            c2 = np.where(abs(z)<1.e-5,.5-z/24+z*z/720,2*(s/u)**2)
            c3 = np.where(abs(z)<1.e-5,1/6-z/120+z*z/5040,
                          np.where(z<0,np.sinh(u)-u,u-np.sin(u))/u**3)
            seconds = ((y/c2)**1.5*c3+a*np.sqrt(y))/root
            left = np.where(seconds<dt,z,left)
            right = np.where(seconds>=dt,z,right)
        g = a*np.sqrt(y)/root
        depart = (q-(1-y/r1)[:,None]*p)/g[:,None]
        arrive = ((1-y/r2)[:,None]*q-p)/g[:,None]
        valid = ((abs(cos)<1-1.e-12)&(y>0)&(abs(seconds-dt)<np.maximum(dt*.0001,.01))
                 &np.isfinite(depart).all(axis=1)&np.isfinite(arrive).all(axis=1))
    return depart,arrive,valid


@dataclass
class Path:
    key: str
    index: int
    incoming: np.ndarray | None
    cost: float
    stops: tuple


def score(cost,days,spec):
    if spec["preference"]=="time":
        return days,cost
    if spec["preference"]=="balanced":
        return cost/max(1.,spec["capacity"])+days/spec["high"],cost
    return cost,days


def search_planets(flight, spec, start):
    """Bounded beam with diversity in time, destination and incoming direction."""
    bodies = spec["bodies"]
    primary = spec["primary"]
    goal = spec["goal"]
    dest = goal["target_body_id"]
    mu = bodies["sun"]["mu"]
    limit = min(spec["high"],(spec["end_s"]-start-goal.get("period_s",7200.))/DAY)
    if limit<spec["low"]:
        raise ValueError("出发和复核超出当前星历")
    # Finer spacing near launch permits short inner-planet legs on a long trip.
    days = np.unique(np.round(np.r_[0.,np.linspace(0.,1.,65)**1.5*limit,
                                        np.linspace(spec["low"],limit,25)],8))
    keys = sorted(set(spec["pool"])|{dest})
    grid = [(k,i) for k in keys for i in range(1,len(days))
            if (k in spec["pool"] or days[i]>=spec["low"]-1.e-7)]
    states = np.array([rel(flight,k,"sun",start+days[i]*DAY) for k,i in grid])
    first = rel(flight,primary,"sun",start)
    positions = dict(zip(grid,states))
    positions[primary,0] = first
    ids = np.array([k for k,_ in grid])
    indices = np.array([i for _,i in grid])
    r,_ = rel(flight,spec["body_id"],primary,float(flight.sim.t))
    escape = bodies[primary]["mu"]/length(r)
    ceiling = spec["capacity"]
    start_path = Path(primary,0,None,0.,())
    current = [start_path]
    completions = []
    scanned = 0

    @lru_cache(maxsize=160)
    def edges(key,i):
        p,v = positions[key,i]
        dt = days[indices]-days[i]
        ix = np.flatnonzero((ids!=key)&(dt>=.5))
        u,w,ok = lambert_batch(p,v,states[ix,0],dt[ix]*DAY,mu)
        return ix[ok],u[ok]-v,w[ok]-states[ix[ok],1]

    for depth in range(spec["assist_limit"]+1):
        upcoming = []
        for path in current:
            idx,out,inc = edges(path.key,path.index)
            if not len(idx):
                continue
            scanned += len(idx)
            speed = np.linalg.norm(out,axis=1)
            if path.incoming is None:
                cost = np.sqrt(speed**2+2*escape)-math.sqrt(escape)
            else:
                obj = bodies[path.key]
                vi = length(path.incoming)
                max_turn = 2*math.asin(1/(1+(obj["radius"]+spec["min_alt"])*vi*vi/obj["mu"]))
                delta = np.arccos(np.clip((out@path.incoming)/(vi*np.maximum(speed,1.e-8)),-1.,1.))
                # A coarse date may require excessive turning. Penalize it now,
                # then enforce the exact bound after optimizing the dates.
                cost = path.cost+np.hypot(speed-vi,vi*np.maximum(0.,delta-max_turn))
            end = (ids[idx]==dest)&(days[indices[idx]]>=spec["low"]-1.e-7)
            if depth>=spec["assist_min"] and np.any(end):
                ix = np.flatnonzero(end)
                final = cost[ix].copy()
                if goal["arrival_kind"]=="capture":
                    g = bodies[dest]["mu"]/(bodies[dest]["radius"]+goal["altitude_m"])
                    final += np.abs(np.sqrt(np.sum(inc[ix]**2,axis=1)+2*g)-math.sqrt(2*(goal["energy_m2_s2"]+g)))
                # Keep inexpensive and early options, so the time preference
                # can choose a short leg even when it costs more propellant.
                by_cost = list(np.argsort(final)[:4])
                early = list(np.flatnonzero(final<=ceiling)[:2])
                for rank in dict.fromkeys(by_cost+early):
                    k,i = grid[idx[ix[rank]]]
                    completions.append((float(final[rank]),path.stops+((k,i),)))
            if depth>=spec["assist_limit"]:
                continue
            for k in spec["pool"]:
                ix = np.flatnonzero((ids[idx]==k)&(cost<ceiling*1.6)&(days[indices[idx]]<limit-.5))
                if not len(ix):
                    continue
                # Separate disjoint windows rather than spending the whole
                # search on nearly identical launch dates.
                keep = []
                for j in ix[np.argsort(cost[ix])]:
                    i = grid[idx[j]][1]
                    if any(abs(i-other)<3 for other in keep):
                        continue
                    keep.append(i)
                    upcoming.append(Path(k,i,inc[j],float(cost[j]),path.stops+((k,i),)))
                    if len(keep)>=5:
                        break
        current = []
        bins = {}
        for candidate in sorted(upcoming,key=lambda p:p.cost):
            cell = candidate.key,candidate.index//3
            if bins.get(cell,0)>=2:
                continue
            bins[cell] = bins.get(cell,0)+1
            current.append(candidate)
            if len(current)>=48:
                break
        if not current:
            break

    shortlist = []
    counts = {}
    def order(item):
        cost,path = item
        return score(cost,days[path[-1][1]],spec)
    for cost,path in sorted(completions,key=order):
        # Distinct encounter epochs are separate basins. Do not let adjacent
        # arrival dates of one infeasible flyby exhaust the refinement budget.
        sequence = tuple((k,i//3) for k,i in path[:-1])
        if counts.get(sequence,0)>=2 or cost>ceiling*2:
            continue
        counts[sequence] = counts.get(sequence,0)+1
        shortlist.append((cost,path))
    # Give each depth a refinement budget even when direct flights are cheap.
    selected = []
    for size in sorted({len(path) for _,path in shortlist}):
        selected += [item for item in shortlist if len(item[1])==size][:18]
    options = []
    for _,path in selected:
        route = []
        previous = 0
        for key,i in path:
            route.append(dict(id=key,days=float(days[i]-days[previous]),
                              altitude_m=spec["min_alt"],locked=False))
            previous = i
        route[-1]["altitude_m"] = goal["altitude_m"]
        try:
            solution, legs = optimize(flight,spec,route,start)
        except (ValueError,ArithmeticError,np.linalg.LinAlgError):
            continue
        if solution["estimate_m_s"]>ceiling:
            continue
        solution["edges_examined"] = scanned
        options.append((solution,legs))
    if not options:
        raise ValueError(f"检查了 {scanned} 条转移弧，未找到符合时间、转角和燃料约束的候选")
    return sorted(options,key=lambda item:score(item[0]["estimate_m_s"],item[0]["days"][-1],spec))
