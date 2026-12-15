"""Isolated direct-transfer shooting with the same finite engines and IAS15 as Flight."""
from __future__ import annotations

import math

import numpy as np

from the_orbit_game.maneuvers.burn_fit import burn_timing
from the_orbit_game.maneuvers.model import Direction, G0, ManeuverError, Plan, Segment
from the_orbit_game.maneuvers.preview import PredictionCache, restore
from .flight_steering import Steering
from .flight_window import lambert
from .gravity_assist import MOONS, PLANETS, route_input
from .transfer_geometry import (DAY, TARGETS, approach_axes, arrival_spec, asymptotic_velocity, elements,
                                bounded, length, orbit_velocity, planet_leg, rel, unit, window_rows)


def request_for(world, command):
    resume = command.get("resume_tour") is True
    if resume:
        from copy import deepcopy
        if not world.tour_goal or command["command"]!="flight.transfer":
            raise ValueError("没有可继续修正的已确认航线")
        remainder = [deepcopy(e) for e in world.tour_goal["encounters"] if e["time_s"]>world.time_s]
        if not remainder or remainder[0]["time_s"]-world.time_s<.5*DAY+30.:
            raise ValueError("下一站不足半天，不能再安排远航修正")
        remainder[0].pop("resonance",None)
        remainder[0]["days"] = (remainder[0]["time_s"]-world.time_s-30.)/DAY
        command = {**command, **world.tour_goal, "route":remainder, "replan":True, "auto_route":False}
    body = command["body_id"]
    target = command["target_body_id"]
    primary = world.bodies[body]["primary"]
    chained = "route" in command or command.get("auto_route") is True
    origins = PLANETS if chained else ("earth",)
    valid = (MOONS if primary=="jupiter" else (*PLANETS, "moon") if primary=="earth" else PLANETS) if chained else TARGETS
    if (not world.paused or not world.can_maneuver(body) or body not in world.flight.crafts
            or primary not in origins
            or target not in valid or target not in world.bodies):
        raise ValueError("请暂停，选择停泊轨道上的本船和同系统的有效目标")
    if not world.expedition:
        raise ManeuverError("time_coverage", "请进入远航关卡以取得长期星历")
    craft = world.flight.crafts[body]
    hardware = world.bodies[body]
    goal = arrival_spec(command, world.bodies[target], hardware["extent"])
    if craft.fuel_mass_kg <= goal["reserve_kg"]:
        raise ValueError("可用燃料不足")
    correction = bounded(command.get("correction_fraction", .6 if chained or target != "moon" else 0.), "修正比例", 0., .9)
    if correction != 0:
        correction = bounded(correction, "途中修正比例", .1, .9)
    if correction and goal["arrival_kind"] == "return":
        raise ValueError("自由返回仅允许一次地月注入")
    active = world.flight.executions.get(body)
    replanning = command.get("replan") is True
    if replanning and (command["command"] != "flight.transfer" or not correction):
        raise ValueError("途中重算需要启用修正节点")
    if body in world.flight.replacements or (not replanning and active and active.status in ("scheduled", "running")):
        raise ValueError("请先完成当前计划或明确中止后再规划")
    if replanning and (not active or active.status != "running" or
                       any(active.active(t) for t in (world.time_s, world.time_s+30.)) or
                       any(world.time_s <= active.start_time_s+s.start_s <= world.time_s+30.
                           for s in active.plan.segments)):
        raise ValueError("途中重算仅在已点火的计划滑行段可用，未来 30 秒内须无点火")
    spec = dict(body_id=body, primary=primary, bodies={k:dict(mu=v["mu"], radius=v["radius"],primary=v["primary"])
                for k, v in world.bodies.items() if not v["ship"]}, goal=goal,
                thrust=hardware["thrust_n"], isp=hardware["isp_s"],
                mass=craft.dry_mass_kg+craft.fuel_mass_kg, fuel=craft.fuel_mass_kg,
                correction=correction, replan=replanning,
                steering=world.steering_initial(body, world.time_s+(30. if replanning else 0.)), end_s=world.end_s)
    if chained:
        if not correction:
            raise ValueError("多站远航需要途中修正，请设置修正比例")
        if resume:
            spec["resume_dates"] = [e["time_s"] for e in remainder]
            spec["replan"] = False
        if command.get("auto_route") is True:
            from .route_search import constraints
            constraints(command, spec, world.time_s)
        else:
            route_input(command, spec)
        spec["replan"] = replanning
        return spec
    for name, lo in (("wait_days", 0.), ("flight_days", .5)):
        axis = command[name]
        if command["command"] == "flight.transfer":
            spec[name] = bounded(axis, name, lo, 730.)
        else:
            if not isinstance(axis, list) or not 1 <= len(axis) <= 21:
                raise ValueError("远航窗口每轴需要 1 至 21 个时刻")
            spec[name] = [bounded(x, name, lo, 730.) for x in axis]
    if command["command"] == "flight.transfer" and spec["wait_days"] > 0.:
        raise ValueError("请先暂停步进至出发窗口，再从实况轨道求解")
    return spec


