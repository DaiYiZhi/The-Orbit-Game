extends RefCounted
## Display-only displacement from the unmodified forecast. Each meridian
## holds one thrust direction fixed in inertial space over the entire burn.
const Sampling = preload("res://flight/sampling.gd")
const Solar = preload("res://flight/solar.gd")
const Geo = preload("res://flight/geometry.gd")
const INK := Color("#a77754")
const LIT := Color("#ffc18c")
var tide = preload("res://flight/tidal_response.gd").new()
var caption := ""
var tooltip := ""
var start := 0.
var duration := 0.
var elapsed := 0.
var radius := 0.
var preview_offset := NAN
var apex := Vector3.INF
var center := Vector3.INF
var burn_s := 0.
var accel := 0.
var exhaust := 0.
var corrected := false
var extent := 0.


func reset() -> void:
	caption = ""
	tooltip = ""
	start = 0.
	duration = 0.
	elapsed = 0.
	radius = 0.
	preview_offset = NAN
	apex = Vector3.INF
	center = Vector3.INF
	corrected = false
	extent = 0.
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


func plan(chart, planner) -> bool:
	var m = chart.model
	var f = m.feed
	if not planner or not planner.visible or planner.quick or planner.pilot!=m.pilot or planner.nodes.is_empty():
		return unavailable("打开手动机动可估算首段位移")
	if planner.focus_index!=0 or not planner.fitted() or not is_instance_valid(planner.handles):
		return unavailable("请选择首个 Δv 节点并启用持续点火")
	if not planner.library.active().is_empty() or not planner.library.revision_of.is_empty():
		return unavailable("已有执行计划，无法单独估算首段")
	var node: Dictionary = planner.nodes[0]
	var fitted: bool = not planner.burn_fit.is_empty()
	var segments: Array = planner.burn_fit.plan.segments if fitted else planner.nodes
	var burn: Dictionary = segments[0]
	var craft: Dictionary = f.craft_status.get(m.pilot,{})
	var tags: Dictionary = f.bodies[m.pilot].get("tags",{})
	var dry = tags.get("dry_mass_kg",craft.get("dry_mass_kg"))
	var fuel = f.frame.get("fuel",{}).get(m.pilot,craft.get("fuel_mass_kg"))
	if dry==null or fuel==null:
		return unavailable("缺少本舰干质量或燃料")
	var thrust: float = burn.thrust_curve[0].thrust_n if fitted else planner.engine_thrust
	if not configure(dry+fuel,fuel,burn.isp_s,thrust,node.delta_v_m_s,burn.duration_s if fitted else 0.):
		return false
	var epoch: float = (planner.epoch if fitted else f.clock)+planner.library.delay
	start = epoch+burn.start_s
	if not fitted:
		# Match the fitter's acceleration-weighted centre for an isolated burn.
		var k: float = node.delta_v_m_s/exhaust
		var mean := .5+k/12.-k*k*k/720. if k<.001 else 1./(1.-exp(-k))-1./k
		start = maxf(epoch,start-burn_s*mean)
	if not is_finite(burn.start_s) or burn.start_s<0. or not is_finite(start) or start<f.clock:
		return unavailable("请检查点火时间")
	# A review group never crosses a forecast gap, an event or a lost
	# reference. Zoom, camera and the current cursor cannot change its bounds.
	for part in m.review.groups:
		if part.id==m.pilot and part.branch=="base" and part.times[0]<=start and start<part.times[-1]:
			duration = minf(600.,part.times[-1]-start)
			break
	if segments.size()>1:
		duration = minf(duration,epoch+segments[1].start_s-start)
	if duration<=0. or not is_finite(duration):
		return unavailable("原轨未覆盖点火后的时段")
	return true


func direction_for(model, node: Dictionary, t: float) -> Vector3:
	if node.direction.mode not in ["frame","vector"]:
		return Vector3.ZERO
	var a: Array = node.direction.vector
	var dir := Vector3(a[0],a[1],a[2]).normalized()
	if node.direction.mode=="frame":
		var f = model.feed
		var state := Sampling.relative(f.tracks,model.pilot,node.direction.reference_body_id,t,"left",f.scale,f.inertial_shift)
		if state.size()!=6:
			return Vector3.ZERO
		dir = Geo.rtn(Vector3(state[0],state[1],state[2]),Vector3(state[3],state[4],state[5]))*dir
	return dir


