"""Check ordered gravity encounters against a fresh, event-aware IAS15 preview."""
from __future__ import annotations

import math
from copy import deepcopy
import numpy as np

from .flight_window import sample_preview
from .gravity_assist import flyby_state, route_input
from .transfer_geometry import bounded, elements, DAY
from .native_review import closest


def restore_precision(command,draft):
    """Restore only roundoff-sized differences from the last same-frame draft.

    A JSON float may move a few ULPs in Godot. At an early flyby those few
    ULPs can become kilometres on the last leg. Preserve all edited fields.
    """
    def matches(a,b):
        if isinstance(a,dict):
            return isinstance(b,dict) and a.keys()==b.keys() and all(matches(a[k],b[k]) for k in a)
        if isinstance(a,(tuple,list)):
            return isinstance(b,(tuple,list)) and len(a)==len(b) and all(matches(u,v) for u,v in zip(a,b))
        if type(a) in (float,int):
            return type(b) in (float,int) and abs(a-b)<=8*math.ulp(float(a))
        return a==b

    raw = command["constraint"]
    exact = draft["constraint"]
    if raw["tour_source"]!=exact["tour_source"]:
        return
    for key,value in exact.items():
        if matches(value,raw.get(key)):
            raw[key]=deepcopy(value)
    if matches(draft["segments"],command["plan"]["segments"]):
        command["plan"]["segments"] = deepcopy(draft["segments"])


def validate_encounters(world, raw, goal, plan, epoch, arrival):
    events = raw["encounters"]
    primary = world.bodies[plan.body_id]["primary"]
    spec = dict(primary=primary, goal=goal, bodies=world.bodies, replan=False)
    if raw.get("replan"):
        spec["resume_dates"] = True
    route_input(dict(route=events),spec)
    prev = raw["departure_s"]
    if not epoch<=prev<=epoch+12*DAY+600.:
        raise ValueError("请从当前停泊轨道规划")
    approved = set()
    for i,(site,event) in enumerate(zip(spec["route"],events)):
        t = bounded(event["time_s"],"飞掠时刻",prev+600.,world.end_s)
        if abs(t-prev-site["days"]*DAY)>.01:
            raise ValueError("航段天数与相遇时刻不一致")
        site["time_s"] = t
        if "min_altitude_m" in event:
            site["min_altitude_m"] = bounded(event["min_altitude_m"],"最低飞掠高度",100.,site["altitude_m"]+.01)
        prev = t
        if i==len(events)-1 and goal["arrival_kind"]=="capture":
            continue
        if "b_angle_deg" not in site:
            raise ValueError("缺少 B 平面瞄准角")
        boost = site.get("boost_m_s")
        for node in plan.segments:
            start = epoch+node.start_s
            finish = epoch+node.end_s
            if finish<t-60. or start>t+60.:
                continue
            if (not boost or node.id!=f"boost-{i+1}" or abs(start-t-1.)>.001 or finish>t+600.):
                raise ValueError("无动力飞掠区间不能点火")
            approved.add(node.id)
        if boost and f"boost-{i+1}" not in approved:
            raise ValueError("缺少已指定的近心点点火")
    if abs(prev-arrival)>.0001:
        raise ValueError("最后一次相遇与到达时间不符")
    if goal["arrival_kind"]!="capture" and epoch+plan.duration_s>arrival-60.:
        if plan.segments[-1].id not in approved:
            raise ValueError("最后飞掠后有多余节点")
    goal["encounters"] = spec["route"]


