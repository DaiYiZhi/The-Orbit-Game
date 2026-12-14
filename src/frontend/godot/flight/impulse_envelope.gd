extends RefCounted
## Display-only displacement from the unmodified forecast. Each meridian
## holds one thrust direction fixed in inertial space over the entire burn.
const Solar = preload("res://flight/solar.gd")
const INK := Color("#a77754")
const LIT := Color("#ffc18c")
var tide = preload("res://flight/tidal_response.gd").new()
var caption := ""
var tooltip := ""
var start := 0.
var duration := 0.
var elapsed := 0.
var radius := 0.
var ship_id := ""
var remaining_dv := 0.
var apex := Vector3.INF
var center := Vector3.INF
var burn_s := 0.
var accel := 0.
var exhaust := 0.
var corrected := false


func reset() -> void:
	caption = ""
	tooltip = ""
	start = 0.
	duration = 0.
	elapsed = 0.
	radius = 0.
	ship_id = ""
	remaining_dv = 0.
	apex = Vector3.INF
	center = Vector3.INF
	corrected = false
	burn_s = 0.
	accel = 0.
	exhaust = 0.


func unavailable(reason: String) -> bool:
	caption = reason
	return false


func configure(mass: float, fuel: float, isp: float, thrust: float, dv: float, actual_seconds := 0.) -> bool:
	burn_s = 0.
	if not is_finite(mass) or not is_finite(fuel) or mass<=fuel or fuel<0.:
		return unavailable("缺少本舰干质量或燃料")
	if not is_finite(thrust) or not is_finite(isp) or thrust<=0. or isp<=0.:
		return unavailable("请设置正推力和比冲")
	if not is_finite(dv) or dv<=0. or not is_finite(actual_seconds) or actual_seconds<0.:
		return unavailable("需要有效 Δv 和燃烧时长")
	exhaust = 9.80665*isp
	accel = thrust/mass
	var k := dv/exhaust
	var fraction := k*(1.-k*.5+k*k/6.) if k<.0001 else 1.-exp(-k)
	var seconds := actual_seconds if actual_seconds>0. else fraction*exhaust/accel
	if not is_finite(seconds) or seconds<=0. or seconds*thrust/exhaust>fuel+1.e-9 or seconds*accel>=exhaust:
		return unavailable("燃料不足，无法完成该次燃烧")
	burn_s = seconds
	return true


func radius_at(t: float) -> float:
	# Integrate F / (m0 - F t / ve) twice, then coast at the cutoff speed.
	# Series avoid cancellation for tiny elapsed times and small impulses.
	if t<=0. or burn_s<=0.:
		return 0.
	var u := minf(t,burn_s)
	var x := u*accel/exhaust
	var speed := exhaust*(x*(1.+x*(.5+x/3.)) if x<.0001 else -log(1.-x))
	var drift := accel*u*u*(.5+x*(1./6.+x/12.)) if x<.0001 else exhaust*u*(1.-(1.-x)*speed/(exhaust*x))
	return drift+speed*(t-u)


func capacity(m, ship: String) -> bool:
	var f = m.feed
	var tags: Dictionary = f.bodies.get(ship,{}).get("tags",{})
	var live: Dictionary = f.frame.get("pilot_performance",{})
	if live.get("body_id")!=ship:
		live = {}
	var craft: Dictionary = f.craft_status.get(ship,{})
	var dry = live.get("dry_mass_kg",tags.get("dry_mass_kg",craft.get("dry_mass_kg")))
	var fuel = live.get("fuel_mass_kg",f.frame.get("fuel",{}).get(ship,craft.get("fuel_mass_kg")))
	var thrust = tags.get("thrust_n")
	var isp = tags.get("isp_s")
	if f.frame.get("attitudes",{}).get(ship,{}).get("locked_to") or not live.get("can_maneuver",true):
		return unavailable(ship+" 当前无法独立机动")
	if dry==null or fuel==null or not is_finite(dry) or not is_finite(fuel) or dry<=0. or fuel<0.:
		return unavailable(ship+" 缺少质量或燃料数据")
	if fuel<=0.:
		return unavailable(ship+" 推进剂已耗尽")
	if thrust==null or isp==null or thrust<=0. or isp<=0.:
		return unavailable(ship+" 无可用主机或比冲数据")
	var mass: float = dry+fuel
	var max_accel = live.get("max_acceleration_m_s2",thrust/mass)
	var ve: float = 9.80665*isp
	var budget = live.get("remaining_delta_v_m_s",ve*log(mass/dry))
	var full_time = live.get("full_thrust_duration_s",fuel*ve/thrust)
	if max_accel==null or budget==null or full_time==null or max_accel<=0. or budget<=0. or full_time<=0.:
		return unavailable(ship+" 没有剩余机动能力")
	if not is_finite(max_accel) or not is_finite(budget) or not is_finite(full_time) or not is_finite(ve):
		return unavailable(ship+" 性能参数不可用")
	# Bound both the available impulse and the propellant supply. Current
	# hardware and fuel are independent of editor inputs and draft tracks.
	var force: float = minf(thrust,max_accel*mass)
	remaining_dv = minf(budget,ve*log(mass/dry))
	if not configure(mass,fuel,isp,force,remaining_dv):
		return false
	burn_s = minf(burn_s,minf(full_time,fuel*ve/force))
	return true