def validate_transfer(world, command):
    """Validate a possibly edited proposal. Never trust the optimizer's success flag."""
    from the_orbit_game.maneuvers.model import parse_plan
    raw = command["constraint"]
    body = command["body_id"]
    hw = world.bodies[body]
    target = command["target_body_id"]
    tour = "encounters" in raw
    if (not world.expedition or hw["primary"] not in (PLANETS if tour else ("earth",))
            or (not tour and target not in TARGETS) or target not in world.bodies
            or "burn_fit" in command or "port_mm_s" in command or command.get("source") == "cli"):
        raise ValueError("远航需要本机长时场景、有效目标与持续推力节点")
    g = arrival_spec(raw, world.bodies[target], hw["extent"])
    epoch = world.time_s
    replacing = command.get("replace_active", False)
    if (not isinstance(replacing, bool) or raw.get("replan") is not replacing
            or command["effective_time_s"] != epoch+(30. if replacing else 0.)):
        raise ValueError("修正边界与本次航线不符")
    start = bounded(raw["departure_s"], "出发时刻", epoch, world.end_s)
    at = bounded(raw["arrival_s"], "到达时刻", start+1., world.end_s)
    plan = parse_plan(command["plan"])
    if g["arrival_kind"]=="capture" and abs(command["effective_time_s"]+plan.duration_s-at)>1.e-5:
        raise ValueError("入轨关机时刻须与到达时刻一致")
    if any(n.kind != "burn" or n.direction.mode != "vector" or n.isp_s != hw["isp_s"]
           or any(force > hw["thrust_n"] for _, force in n.thrust_curve) for n in plan.segments):
        raise ValueError("远航须使用本船额定范围内的惯性方向持续点火")
    if replacing:
        old = world.flight.executions.get(body)
        if (not old or old.status != "running" or old.active(epoch) or old.active(epoch+30.) or
                any(epoch <= old.start_time_s+s.start_s <= epoch+30. for s in old.plan.segments)):
            raise ValueError("请在已点火的计划滑行期间重新规划")
    if tour:
        from .tour_review import validate_encounters
        if replacing and not world.tour_goal:
            raise ValueError("没有可修正的已确认航线")
        validate_encounters(world,raw,g,plan,command["effective_time_s"],at)
    elif command["effective_time_s"]+plan.duration_s > at+max(1.e-6,8*math.ulp(at)):
        raise ValueError("点火须在到达前完成")
    if not tour and g["arrival_kind"] != "capture" and command["effective_time_s"]+plan.duration_s >= at-60.:
        raise ValueError("飞掠前须结束点火并滑行通过近心点")
    if g["arrival_kind"] == "return":
        if replacing or len(plan.segments) != 1 or epoch+plan.duration_s > start+1800.:
            raise ValueError("自由返回只允许一次出发点火")
        g["return_s"] = bounded(raw["return_s"], "返回时刻", at+DAY, min(world.end_s, at+6*DAY))
    end = g.get("return_s",at) + (1800. if "return_s" in g else g.get("period_s",7200.))
    if end > world.end_s or epoch+command["horizon_s"] < end-1.e-5:
        raise ValueError("预览须包含完整的到达复核区间")
    command["constraint"] = dict(g, departure_s=start, arrival_s=at, review_end_s=end, replan=replacing,
                                 context_revision=raw["context_revision"], epoch_s=epoch)
    command.update(reference_body_id=hw["primary"], horizon_s=end-epoch, samples=8192)