func draw(chart, geometry) -> bool:
	reset()
	var planner = chart.planner
	if not plan(chart,planner):
		return false
	var m = chart.model
	var t: float = m.review.time()-start
	elapsed = clampf(t,0.,duration) if is_finite(t) else duration
	apex = chart.sample_point(m.pilot,start,"right","base")
	center = chart.sample_point(m.pilot,start+elapsed,"left","base")
	if not apex.is_finite() or not center.is_finite():
		return unavailable("缺少原轨样本")
	corrected = tide.setup(m,start,duration,radius_at)
	var fitted: bool = not planner.burn_fit.is_empty()
	var node: Dictionary = planner.burn_fit.plan.segments[0] if fitted else planner.nodes[0]
	var dir := direction_for(m,node,start if fitted else m.feed.clock+planner.library.delay+node.start_s)
	if not fitted and planner.burn_mode=="nose":
		dir = Vector3.ZERO
	radius = radius_at(elapsed)
	var shape := section(m,elapsed)
	extent = (shape*dir).length() if dir.is_finite() and not dir.is_zero_approx() else radius
	if fitted:
		var a: PackedFloat64Array = m.plot.sample(m,m.pilot,start+elapsed,"left","draft")
		var b: PackedFloat64Array = m.plot.sample(m,m.pilot,start+elapsed,"left","base")
		if a.size()>=3 and b.size()>=3:
			preview_offset = Vector3(a[0]-b[0],a[1]-b[1],a[2]-b[2]).length()
	var phase := "燃烧" if elapsed<burn_s-1.e-8 else "滑行"
	caption = "点火 +%.3f s    %s %s"%[elapsed,"估算" if not dir.is_zero_approx() else "自由位移",Solar.distance(extent)]
	if is_finite(preview_offset):
		caption += "    预览 "+Solar.distance(preview_offset)
	caption += "\n初始 %.3f m/s²    燃烧 %.3f s    "%[accel,burn_s]+("含主星引力差" if corrected else "未计引力差")
	var current_accel := accel/(1.-elapsed*accel/exhaust) if phase=="燃烧" else 0.
	if is_finite(t) and (t<0. or t>duration+.000001):
		caption += "\n尚未点火，显示起点" if t<0. else "\n已到估算末端"
	else:
		caption += "\n%s    推力加速度 %.4f m/s²"%[phase,current_accel]
	tooltip = ("拟合点火" if fitted else "预估点火")+" T+%.3f s，显示至点火后 %.2f s。"%[start,duration]
	tooltip += "\n截面以原轨为中心，按恒推力、变质量、固定惯性方向估算，关机后滑行。"
	tooltip += "\n不包含转向与其他天体的引力差。预览读数为同刻持续点火预览与原轨的距离。"
	var lines := []
	for i in 6:
		lines.append(PackedVector3Array([apex]))
	var times := PackedFloat64Array()
	for i in range(1,25):
		times.append(duration*(i/24.))
	for extra in [burn_s*.5,burn_s,elapsed]:
		if extra>0. and extra<duration and not times.has(extra):
			times.append(extra)
	times.sort()
	for dt in times:
		var p: Vector3 = chart.sample_point(m.pilot,start+dt,"left","base")
		if not p.is_finite():
			return unavailable("缺少原轨样本")
		var axes := section(m,dt)
		for j in 6:
			lines[j].append(p+axes[j%3]*(1. if j<3 else -1.))
	for line in lines:
		chart.path(line,Vector3.ZERO,INK,true,1.)
	if elapsed<duration:
		rings(chart,geometry,chart.sample_point(m.pilot,start+duration,"left","base"),section(m,duration),false)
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
	field.caption(p+Vector2(0,-18),"点火 +%.1f s   ≈ %s"%[elapsed,Solar.distance(extent)],LIT,12,true,field.overlay)