def check_passes(world,preview,command,grid,report):
    goal = command["constraint"]
    ship = command["body_id"]
    own = grid.curves(ship)
    times = grid.times
    rows = report["encounters"] = []
    bodies = world.bodies
    stages = goal["encounters"]
    for i,site in enumerate(stages):
        t,key = site["time_s"],site["id"]
        center = bodies[key]
        radius,gm = center["radius"],center["mu"]
        capture = i==len(stages)-1 and goal["arrival_kind"]=="capture"
        before = stages[i-1]["time_s"] if i else goal["departure_s"]
        after = stages[i+1]["time_s"] if i+1<len(stages) else times[-1]
        lo = max(t-2*DAY, .5*(t+before))
        hi = min(t+2*DAY, .5*(t+after))
        near,at = closest(own-grid.curves(key),times,lo,hi)
        row = dict(id=key,time_s=t,altitude_m=near-radius,closest_s=at)
        rows.append(row)
        if near<=radius+bodies[ship]["extent"]:
            report["failures"].append(f"第 {i+1} 站 {key} 净空不足")
        if near-radius < site.get("min_altitude_m",0.):
            report["failures"].append(f"第 {i+1} 站 {key} 低于最低飞掠高度")
        if capture:
            row["capture"] = True
            row["altitude_m"] = report["arrival"]["altitude_m"]
            row["closest_s"] = t
            continue

        def state(k,at):
            return np.subtract(sample_preview(preview,ship,at,"right"),
                               sample_preview(preview,k,at,"right")).reshape(2,3)
        if abs(near-radius-site["altitude_m"])>5000. or abs(at-t)>60.:
            report["failures"].append(f"第 {i+1} 站 {key} 高度或时刻超差")
        try:
            row.update(flyby_state(state(key,t),gm))
        except ValueError as exc:
            report["failures"].append(f"第 {i+1} 站 {key} · {exc}")
            continue
        if abs(math.remainder(row["b_angle_deg"]-site["b_angle_deg"],360.))>.15:
            report["failures"].append(f"第 {i+1} 站 {key} 飞掠侧或方位角超差")
        ref = center["primary"]
        if ref in preview["tracks_m"]:
            # Isolate the change around periapsis from neighbouring DSM/TCM
            # burns. A requested boost belongs to this encounter.
            for node in command["plan"]["segments"]:
                start = command["effective_time_s"]+node["start_s"]
                finish = start+node["duration_s"]
                if node["id"]!=f"boost-{i+1}":
                    if finish<t:
                        lo = max(lo,finish)
                    elif start>t:
                        hi = min(hi,start)
            mu = bodies[ref]["mu"]
            e1 = elements(state(ref,lo),mu,bodies[ref]["radius"])
            e2 = elements(state(ref,hi),mu,bodies[ref]["radius"])
            row.update(reference=ref,energy_change_m2_s2=e2["energy_m2_s2"]-e1["energy_m2_s2"],
                       departure_inclination_deg=e2["inclination_deg"])
        if "boost_m_s" in site:
            from the_orbit_game.maneuvers.model import G0,parse_plan
            craft = world.flight.crafts[ship]
            plan = parse_plan(command["plan"])
            mass = craft.dry_mass_kg+craft.fuel_mass_kg
            for node in plan.segments:
                after = mass-node.impulse_ns(node.duration_s)/(G0*node.isp_s)
                if node.id==f"boost-{i+1}":
                    row["boost_m_s"] = G0*node.isp_s*math.log(mass/after)
                    if abs(row["boost_m_s"]-site["boost_m_s"])>.01:
                        report["failures"].append(f"第 {i+1} 站近心点点火量不符")
                    outgoing = state(key,t)[1]
                    if np.dot(node.direction.vector,outgoing)<math.cos(math.radians(.15))*np.linalg.norm(outgoing):
                        report["failures"].append(f"第 {i+1} 站近心点点火方向不符")
                    break
                mass = after
        if "resonance" in site:
            n,m = site["resonance"]
            row.update(resonance=[n,m],return_days=(t-before)/DAY)
            # Count actual spacecraft and moon revolutions between two visits.
            for k,turns in ((ship,m),(key,n)):
                xyz = np.subtract(preview["tracks_m"][k],preview["tracks_m"]["jupiter"])
                sampled = xyz[(np.asarray(preview["times_s"])>=before)&(np.asarray(preview["times_s"])<=t)]
                phase = np.unwrap(np.arctan2(sampled[:,1],sampled[:,0]))
                actual = abs(phase[-1]-phase[0])/math.tau
                if k==ship:
                    row["ship_turns"] = float(actual)
                if abs(actual-turns)>.08:
                    report["failures"].append(f"第 {i+1} 站 {k} 实际绕行圈数与共振要求不符")
        if i==len(stages)-1:
            report.update(closest_s=at,encounter_altitude_m=near-radius)