def review_times(start, end, spec, plan, epoch):
    """Bound IPC independently of the cruise duration. Refine every encounter and burn."""
    times = {start, end, spec["arrival_s"]}
    def span(a,b,n):
        a, b = max(a,start), min(b,end)
        if a < b:
            times.update(map(float,np.linspace(a,b,n)))

    events = spec.get("encounters",[])
    span(start,end,1800 if events else 2400)
    span(start,spec["departure_s"]+14400.,560)
    for n in plan.segments:
        span(epoch+n.start_s,epoch+n.end_s,32)
    for event in events:
        at = event["time_s"]
        times.add(at)
        span(at-2*DAY,at+2*DAY,101)
        span(at-7200.,at+7200.,201)
        span(at-600.,at+600.,61)
    for at in (() if events else (spec["arrival_s"],spec.get("return_s"))):
        if at is not None:
            span(at-21600.,at+21600.,1001)
            span(at-1800.,at+1800.,601)
    if spec["arrival_kind"] == "capture":
        span(spec["arrival_s"],end,1300)
        span(end-7200.,end,401)
    if len(times)>8192:
        raise ValueError("远航复核点数超限")
    return sorted(times)


def encounter_knots(sampler, ship, start, stop, knot_dt, extents):
    """Refine unplanned close passages before the native trajectory is released.

    Cruise display intervals can span hours. Inspect every accepted IAS15
    interval and Rail knot, retaining both endpoints near any body. These
    samples supplement the ordinary full-scene Jolt review, never replace it.
    """
    intervals = sampler.core.trajectory_intervals()
    knots = np.arange((math.floor(start/knot_dt)+1)*knot_dt, stop, knot_dt)
    times = np.unique(np.r_[start, intervals[:,1], knots, stop])
    times = times[(times>=start)&(times<=stop)]
    player = sampler.body_ids.index(ship)
    radii = np.array([extents[ship]+extents[key] for key in sampler.body_ids])
    radii[player] = -math.inf
    rows = sampler.sample_trajectory(times)
    relative = rows-rows[:,player:player+1]
    # Allow for motion during a knot interval at either endpoint. An
    # unresolved close passage cannot silently exceed the sample budget.
    speed = np.linalg.norm(relative[:,:,3:],axis=2)
    distance = np.linalg.norm(relative[:,:,:3],axis=2)
    close = distance <= radii[None,:]*3.+speed*knot_dt*2.
    near = np.any(close,axis=1)
    near[1:] |= near[:-1].copy()
    near[:-1] |= near[1:].copy()
    return times[near]


def review_arrival(world, preview, command, grid, report):
    from .flight_window import sample_preview
    from .native_review import closest
    spec = command["constraint"]
    ship, target = command["body_id"], spec["target_body_id"]
    at = spec["arrival_s"]
    failures = report["failures"]
    times = grid.times
    if times[-1]+1.e-5 < spec["review_end_s"] or not times[0] <= at <= times[-1]:
        raise ValueError("远航预览覆盖不足")
    center = world.bodies[target]
    delta = np.subtract(sample_preview(preview, ship, at, "right"),
                        sample_preview(preview, target, at, "right")).reshape(2,3)
    result = elements(delta, center["mu"], center["radius"])
    own = grid.curves(ship)
    report["arrival"] = result
    report["arrival_kind"] = kind = spec["arrival_kind"]
    for ref in (target,command.get("reference_body_id","earth")):
        near, t = closest(own-grid.curves(ref), times, times[0], times[-1])
        if near <= world.bodies[ref]["radius"]+world.bodies[ship]["extent"]:
            failures.append(f"{ref} 沿途净空不足")
        if ref == target:
            report.update(encounter_altitude_m=near-center["radius"], closest_s=t)
    if report["delta_v_m_s"] > spec["budget_m_s"]:
        failures.append("累计 Δv 超出上限")
    if spec.get("encounters"):
        from .tour_review import check_passes
        check_passes(world,preview,command,grid,report)
    if abs(result["altitude_m"]-spec["altitude_m"]) > 5000.:
        failures.append("到达高度偏差超过 5 km")
    if kind == "capture":
        if result["energy_m2_s2"] >= 0 or result["periapsis_m"] <= world.bodies[ship]["extent"]:
            failures.append("到达轨道未被捕获或近心点净空不足")
        for key,limit,label in (("energy_m2_s2", max(1.,abs(spec["energy_m2_s2"])*.001),"比能"),
                                ("inclination_deg",.05,"倾角"),("path_angle_deg",.05,"路径角")):
            result[key+"_error"] = result[key]-spec[key]
            if abs(result[key+"_error"])>limit:
                failures.append(f"入轨{label}超差")
        last = np.subtract(sample_preview(preview,ship,times[-1]),sample_preview(preview,target,times[-1]))
        if elements(last.reshape(2,3),center["mu"],center["radius"])["energy_m2_s2"] >= 0:
            failures.append("一个目标周期后已脱离束缚")
    else:
        if (abs(report["closest_s"]-at)>60. or
                abs(report["encounter_altitude_m"]-spec["altitude_m"])>5000.):
            failures.append("最近点时刻或高度超差")
        if kind == "return":
            near, t = closest(own-grid.curves("earth"), times, at, times[-1])
            report.update(earth_altitude_m=near-world.bodies["earth"]["radius"], return_s=t)
            if abs(t-spec["return_s"])>120. or abs(report["earth_altitude_m"]-spec["earth_altitude_m"])>5000.:
                failures.append("返回地球的近地点时刻或高度超差")


