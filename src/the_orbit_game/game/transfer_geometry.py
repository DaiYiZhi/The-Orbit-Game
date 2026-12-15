"""SI transfer constraints and analytic guesses. Only REBOUND propagates the ship."""
from __future__ import annotations

import math
import numpy as np

from the_orbit_game.maneuvers.model import G0, number
from .flight_window import lambert

DAY = 86400.
TARGETS = ("moon", "mars", "venus", "mercury", "jupiter_barycenter")
Z = np.array([0., 0., 1.])


def length(x):
    return math.hypot(*x)


def unit(x):
    n = length(x)
    if not n:
        raise ValueError("轨道方向退化，请更换窗口")
    return x/n


def bounded(value, key, lo, hi):
    x = number(value, key)
    if not lo <= x <= hi:
        raise ValueError(f"{key} 应在 {lo:g} 至 {hi:g} 之间")
    return x


def elements(state, mu, radius):
    """Osculating elements at insertion, with no singular classical angles."""
    r, v = state
    d = length(r)
    h = np.cross(r, v)
    speed = length(v)
    energy = .5*speed**2-mu/d
    p = length(h)**2/mu
    e = math.hypot(p/d-1., float(r@v)*length(h)/(mu*d))
    return dict(altitude_m=d-radius, energy_m2_s2=energy, speed_m_s=speed,
                inclination_deg=math.degrees(math.atan2(length(h[:2]), h[2])),
                path_angle_deg=math.degrees(math.atan2(float(r@v), length(h))),
                periapsis_m=p/(1+e)-radius, apoapsis_m=-mu/energy-p/(1+e)-radius if energy < 0 else None)


def arrival_spec(raw, target, extent):
    kind = raw.get("arrival_kind", "capture")
    if kind not in ("capture", "flyby", "return"):
        raise ValueError("未知到达方式")
    if kind == "return" and target["id"] != "moon":
        raise ValueError("自由返回需要以月球为目标")
    mu, radius = target["mu"], target["radius"]
    alt = bounded(raw.get("altitude_m", 100000.), "到达高度 m", extent+1, 1.e10)
    r = radius + alt
    spec = dict(target_body_id=target["id"], altitude_m=alt, arrival_kind=kind,
                reserve_kg=number(raw.get("reserve_kg", 0.), "保留燃料", minimum=0.),
                budget_m_s=number(raw.get("budget_m_s", 20000.), "Δv 上限", minimum=0.))
    if kind == "return":
        spec["earth_altitude_m"] = bounded(raw.get("earth_altitude_m", 400000.), "返回近地点 m", extent+1, 2.e7)
    if kind != "capture":
        return spec
    energy = number(raw.get("energy_m2_s2", -mu/(2*r)), "目标比能")
    inc = bounded(raw.get("inclination_deg", 0.), "轨道倾角", 0., 180.)
    path = bounded(raw.get("path_angle_deg", 0.), "飞行路径角", -89., 89.)
    if not -mu/r < energy < 0:
        raise ValueError("入轨比能须为负，且在指定高度有正速度")
    speed = math.sqrt(2*(energy+mu/r))
    h = r*speed*math.cos(math.radians(path))
    e = math.sqrt(max(0., 1+2*energy*(h/mu)**2))
    if h*h/mu/(1+e)-radius <= extent:
        raise ValueError("比能和路径角会使近心点低于船体净空，请提高到达高度或调整比能")
    if -2*energy < (math.tau*mu/(730*DAY))**(2/3):
        raise ValueError("目标轨道周期超过星历覆盖")
    period = math.tau*mu/(-2*energy)**1.5
    return dict(spec, energy_m2_s2=energy, inclination_deg=inc, path_angle_deg=path, period_s=period)


def approach_axes(incoming, mu, r, sign):
    """Incoming asymptote meets the requested equatorial node at periapsis."""
    e = 1.+r*length(incoming)**2/mu
    s = unit(incoming)
    xy = length(s[:2])
    if xy < 1/e:
        raise ValueError("此窗口无法从目标赤道节点入轨")
    a = math.atan2(s[1], s[0])-sign*math.acos(1/(e*xy))
    u = np.array([math.cos(a), math.sin(a), 0.])
    return u, unit(s-u/e)


