"""Bounded patched-conic search. All epochs in simulation seconds, all states SI."""
from __future__ import annotations

import math

import numpy as np

from .flight_window import lambert
from .transfer_geometry import DAY, Z, bounded, length, rel, unit

PLANETS = ("mercury", "venus", "earth", "mars", "jupiter", "saturn", "jupiter_barycenter",
           "saturn_barycenter", "uranus_barycenter", "neptune_barycenter", "pluto", "titan")
MOONS = ("io", "europa", "ganymede", "callisto")


def angle(a, b):
    return math.atan2(length(np.cross(a, b)), float(a@b))


def plane(s):
    """B-plane convention T = S cross north, R = S cross T."""
    t = unit(np.cross(s, Z if abs(s[2]) < .999999 else np.array([1., 0., 0.])))
    return t, np.cross(s,t)


def aim(incoming, mu, rp, azimuth):
    """Periapsis position/velocity axes from a B-plane clock angle."""
    s = unit(incoming)
    t,r = plane(s)
    b = math.cos(azimuth)*t + math.sin(azimuth)*r
    k = 1./(1.+rp*length(incoming)**2/mu)
    h = math.sqrt(1.-k*k)
    return k*s+h*b, h*s-k*b


def flyby_state(state, mu):
    """Incoming asymptote, B vector and signed clock angle of the osculating hyperbola."""
    p, v = state
    h = np.cross(p,v)
    ecc = np.cross(v,h)/mu-unit(p)
    e = length(ecc)
    c3 = float(v@v)-2*mu/length(p)
    if e <= 1 or c3 <= 0:
        raise ValueError("飞掠需要双曲线入射，当前状态已被束缚")
    u = unit(ecc)
    w = unit(np.cross(h,u))
    s = (u+math.sqrt(e*e-1.)*w)/e
    t,r = plane(s)
    b = np.cross(s,h)/math.sqrt(c3)
    return dict(b_t_m=float(b@t), b_r_m=float(b@r), b_angle_deg=math.degrees(math.atan2(b@r,b@t)),
                v_inf_m_s=math.sqrt(c3), turn_deg=math.degrees(2*math.asin(1./e)))


def turn(incoming, outgoing, mu, safe):
    """No impulse may be hidden in the speed mismatch or a sub-surface turn."""
    vi, vo = length(incoming), length(outgoing)
    delta = angle(incoming,outgoing)
    limit = 2*math.asin(1/(1+safe*vi**2/mu))
    if min(vi,vo)<1. or not 1.e-8 < delta < math.pi-1.e-8:
        raise ValueError("入射方向退化")
    s = unit(incoming)
    t,r = plane(s)
    normal = unit(s-unit(outgoing))
    azimuth = math.atan2(normal@r, normal@t)
    rp = mu/vi**2*(1/math.sin(delta/2)-1)
    return dict(radius_m=rp,b_angle_deg=math.degrees(azimuth),turn_deg=math.degrees(delta),
                limit_deg=math.degrees(limit),in_m_s=vi,out_m_s=vo,mismatch_m_s=vo-vi)


def route_input(command, spec):
    legs = command["route"]
    primary = spec["primary"]
    target = spec["goal"]["target_body_id"]
    lunar = target=="moon" and primary=="earth"
    family = MOONS if primary=="jupiter" else ("moon",) if lunar else PLANETS
    if target not in family or not isinstance(legs,list) or not 1 <= len(legs) <= 6:
        raise ValueError("航线需要 1 至 6 次同一系统的相遇")
    result = []
    prev = None
    for leg in legs:
        if not isinstance(leg,dict):
            raise ValueError("无效的飞掠条件")
        key = leg["id"]
        if key not in family or key not in spec["bodies"] or (key=="titan" and leg is not legs[-1]):
            raise ValueError("目标不在本局星历或不属于当前系统")
        if primary!="jupiter" and not lunar and (key==prev or (prev is None and key==primary
                and "resume_dates" not in spec)):
            raise ValueError("日心转移需要相邻两站不同")
        dt = bounded(leg["days"],"航段天数",.1 if primary=="jupiter" else .5,7300.)
        alt = bounded(leg.get("altitude_m",100000.),"最低高度 m",100.,1.e10)
        entry = dict(id=key,days=dt,altitude_m=alt,locked=leg.get("locked") is True)
        if "resume_dates" in spec and "min_altitude_m" in leg:
            entry["min_altitude_m"] = bounded(leg["min_altitude_m"],"最低飞掠高度",100.,alt+.01)
        if leg.get("b_angle_deg") is not None:
            entry["b_angle_deg"] = bounded(leg["b_angle_deg"],"B 平面方位角",-180.,180.)
        if "resonance" in leg:
            ratio = leg["resonance"]
            if (primary!="jupiter" or prev!=key or not isinstance(ratio,list) or len(ratio)!=2
                    or not all(type(n) in (int,float) and n in range(1,9) for n in ratio)):
                raise ValueError("共振回访需要同一颗卫星，周期比为 1 至 8 的整数对")
            entry["resonance"] = list(map(int,ratio))
        if leg.get("boost_m_s"):
            entry["boost_m_s"] = bounded(leg["boost_m_s"],"近心点点火 m/s",1.,3000.)
        result.append(entry)
        prev = key
    if prev!=target or lunar and len(result)!=1:
        raise ValueError("末站与目标天体不一致")
    if spec["goal"]["arrival_kind"]=="return" or spec["replan"]:
        raise ValueError("请单独选择自由返回或直接修正")
    if spec["goal"]["arrival_kind"]=="capture" and ("boost_m_s" in result[-1] or "b_angle_deg" in result[-1]):
        raise ValueError("捕获段由入轨约束确定方向和制动")
    result[-1]["altitude_m"] = spec["goal"]["altitude_m"]
    if command.get("auto_route") is True:
        raise ValueError("自动选站不接受预填的航线")
    spec.update(route=result, auto_route=False, scan=command.get("command")=="flight.transfer_windows",
                flexibility=bounded(command.get("flex_days",45.),"日期调整范围",0.,180.))


