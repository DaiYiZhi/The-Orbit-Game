"""Continuous IAS15 replay with finite manoeuvres between gravity encounters."""
from __future__ import annotations

from copy import deepcopy
import math
import numpy as np

from the_orbit_game.maneuvers.burn_fit import burn_timing
from the_orbit_game.maneuvers.model import Direction, G0, MAX_SEGMENTS, ManeuverError, Plan, Segment, parse_plan
from the_orbit_game.maneuvers.preview import restore
from .flight_steering import Steering
from .flight_transfer import Shooter, correct
from .flight_window import lambert
from .gravity_assist import aim, flyby_state, optimize, search
from .tour_clock import next_stop
from .transfer_geometry import DAY, approach_axes, length, orbit_velocity, rel, unit


def evaluate_tour(snapshot,spec,cache,flight):
    """Only a complete finite-burn candidate can reach the draft editor."""
    if spec["primary"]=="jupiter" and spec["auto_route"]:
        return automatic_satellites(snapshot,spec,cache,flight)
    if spec["primary"]=="jupiter" and spec["scan"]:
        return satellite_options(snapshot,spec,cache)
    if spec["primary"]=="jupiter" or spec["goal"]["target_body_id"]=="moon" or spec["replan"]:
        if spec["scan"]:
            raise ValueError("月球借力直接用指定航段求解")
        return Tour(snapshot,spec,cache).solve()
    options = search(flight,spec,snapshot["time_s"]+3000.)
    if spec["scan"]:
        rows = []
        seen = set()
        for item,_ in options:
            ids = tuple(s["id"] for s in item["route"])
            if ids not in seen:
                rows.append(dict(item,flex_days=spec["flexibility"]))
                seen.add(ids)
            if len(rows)>=8:
                break
        return dict(routes=rows,considered=len(options),edges_examined=rows[0].get("edges_examined",0))
    reason = ""
    # Retain distinct sequences as well as different date windows. Otherwise
    # every expensive propagation can be spent on the same failed branch.
    shortlist = []
    sequences = set()
    for item,_ in options:
        keys = tuple(stop["id"] for stop in item["route"])
        if keys not in sequences:
            shortlist.append(item)
            sequences.add(keys)
    shortlist.extend(item for item,_ in options if item not in shortlist)
    for item in shortlist[:5]:
        try:
            out = Tour(snapshot,dict(spec,route=deepcopy(item["route"])),cache).solve()
            if "edges_examined" in item:
                out["edges_examined"] = item["edges_examined"]
            return out
        except (ArithmeticError,ValueError) as exc:
            reason = reason or str(exc)
    raise ValueError(reason)