func plan(chart) -> bool:
	var m = chart.model
	var f = m.feed
	ship_id = m.analysis_ship()
	if ship_id=="":
		return unavailable("选择或聚焦一艘航天器即可查看可达范围")
	if not f.metric:
		return unavailable("需要米制单位与推进性能")
	if not capacity(m,ship_id):
		return false
	# KIN1 display smoothing may trail the first forecast knot. Use the
	# authoritative epoch of the fuel sample, never a draft node time.
	start = f.clock
	var source: Dictionary = m.plot.projection(m,ship_id,"base")
	if source.is_empty():
		return unavailable("等待 "+ship_id+" 和参考系的积分预测")
	duration = minf(m.plot.reach_seconds,m.horizon)
	for track in source.supports:
		if track.is_empty():
			continue
		var samples: PackedFloat64Array = track.a
		if samples.is_empty() or samples[0]>start:
			return unavailable("等待同刻预测样本")
		duration = minf(duration,samples[-int(track.stride)]-start)
		for gap in track.get("gaps",[]):
			if gap[1]>start:
				duration = minf(duration,gap[0]-start)
	if duration<=0. or not is_finite(duration):
		return unavailable("当前无连续预测可供估算")
	return true


func draw(chart, geometry) -> bool:
	reset()
	if not plan(chart):
		return false
	var m = chart.model
	var t: float = m.review.time()-start
	elapsed = clampf(t,0.,duration) if is_finite(t) else duration
	apex = chart.sample_point(ship_id,start,"right","base")
	center = chart.sample_point(ship_id,start+elapsed,"left","base")
	if not apex.is_finite() or not center.is_finite():
		return unavailable("缺少基线样本")
	corrected = tide.setup(m,ship_id,start,duration,radius_at)
	radius = radius_at(elapsed)
	var shape := section(m,elapsed)
	var speed := -exhaust*log(1.-minf(elapsed,burn_s)*accel/exhaust)
	caption = "%s   满推 %.3f m/s²    剩余 Δv %.1f m/s"%[ship_id,accel,remaining_dv]
	caption += "\n+%.2f s    可用 Δv %.1f m/s    自由位移 %s"%[elapsed,minf(speed,remaining_dv),Solar.distance(radius)]
	caption += "\n满推上限 %.2f s    "%burn_s+("含主星引力差" if corrected else "未计引力差")
	if elapsed>=burn_s:
		caption += " · 已转滑行"
	if duration<m.plot.reach_seconds or (is_finite(t) and t>duration+.000001):
		caption += "\n显示至 +%.2f s"%duration
	tooltip = "从当前帧起，按现有推进剂、满推加速度和剩余 Δv 估算。\n按固定惯性方向满推，耗尽后滑行。自由位移只计推力。"
	tooltip += "\n以原预测为中心，忽略转向、计划占用、其他天体引力差与接触，仅供比较潜力。"
	var lines := []
	for i in 6:
		lines.append(PackedVector3Array([apex]))
	var times := PackedFloat64Array()
	for i in range(1,25):
		times.append(duration*(i/24.))
	for extra in [burn_s,elapsed]:
		if extra>0. and extra<duration and not times.has(extra):
			times.append(extra)
	times.sort()
	for dt in times:
		var p: Vector3 = chart.sample_point(ship_id,start+dt,"left","base")
		if not p.is_finite():
			return unavailable("基线样本中断")
		var axes := section(m,dt)
		for j in 6:
			lines[j].append(p+axes[j%3]*(1. if j<3 else -1.))
	for line in lines:
		chart.path(line,Vector3.ZERO,INK,true,1.)
	if elapsed<duration:
		rings(chart,geometry,chart.sample_point(ship_id,start+duration,"left","base"),section(m,duration),false)
	if elapsed>0.:
		rings(chart,geometry,center,shape,true)
	return true


func section(model, t: float) -> Basis:
	if corrected:
		return tide.shape(t)
	return model.plot.rotation_at(model,start+t,"left")*radius_at(t)


func rings(chart, geometry, origin: Vector3, axes: Basis, cursor: bool) -> void:
	for i in 3:
		geometry.ring(chart,origin,axes[i],axes[(i+1)%3],1.,LIT if cursor else INK,not cursor,1.35 if cursor else 1.)


func annotate(field) -> void:
	var p: Vector2 = field.near.anchor(center)
	if not field.get_rect_local().grow(-100.).has_point(p) or p.distance_to(field.near.anchor(apex))<110.:
		return
	field.caption(p+Vector2(0,-18),"可达 +%.1f s   ·   自由位移 %s"%[elapsed,Solar.distance(radius)],LIT,12,true,field.overlay)