def legs_at(flight, spec, route, times):
    bodies = spec["bodies"]
    states = [rel(flight,k,"sun",t) for k,t in zip([spec["primary"]]+[l["id"] for l in route],times)]
    legs = []
    for i, ((p,v),(q,w)) in enumerate(zip(states,states[1:])):
        a,b = lambert(p,q,np.cross(p,v),times[i+1]-times[i],bodies["sun"]["mu"])
        legs.append((a-v,b-w))
    turns = []
    for i, leg in enumerate(route[:-1]):
        obj = bodies[leg["id"]]
        event = turn(legs[i][1],legs[i+1][0],obj["mu"],obj["radius"]+leg["altitude_m"])
        if "boost_m_s" in leg:
            vp = math.sqrt(event["in_m_s"]**2+2*obj["mu"]/max(obj["radius"],event["radius_m"]))
            event["mismatch_m_s"] = event["out_m_s"]-math.sqrt(
                event["in_m_s"]**2+2*vp*leg["boost_m_s"]+leg["boost_m_s"]**2)
        turns.append(event)
    return legs,turns


def optimize(flight,spec,route,start):
    """Couple adjacent legs. Locked arrival dates and the end date stay fixed."""
    base = np.r_[0.,np.cumsum([s["days"] for s in route])]
    free = [i+1 for i,s in enumerate(route[:-1]) if not s["locked"] and spec["flexibility"]]
    if start+base[-1]*DAY+spec["goal"].get("period_s",7200.)>spec["end_s"]:
        raise ValueError("航程和到达复核超出本局星历")
    def evaluate(x):
        if min(np.diff(x))<.5:
            raise ValueError("相遇顺序冲突")
        legs,events = legs_at(flight,spec,route,start+x*DAY)
        errors = np.array([e["mismatch_m_s"] for e in events]+
                          [max(0.,e["turn_deg"]-e["limit_deg"])*200. for e in events])
        return errors,legs,events
    x = base.copy()
    error,legs,events = evaluate(x)
    for _ in range(9 if free else 0):
        if length(error)<.01:
            break
        jac = np.array([(evaluate(x+d)[0]-evaluate(x-d)[0])/.02
                        for d in np.eye(len(x))[free]*.01]).T
        step = np.linalg.lstsq(jac,-error,rcond=1.e-9)[0]
        for f in (1.,.5,.25,.1,.04):
            trial = x.copy()
            trial[free] = np.clip(x[free]+step*f,base[free]-spec["flexibility"],base[free]+spec["flexibility"])
            try:
                r,a,b = evaluate(trial)
            except (ArithmeticError,ValueError):
                continue
            if length(r)<length(error):
                x,error,legs,events = trial,r,a,b
                break
        else:
            break
    for i,e in enumerate(events):
        if e["turn_deg"]>e["limit_deg"]+1.e-5:
            raise ValueError(f"第 {i+1} 站 {route[i]['id']} 所需转角 {e['turn_deg']:.2f}° 超过允许的 {e['limit_deg']:.2f}°")
        if e["radius_m"]-spec["bodies"][route[i]["id"]]["radius"]>1.e10:
            raise ValueError("飞掠过远，不能作为有效的引力借力点")
    primary = spec["bodies"][spec["primary"]]
    p,_ = rel(flight,spec["body_id"],spec["primary"],float(flight.sim.t))
    g = primary["mu"]/length(p)
    dv = math.sqrt(length(legs[0][0])**2+2*g)-math.sqrt(g)
    dv += sum(abs(e["mismatch_m_s"]) for e in events)+sum(r.get("boost_m_s",0.) for r in route)
    goal = spec["goal"]
    if goal["arrival_kind"]=="capture":
        obj = spec["bodies"][route[-1]["id"]]
        gm = obj["mu"]/(obj["radius"]+goal["altitude_m"])
        dv += abs(math.sqrt(length(legs[-1][1])**2+2*gm)-math.sqrt(2*(goal["energy_m2_s2"]+gm)))
    return dict(route=route,days=x[1:].tolist(),events=events,estimate_m_s=dv,
                residual_m_s=length(error)), legs


def search(flight, spec, start):
    if not spec["auto_route"]:
        return [optimize(flight, spec, spec["route"], start)]
    from .route_search import search_planets
    return search_planets(flight, spec, start)