def evaluate(snapshot, spec):
    cache = PredictionCache()
    try:
        flight, _ = restore(snapshot, cache)
        if "route" in spec or spec.get("auto_route"):
            from .flight_tour import evaluate_tour
            return evaluate_tour(snapshot,spec,cache,flight)
        if isinstance(spec["wait_days"], list):
            return window_rows(flight, spec)
        return Shooter(snapshot, spec, cache).solve(flight)
    finally:
        cache.close()


def correct(guess, evaluate, tolerance, step, iterations=14):
    """Damped Newton on normalized residuals. Never accept a non-improving update."""
    x = guess.copy()
    error = evaluate(x)
    for _ in range(iterations):
        cost = length(error)
        if cost <= tolerance:
            break
        # At large epochs a sub-ULP change in ignition time corrupts the
        # finite difference of the arrival state. Use a larger probe for
        # injection, while a late correction can resolve much finer changes.
        dx = np.broadcast_to(step, x.shape)
        columns = [(evaluate(x+d)-error)/h for d,h in zip(np.diag(dx),dx)]
        update = np.linalg.lstsq(np.array(columns).T, -error, rcond=1.e-11)[0]
        for factor in (1., .5, .25, .125, .0625, .03125):
            trial = x+factor*update
            try:
                result = evaluate(trial)
            except (ManeuverError, ArithmeticError):
                continue
            if np.isfinite(result).all() and length(result) < cost:
                x, error = trial, result
                break
        else:
            break
    return x, error