def automatic_satellites(snapshot,spec,cache,flight):
    """Build moon and resonance choices from the available satellites and periods."""
    from .route_search import score
    target = spec["goal"]["target_body_id"]
    now = snapshot["time_s"]
    gm = spec["bodies"]["jupiter"]["mu"]
    periods = {key:period(flight,key,gm,now)/DAY for key in set(spec["pool"])|{target}}
    low, high = spec["low"],spec["high"]
    # Allocate times from the local periods, independent of epoch.
    candidates = []
    r,v = rel(flight,spec["body_id"],"jupiter",now)
    speed = {k:(math.tau*gm/(duration*DAY))**(1/3) for k,duration in periods.items()}
    departure_cost = {}
    # Grow a bounded beam instead of materializing every satellite permutation.
    # Each fitted leg needs at least one departure burn and one correction.
    prefixes = [(0., ())]
    for depth in range(min(spec["assist_limit"]+1, MAX_SEGMENTS//2)):
        if depth:
            expanded = [(cost + (abs(speed[path[-1]]-speed[key]) if path else 0.), (*path,key))
                        for cost,path in prefixes for key in spec["pool"]]
            prefixes = sorted(expanded)[:64] if len(expanded)>64 else expanded
        if not prefixes:
            break
        if depth<spec["assist_min"]:
            continue
        for _,prefix in prefixes:
            keys = (*prefix,target)
            for ratio in ((1,1),(2,1),(3,2)) if any(a==b for a,b in zip(keys,keys[1:])) else (None,):
                route = []
                for j,key in enumerate(keys):
                    item = dict(id=key,altitude_m=spec["min_alt"]+5000.,locked=False)
                    if j and key==keys[j-1]:
                        item.update(resonance=list(ratio),days=periods[key]*ratio[0])
                    elif j:
                        # Half of a minimum-energy ellipse between moon radii.
                        a = (periods[key]**(2/3)+periods[keys[j-1]]**(2/3))/2.
                        item["days"] = .5*a**1.5
                    route.append(item)
                route[-1]["altitude_m"] = spec["goal"]["altitude_m"]
                rest = sum(s["days"] for s in route[1:])
                lower = max(.1, low-rest)
                upper = high-rest
                if upper<lower:
                    continue
                for fraction in (.24,.35,.19,.5):
                    dt = min(upper,max(lower,periods[keys[0]]*fraction))
                    legs = [dict(route[0],days=dt),*route[1:]]
                    # Cache identical launch arcs shared by later branches.
                    # A circular speed difference ranks transfers between
                    # shells. The actual maneuver cost comes from IAS15.
                    first = keys[0],dt
                    if first not in departure_cost:
                        q,_ = rel(flight,keys[0],"jupiter",now+dt*DAY)
                        try:
                            vel,_ = lambert(r,q,np.cross(r,v),dt*DAY,gm)
                            departure_cost[first] = length(vel-v)
                        except (ValueError,ArithmeticError):
                            departure_cost[first] = math.inf
                    if not math.isfinite(departure_cost[first]):
                        continue
                    metric = departure_cost[first]+sum(abs(speed[a]-speed[b]) for a,b in zip(keys,keys[1:]))
                    candidates.append((score(metric,dt+rest,spec),keys,legs))
    candidates.sort(key=lambda item:item[0])
    by_path = {}
    for _,keys,route in candidates:
        by_path.setdefault(keys,[]).append(route)
    # Bound work by trial count and keep different numbers of encounters.
    # Share the 16 trial slots across depths before retrying the same depth.
    # Otherwise short paths alone can fill the queue before a long tour is seen.
    groups = {}
    for keys,variants in by_path.items():
        groups.setdefault(len(keys),[]).append(variants)
    depths = sorted(groups)
    if len(depths)>16:
        depths = [depths[i] for i in np.linspace(0,len(depths)-1,16,dtype=int)]
    ordered = [groups[size][i][rank] for rank in range(4) for i in range(3)
               for size in depths if i<len(groups[size]) and rank<len(groups[size][i])]
    options = []
    tried = 0
    for route in ordered[:16]:
        tried += 1
        try:
            out = Tour(snapshot,dict(spec,route=deepcopy(route)),cache).solve()
        except (ValueError,ArithmeticError):
            continue
        goal = out["constraint"]
        days = (goal["arrival_s"]-goal["departure_s"])/DAY
        if not low-1.e-7<=days<=high+1.e-7:
            continue
        options.append((score(out["delta_v_m_s"],days,spec),out,route,days))
        if len(options)>=(5 if spec["scan"] else 3) and tried>=min(len(ordered),5):
            break
    if not options:
        raise ValueError(f"尝试了 {tried} 条木卫航线，未找到满足高度、燃料和时间的候选")
    options.sort(key=lambda item:item[0])
    if not spec["scan"]:
        return options[0][1]
    return dict(considered=tried,routes=[
        dict(route=route,days=days,events=[],estimate_m_s=out["delta_v_m_s"],fuel_kg=out["fuel_kg"])
        for _,out,route,days in options])


def satellite_options(snapshot,spec,cache):
    """Compare finite-thrust resonant returns and free legs within a bounded search."""
    base = spec["route"]
    candidates = [deepcopy(base)]
    for factor in (.8,1.2):
        route = deepcopy(base)
        route[0]["days"] = max(.1,route[0]["days"]*factor)
        candidates.append(route)
    for i in range(1,len(base)):
        if base[i]["id"]==base[i-1]["id"]:
            for ratio in ([1,1],[2,1],[3,2]):
                if ratio==base[i].get("resonance"):
                    continue
                route = deepcopy(base)
                route[i]["resonance"] = ratio
                candidates.append(route)
        else:
            for factor in (.75,1.25):
                route = deepcopy(base)
                route[i]["days"] = max(.1,route[i]["days"]*factor)
                candidates.append(route)
    options = []
    for route in candidates[:8]:
        try:
            out = Tour(snapshot,dict(spec,route=deepcopy(route)),cache).solve()
            options.append(dict(route=route,events=[],estimate_m_s=out["delta_v_m_s"],
                                days=(out["constraint"]["arrival_s"]-snapshot["time_s"])/DAY,
                                fuel_kg=out["fuel_kg"]))
        except (ValueError,ArithmeticError):
            continue
    if not options:
        raise ValueError("本轮没有收敛的木卫巡游，请减少站数或换用较短的共振周期")
    return dict(routes=sorted(options,key=lambda item:item["fuel_kg"]),considered=min(8,len(candidates)))


def incoming_position(u, q, mu, rp, excess, lead):
    """Hyperbolic guess only. Every comparison propagates the full gravity model."""
    a = mu/excess**2
    e = 1.+rp/a
    m = lead*excess/a
    h = math.asinh(m/e)
    for _ in range(12):
        h -= (e*math.sinh(h)-h-m)/(e*math.cosh(h)-1)
    return a*((e-math.cosh(h))*u-math.sqrt(e*e-1)*math.sinh(h)*q)


def period(flight, moon, mu, at):
    r,v = rel(flight,moon,"jupiter",at)
    a = 1/(2/length(r)-v@v/mu)
    return math.tau*math.sqrt(a**3/mu)


def resonance_angle(incoming, moon_state, gm, mu, radius, seconds):
    """Select the clock angle whose outgoing jovicentric energy gives the requested period."""
    p,v = moon_state
    target = -.5*(math.tau*gm/seconds)**(2/3)
    def mismatch(theta):
        u,q = aim(incoming, mu, radius, theta)
        k = 1/(1+radius*length(incoming)**2/mu)
        out = v+length(incoming)*(q*math.sqrt(1-k*k)-u*k)
        return .5*float(out@out)-gm/length(p)-target
    zero,opposite = mismatch(0.),mismatch(math.pi)
    center = .5*(zero+opposite)
    a,b = zero-center,mismatch(.5*math.pi)-center
    phase = math.atan2(b,a)
    delta = math.acos(max(-1.,min(1.,-center/max(1.e-9,math.hypot(a,b)))))
    return min((math.remainder(phase+d,math.tau) for d in (delta,-delta)),key=abs)


class Tour:
    def __init__(self, snapshot, spec, cache):
        self.snapshot,self.spec,self.cache = snapshot,spec,cache
        self.replacing = spec["replan"]
        self.epoch = snapshot["time_s"]+(30. if self.replacing else 0.)
        self.flight,_ = restore(snapshot,cache)
        self.body = spec["body_id"]
        self.primary = spec["primary"]
        self.bodies = spec["bodies"]
        self.goal = spec["goal"]
        self.route = spec["route"]
        self.nodes = []
        self.mass = spec["mass"]
        self.calls = 0
        self.encounters = []
        self.summary = {}

    def plan(self, extra=()):
        if self.replacing:
            old = self.snapshot["executions"][self.body].plan
            return Plan(old.id,old.name,old.revision+1,self.body,tuple(self.nodes)+tuple(extra),old.scene_frame)
        return Plan(f"tour-{self.epoch:.6f}", "引力巡游", 1, self.body, tuple(self.nodes)+tuple(extra),
                    self.snapshot["units"].frame)

    def burn(self, label, time, dv, mass, edge="center"):
        thrust,isp = self.spec["thrust"],self.spec["isp"]
        dt,center = burn_timing(mass,isp,thrust,length(dv))
        # Retain timing resolution at multi-year epochs. Throttle small
        # corrections over a fixed interval to keep the same total impulse.
        if dt<2. and label.startswith(("TCM-","DSM-","retarget","trim-")):
            thrust *= dt/2.
            center *= 2./dt
            dt = 2.
        at = time-self.epoch-{"center":center,"left":0.,"right":dt}[edge]
        mass -= thrust*dt/(G0*isp)
        if mass < self.spec["mass"]-self.spec["fuel"]+self.goal["reserve_kg"]:
            raise ManeuverError("insufficient_fuel", f"{label} 需要的推进剂超出可用余量，请调整窗口或高度")
        if at<0 or self.nodes and at<self.nodes[-1].end_s:
            raise ManeuverError("overlap","点火时间不足")
        node = Segment(label,"burn",at,dt,isp,Direction("vector",vector=tuple(map(float,unit(dv)))),
                       ((0.,thrust),(dt,thrust)))
        return node,mass

    def replay(self, t, extra=()):
        self.calls += 1
        flight,_ = restore(self.snapshot,self.cache)
        plan = self.plan(extra)
        if plan.segments:
            # Match the two normalizations at command admission and restore.
            flight.schedule(parse_plan(parse_plan(plan.to_dict()).to_dict()),self.epoch,replace=self.replacing)
        while True:
            until = next_stop(self.snapshot["time_s"], float(flight.sim.t), t, self.dates)
            if until>=t:
                break
            flight.advance(until)
        flight.advance(t)
        return flight

    def initialize(self):
        """Choose the parking-orbit injection, preserving the physical phase."""
        first = self.route[0]
        self.jovian = self.primary=="jupiter"
        if self.replacing:
            self.dates = self.spec["resume_dates"]
            self.depart = self.epoch
            early = self.dates[0]-min(.075*(self.dates[0]-self.epoch),4*DAY)
            self.flight.advance(early)
            incoming = rel(self.flight,self.body,first["id"],early)[1]
            return unit(incoming)*.01, incoming
        if self.jovian:
            return self.satellite_launch()
        if first["id"]!="moon":
            self.summary,self.legs = optimize(self.flight,self.spec,self.route,self.epoch+3000.)
            first_days = self.summary["days"][0]
        else:
            first_days = first["days"]
        model = Shooter(self.snapshot,dict(self.spec,wait_days=0.,flight_days=first_days,
                        goal=dict(self.goal,target_body_id=first["id"])),self.cache)
        dv,incoming = model.launch(self.flight)
        self.depart = model.depart
        if first["id"]!="moon":
            self.summary,self.legs = optimize(self.flight,self.spec,self.route,self.depart)
            self.dates = [self.depart+d*DAY for d in self.summary["days"]]
            for i,link in enumerate(self.summary["events"]):
                obj = self.bodies[self.route[i]["id"]]
                self.route[i]["altitude_m"] = link["radius_m"]-obj["radius"]
                self.route[i].setdefault("b_angle_deg",link["b_angle_deg"])
            incoming = self.legs[0][1]
        else:
            self.dates = [model.arrive]
        return dv,incoming

    def satellite_launch(self):
        moon = self.route[0]["id"]
        mu = self.bodies["jupiter"]["mu"]
        f = self.flight
        p,v = rel(f,self.body,"jupiter",self.epoch)
        a = 1/(2/length(p)-v@v/mu)
        if a<=0:
            raise ValueError("需要先进入木星束缚轨道")
        parking = math.tau*math.sqrt(a**3/mu)
        duration = self.route[0]["days"]*DAY
        best = None
        for wait in np.linspace(600.,min(parking, 12*DAY),101):
            t = self.epoch+float(wait)
            if t+duration>=self.spec["end_s"]:
                break
            f.advance(t)
            p,v = rel(f,self.body,"jupiter",t)
            r,w = rel(f,moon,"jupiter",t+duration)
            try:
                departure,arrival = lambert(p,r,np.cross(p,v),duration,mu)
            except (ValueError,ArithmeticError):
                continue
            dv = departure-v
            if best is None or length(dv)<best[0]:
                best = length(dv),t,dv,arrival-w
        if not best:
            raise ValueError("木星系统未找到可行出发相位")
        _,self.depart,dv,incoming = best
        self.dates = []
        t = self.depart
        for item in self.route:
            if "resonance" in item:
                n,m = item["resonance"]
                t += n*period(f,item["id"],mu,t)
            else:
                t += item["days"]*DAY
            self.dates.append(t)
            if t>=self.spec["end_s"]:
                raise ValueError("木卫巡游超出星历")
        return dv,incoming

    def set_control(self, label, at):
        self.label,self.control = label,at

    def trial(self, x, t):
        node,mass = self.burn(self.label,self.control,x[:3],self.mass)
        extra = [node]
        if len(x)==6:
            last,_ = self.burn("insertion",self.arrive,x[3:],mass,"right")
            extra.append(last)
        return rel(self.replay(t,extra),self.body,self.target,t)

    def accept(self, vector):
        node,self.mass = self.burn(self.label,self.control,vector,self.mass)
        self.nodes.append(node)

    def course(self,i):
        # Re-aim after leaving the previous encounter. Any mismatch is paid
        # with a real, explicitly timed deep-space burn.
        previous = self.dates[i-1]
        elapsed = self.arrive-previous
        self.set_control(f"DSM-{i+1}",previous+elapsed*(.09 if self.jovian else .045))
        f = self.replay(self.control)
        ref = "jupiter" if self.jovian else "sun"
        p,v = rel(f,self.body,ref,self.control)
        q,w = rel(f,self.target,ref,self.arrive)
        if self.jovian and "resonance" in self.route[i]:
            _,m = self.route[i]["resonance"]
            a = (self.bodies[ref]["mu"]*(elapsed/(math.tau*m))**2)**(1/3)
            speed = math.sqrt(self.bodies[ref]["mu"]*(2/length(p)-1/a))
            # Start on the desired resonance. A later correction removes the
            # remaining error due to finite passage time and moon motion.
            return unit(v)*(speed-length(v)+.001), self.last_v
        dep,arr = lambert(p,q,np.cross(p,v),self.arrive-self.control,self.bodies[ref]["mu"])
        return dep-v,arr-w

    def geometry(self,i,incoming):
        item = self.route[i]
        if self.capture:
            return approach_axes(incoming,self.mu,self.rp,1 if self.goal["inclination_deg"]<=90 else -1)
        if "b_angle_deg" not in item:
            if self.jovian and i+1<len(self.route) and "resonance" in self.route[i+1]:
                ratio = self.route[i+1]["resonance"]
                angle = resonance_angle(incoming,rel(self.flight,self.target,"jupiter",self.arrive),
                    self.bodies["jupiter"]["mu"],self.mu,self.rp,(self.dates[i+1]-self.arrive)/ratio[1])
                item["b_angle_deg"] = math.degrees(angle)
            else:
                item["b_angle_deg"] = 0.
        return aim(incoming,self.mu,self.rp,math.radians(item["b_angle_deg"]))

    def encounter(self,i,x,incoming):
        u,q = self.geometry(i,incoming)
        span = self.arrive-(self.depart if i==0 else self.dates[i-1])
        lead = min(span*.075,4*DAY)
        for stage,early in enumerate((lead,min(lead*.1,7200.),0.)):
            goal = incoming_position(u,q,self.mu,self.rp,length(incoming),early)
            probe = min(.01,(30000. if stage==0 else 1000.)/span)
            if stage==0 and not i:
                probe=max(probe,.0002)
            x,err = correct(x,lambda v:self.trial(v,self.arrive-early)[0]-goal,
                            max(2.,early*.08),probe,12)
            if stage==0:
                self.accept(x)
                fraction = self.spec["correction"]
                when = self.arrive-span*(1-fraction)
                self.set_control(f"TCM-{i+1}",when)
                x = q*.01
        if span>100*DAY and length(err)>50.:
            # A late trim avoids mapping a tiny ignition rounding error
            # through the entire remaining coast. Include it in the ledger.
            self.accept(x)
            remaining = min(2*DAY,(self.arrive-self.control)*.25)
            self.set_control(f"trim-{i+1}",self.arrive-remaining)
            x,err = correct(q*.001,lambda y:self.trial(y,self.arrive)[0]-self.rp*u,2.,.0005)
            span = remaining
        if length(err)>max(2000.,self.rp*.005):
            raise ValueError(f"目标偏差 {length(err)*.001:.2f} km，请调整本段天数")
        probe = min(.0005,150./span)
        if self.capture:
            target_v = orbit_velocity(self.goal,u,q,self.mu,self.rp)
            def insert(y):
                p,v = self.trial(y,self.arrive)
                return np.r_[p-u*self.rp,(v-target_v)*500.]
            x,err = correct(np.r_[x,target_v-self.trial(x,self.arrive)[1]],insert,10.,
                            np.repeat([probe,.001],3))
            if length(err)>500.:
                raise ValueError("入轨轨道未收敛")
            self.accept(x[:3])
            node,self.mass = self.burn("insertion",self.arrive,x[3:],self.mass,"right")
            self.nodes.append(node)
            return
        theta = self.route[i]["b_angle_deg"]
        def flyby(y):
            state = self.trial(y,self.arrive)
            p,v = state
            az = flyby_state(state,self.mu)["b_angle_deg"]
            return np.array([length(p)-self.rp,p@unit(v),self.rp*math.radians(math.remainder(az-theta,360.))])
        x,err = correct(x,flyby,4.,probe)
        if length(err)>1000.:
            raise ValueError(f"B 平面未收敛，误差 {length(err):.1f} m")
        self.accept(x)
        p,v = rel(self.replay(self.arrive),self.body,self.target,self.arrive)
        self.last_v = v
        if power:=self.route[i].get("boost_m_s"):
            node,self.mass = self.burn(f"boost-{i+1}",self.arrive+1.,unit(v)*power,self.mass,"left")
            self.nodes.append(node)

    def solve(self):
        floors = [stage["altitude_m"] for stage in self.route]
        dv,incoming = self.initialize()
        end = self.dates[-1]+self.goal.get("period_s",7200.)
        if end>self.spec["end_s"]:
            raise ValueError("星历不足以复核末站")
        for i,item in enumerate(self.route):
            self.target = item["id"]
            obj = self.bodies[self.target]
            self.mu = obj["mu"]
            self.rp = obj["radius"]+item["altitude_m"]
            self.arrive = self.dates[i]
            self.capture = i==len(self.route)-1 and self.goal["arrival_kind"]=="capture"
            try:
                if i==0:
                    if self.replacing:
                        self.set_control("retarget",self.epoch+600.)
                    else:
                        self.set_control("injection",self.depart)
                else:
                    dv,incoming = self.course(i)
                self.encounter(i,dv,incoming)
            except (ValueError,ArithmeticError) as exc:
                raise ValueError(f"第 {i+1} 站 {self.target} · {exc}") from exc
            previous = self.depart if not i else self.dates[i-1]
            encounter = dict(item,time_s=self.arrive,days=(self.arrive-previous)/DAY)
            if i<len(self.route)-1 and not self.replacing and (not self.jovian or self.spec["auto_route"]):
                encounter["min_altitude_m"] = self.spec["min_alt"] if self.jovian else floors[i]
            self.encounters.append(encounter)
        plan = self.plan()
        Steering(self.spec["steering"],plan,self.spec["fuel"])
        dv = plan.delivered_delta_v_m_s(self.spec["mass"])
        if dv>self.goal["budget_m_s"]:
            raise ValueError("全程累计 Δv 超出预算")
        return dict(segments=plan.to_dict()["segments"],evaluations=self.calls,
                    delta_v_m_s=dv,fuel_kg=self.spec["mass"]-self.mass,
                    constraint=dict(self.goal,epoch_s=self.snapshot["time_s"],context_revision=self.snapshot["context_revision"],
                                    replan=self.replacing,departure_s=self.depart,arrival_s=self.arrive,
                                    review_end_s=end,encounters=self.encounters))