def orbit_velocity(goal, u, incoming_tangent, mu, radius):
    """At an equatorial node the two latitude directions have identical inclination."""
    i = math.radians(goal["inclination_deg"])
    gamma = math.radians(goal["path_angle_deg"])
    tangent = math.cos(i)*np.cross(Z, u)+math.copysign(math.sin(i), incoming_tangent[2])*Z
    speed = math.sqrt(2*(goal["energy_m2_s2"]+mu/radius))
    return speed*(math.cos(gamma)*tangent+math.sin(gamma)*u)


def asymptotic_velocity(r, excess, mu):
    """Kepler departure initial guess at the actual parking radius."""
    u, s = unit(r), unit(excess)
    c = float(u@s)
    normal = s-u*c
    q = length(normal)
    vs = length(excess)
    g = mu/length(r)
    vt = .5*(vs*q+math.sqrt((vs*q)**2+4*g*(1-c)))
    return (vs*c+g*q/vt)*u+vt*unit(normal)


def rel(flight, body, ref, t):
    return np.asarray(flight._orbital_state(body, ref, t))


def planet_leg(flight, target, t0, t1, mu, origin="earth"):
    p, v = rel(flight, origin, "sun", t0)
    q, w = rel(flight, target, "sun", t1)
    a, b = lambert(p, q, np.cross(p, v), t1-t0, mu)
    return a-v, b-w


def window_rows(flight, spec):
    """Departure delay and flight time form independent axes, both in days."""
    g = spec["goal"]
    target = g["target_body_id"]
    earth, goal = spec["bodies"]["earth"], spec["bodies"][target]
    epoch = float(flight.sim.t)
    r, v = rel(flight, spec["body_id"], "earth", epoch)
    r0, r1 = length(r), goal["radius"]+g["altitude_m"]
    v0 = math.sqrt(earth["mu"]/r0)
    cells = []
    for tof in spec["flight_days"]:
        row = []
        for wait in spec["wait_days"]:
            t0 = epoch+wait*DAY
            t1 = t0+tof*DAY
            cell = dict(wait_days=wait, flight_days=tof, status="coverage")
            row.append(cell)
            if t1+g.get("period_s", 7200.)+(6*DAY if g["arrival_kind"]=="return" else 0) > spec["end_s"]:
                continue
            try:
                if target == "moon":
                    moon, speed = rel(flight, target, "earth", t1)
                    # Constrain the coarse arc to a plausible departure phase.
                    u = unit(moon)
                    rguess = r0*(-.94*u-.34117444*unit(np.cross(np.cross(r, v), u)))
                    a, b = lambert(rguess, moon, np.cross(r, v), t1-t0, earth["mu"])
                    leave = length(a-v0*unit(np.cross(np.cross(r, v), rguess)))
                    incoming = b-speed
                else:
                    excess, incoming = planet_leg(flight, target, t0, t1, spec["bodies"]["sun"]["mu"])
                    leave = math.sqrt(length(excess)**2+2*v0**2)-v0
                brake = 0.
                if g["arrival_kind"]=="capture":
                    sign = 1 if g["inclination_deg"] <= 90 else -1
                    u, q = approach_axes(incoming, goal["mu"], r1, sign)
                    brake = length(orbit_velocity(g,u,q,goal["mu"],r1)-
                                   q*math.sqrt(length(incoming)**2+2*goal["mu"]/r1))
                dv = leave+brake
                fuel = -spec["mass"]*math.expm1(-dv/(G0*spec["isp"]))
                ok = dv<=g["budget_m_s"] and fuel+g["reserve_kg"]<=spec["fuel"]
                cell.update(status="estimate" if ok else "budget", delta_v_m_s=dv,
                            arrival_v_inf_m_s=length(incoming), fuel_kg=fuel)
            except (ValueError, ArithmeticError):
                cell["status"]="no_solution"
        cells.append(row)
    return dict(rows=cells)