class Shooter:
    def __init__(self, snapshot, spec, cache):
        self.snapshot, self.spec, self.cache = snapshot, spec, cache
        self.epoch = snapshot["time_s"]
        self.goal = spec["goal"]
        self.body, self.target = spec["body_id"], self.goal["target_body_id"]
        self.mu = spec["bodies"][self.target]["mu"]
        self.origin = spec.get("primary","earth")
        self.origin_mu = spec["bodies"][self.origin]["mu"]
        self.rp = spec["bodies"][self.target]["radius"]+self.goal["altitude_m"]
        self.wait = spec["wait_days"]*DAY
        self.start = self.epoch+self.wait
        self.tof = spec["flight_days"]*DAY
        self.kind = self.goal["arrival_kind"]
        self.limit = spec["end_s"]
        self.calls = 0
        self.prefix = None
        self.replan = spec["replan"]

    def launch(self, flight):
        """Choose an injection direction from the actual plane and phase of the parking orbit."""
        r, v = rel(flight, self.body, self.origin, self.start)
        a = 1./(2/length(r)-length(v)**2/self.origin_mu)
        if not 0 < a < 1.e10:
            raise ValueError("当前飞船不在可用的停泊轨道")
        period = min(12*DAY,math.tau*math.sqrt(a**3/self.origin_mu))
        best = None
        for delay in np.linspace(600., 600.+period, 73):
            at = self.start+float(delay)
            if at+self.tof >= self.limit:
                break
            flight.advance(at)
            r, v = rel(flight, self.body, self.origin, at)
            try:
                if self.target == "moon":
                    moon, w = rel(flight, self.target, "earth", at+self.tof)
                    dep, arr = lambert(r, moon, np.cross(r, v), self.tof, self.origin_mu)
                    incoming = arr-w
                else:
                    excess, incoming = planet_leg(flight, self.target, at, at+self.tof,
                                                   self.spec["bodies"]["sun"]["mu"], self.origin)
                    dep = asymptotic_velocity(r, excess, self.origin_mu)
                cost = length(dep-v)
                if best is None or cost < best[0]:
                    best = cost, at, dep-v, incoming
            except (ArithmeticError, ValueError):
                continue
        if best is None:
            raise ValueError("没有足够的出发窗口或有效的离去方向")
        _, self.depart, dv, incoming = best
        self.arrive = self.depart+self.tof
        return dv, incoming

    def plan(self, x):
        # All node offsets refer to the original, still-paused authority.
        mass = self.spec["mass"]
        thrust, isp = self.spec["thrust"], self.spec["isp"]
        nodes = []
        vectors = list(x.reshape(-1,3))
        if self.prefix is not None:
            vectors.insert(0, self.prefix)
        for j, delta in enumerate(vectors):
            duration, centre = burn_timing(mass, isp, thrust, length(delta))
            if j == 0 and not self.replan:
                label, at = "injection", self.depart-centre
            elif (self.replan and j == 0) or (self.prefix is not None and j == 1):
                label, at = "correction", self.correct_at-centre
            else:
                label, at = "insertion", self.arrive-duration
            mass -= thrust*duration/(isp*G0)
            if at < (self.start if not nodes else self.epoch+nodes[-1].end_s) or mass < self.spec["mass"]-self.spec["fuel"]:
                raise ManeuverError("insufficient_fuel", "燃料或点火时间不足，请换窗口")
            nodes.append(Segment(label, "burn", at-self.epoch, duration, isp,
                                 Direction("vector", vector=tuple(map(float, unit(delta)))),
                                 ((0.,thrust),(duration,thrust))))
        return Plan("transfer", "远航", 1, self.body, tuple(nodes), self.snapshot["units"].frame)

    def trial(self, x, when, ref=None):
        self.calls += 1
        plan = self.plan(x)
        f, _ = restore(self.initial, self.cache)
        f.schedule(plan, self.epoch)
        f.advance(when)
        return rel(f, self.body, ref or self.target, when)

    def free_return(self, x):
        """One TLI only. Target both apsides, then find Earth's radial velocity zero."""
        earth = self.spec["bodies"]["earth"]["radius"]
        if self.arrive+6*DAY > self.limit:
            raise ValueError("星历不足以覆盖月球自由返回")

        def errors(y):
            r, v = self.trial(y, self.arrive)
            state = self.trial(y, sample, "earth")
            peri = elements(state, self.origin_mu, earth)["periapsis_m"]
            return np.array([length(r)-self.rp, r@unit(v), (peri-self.goal["earth_altitude_m"])/40])

        sample = self.arrive+DAY
        for _ in range(3):
            x, residual = correct(x, errors, 1., .0001, 16)
            if length(residual) > 100.:
                raise ValueError("自由返回未收敛，请调整飞行时间或返回高度")
            lo = self.arrive+DAY
            hi = self.arrive+6*DAY
            for _ in range(22):
                mid = (lo+hi)*.5
                r,v = self.trial(x, mid, "earth")
                if r@v < 0:
                    lo = mid
                else:
                    hi = mid
            sample = (lo+hi)*.5
            if abs(length(r)-earth-self.goal["earth_altitude_m"]) < 500.:
                return x, sample
        raise ValueError("未找到符合高度的回程近地点，请改选窗口")

    def intercept(self, x, incoming, sign):
        u, q = approach_axes(incoming, self.mu, self.rp, sign)
        v = length(incoming)
        a = self.mu/v**2
        e = 1.+self.rp/a
        # First aim upstream on the incoming hyperbola. Taking the solve
        # directly to closest approach would amplify the initial timing miss.
        for stage, lead in enumerate((min(self.tof*.08, 2*DAY), min(3600., self.tof*.03), 0.)):
            mean = lead*v/a
            anomaly = math.asinh(mean/e)
            for _ in range(10):
                anomaly -= (e*math.sinh(anomaly)-anomaly-mean)/(e*math.cosh(anomaly)-1)
            desired = a*((e-math.cosh(anomaly))*u-math.sqrt(e*e-1)*math.sinh(anomaly)*q)
            x, error = correct(x, lambda y: self.trial(y,self.arrive-lead)[0]-desired,
                               max(2.,lead*.1), self.probe(10000. if stage == 0 else 100.))
            if stage == 0 and self.spec["correction"] and not self.replan:
                self.prefix = x
                x = unit(q)*.01
        if length(error) > 2000.:
            raise ValueError(f"未收敛到近飞点，残差 {length(error)/1000:.2f} km，请调整窗口")
        return x, u, q

    def probe(self, displacement):
        return max(3.e-5 if self.prefix is None and not self.replan else 0., min(.003, displacement/self.tof))

    def solve(self, flight):
        if self.start+self.tof+self.goal.get("period_s",7200.) > self.limit:
            raise ManeuverError("time_coverage", "到达或复核时间超出星历")
        self.initial = self.snapshot
        if self.replan:
            self.epoch += 30.
            flight.advance(self.epoch)
            flight.abort(self.body)
            self.start = self.depart = self.epoch
            self.arrive = self.epoch+self.tof
            if self.arrive >= self.limit:
                raise ValueError("剩余航程超过星历")
            self.initial = dict(flight.snapshot(), rail=self.snapshot["rail"])
            flight.advance(self.arrive-min(self.tof*.08, 2*DAY))
            incoming = rel(flight, self.body, self.target, float(flight.sim.t))[1]
            dv = unit(incoming)*.01
        else:
            dv, incoming = self.launch(flight)
        self.correct_at = self.depart+self.tof*self.spec["correction"]
        sign = -1 if self.kind == "return" or self.goal.get("inclination_deg", 0.) > 90 else 1
        x, u, q = self.intercept(dv, incoming, sign)
        end = self.arrive+self.goal.get("period_s", 7200.)
        if self.kind == "return":
            x, back = self.free_return(x)
            self.goal["return_s"] = back
            end = back + 1800.
        if self.kind == "flyby":
            normal = np.cross(u,q)
            def flyby(y):
                p,v = self.trial(y,self.arrive)
                return np.array([length(p)-self.rp, p@unit(v), p@normal])
            x,error = correct(x,flyby,5.,min(.001, self.probe(100.)))
            if length(error)>1000.:
                raise ValueError("飞掠时刻或高度未收敛，请改选窗口")
        if self.kind == "capture":
            aim = orbit_velocity(self.goal, u, q, self.mu, self.rp)
            x = np.r_[x, aim-self.trial(x, self.arrive)[1]]

            def residual(y):
                p, v = self.trial(y, self.arrive)
                return np.r_[p-self.rp*u, (v-aim)*500.]
            x, error = correct(x, residual, 10., np.repeat([min(.001,self.probe(50.)),.001],3))
            if length(error) > 500.:
                raise ValueError(f"未满足入轨状态，残差 {length(error):.1f}，请换窗口")
        plan = self.plan(x)
        fuel = plan.fuel_used(self.spec["fuel"], self.spec["mass"]-self.spec["fuel"])
        if (fuel+self.goal["reserve_kg"] > self.spec["fuel"]
                or plan.delivered_delta_v_m_s(self.spec["mass"]) > self.goal["budget_m_s"]):
            raise ValueError("持续推力所需 Δv 或燃料超出预算")
        Steering(self.spec["steering"], plan, self.spec["fuel"])
        if end > self.limit:
            raise ManeuverError("time_coverage", "没有足够星历复核后续轨道")
        return dict(segments=plan.to_dict()["segments"], fuel_kg=fuel, evaluations=self.calls,
                    constraint=dict(self.goal, epoch_s=self.snapshot["time_s"], context_revision=self.snapshot["context_revision"],
                                    replan=self.replan,
                                    departure_s=self.depart, arrival_s=self.arrive, review_end_s=end))
