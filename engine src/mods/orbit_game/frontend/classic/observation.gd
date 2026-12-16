extends RefCounted
## FP64 state and osculating two-body diagnostics. All entries in an
## observation come from one frame or one selected prediction branch.
const Sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Frames=preload("res://mods/orbit_game/frontend/classic/relative_plot.gd")


static func dot(a,b) -> float:
	return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]


static func length(a) -> float:
	return sqrt(dot(a,a))


static func cross(a,b) -> PackedFloat64Array:
	return Frames.cross(a,b)


static func angle(a,b,h) -> float:
	return fposmod(atan2(dot(cross(a,b),h)/length(h),dot(a,b)),TAU)


static func orbit(state:PackedFloat64Array,mu:float,mass) -> Dictionary:
	if state.size()!=6 or mu<=0.:
		return {}
	var r:=state.slice(0,3)
	var v:=state.slice(3,6)
	var distance:=length(r)
	if distance<=0.:
		return {}
	var kinetic:=.5*dot(v,v)
	var potential:=-mu/distance
	var specific:=kinetic+potential
	var energy:={"specific_kinetic_j_kg":kinetic,"specific_potential_j_kg":potential,
		"specific_orbital_j_kg":specific,"orbital_j":specific*mass if mass!=null else null}
	var h:=cross(r,v)
	var mag:=length(h)
	if mag<=1.e-14:
		return {"energy":energy}
	var ecc:=cross(v,h)
	for i in 3:
		ecc[i]=ecc[i]/mu-r[i]/distance
	var e:=length(ecc)
	var node:=PackedFloat64Array([-h[1],h[0],0.])
	var tilt:=length(node)>mag*1.e-10
	var elliptic:=e<1. and specific<0.
	var a:=0. if specific==0. else -mu/(2.*specific)
	var elements:={"a_m":a if specific!=0. else null,"e":e,"i_rad":acos(clampf(h[2]/mag,-1.,1.)),
		"node_longitude_rad":fposmod(atan2(node[1],node[0]),TAU) if tilt else null,
		"argp_rad":angle(node,ecc,h) if tilt and e>1.e-10 else null,
		"true_anomaly_rad":angle(ecc,r,h) if e>1.e-10 else null,
		"periapsis_radius_m":mag*mag/mu/(1.+e),
		"apoapsis_radius_m":a*(1.+e) if elliptic else null,
		"period_s":TAU*sqrt(a*a*a/mu) if elliptic else null}
	return {"energy":energy,"elements":elements}


static func row(m,id:String,ref:String) -> PackedFloat64Array:
	var t:float=m.review.time()
	if is_finite(t):
		var data:Dictionary=m.review.tracks_for(m.feed,m.review.branch,ref,id,t)
		data=Sampling.with_point(data,id,m.feed.lagrange.points)
		return Sampling.relative(data,id,ref,t,m.review.side,1.,m.feed.inertial_shift)
	var result:PackedFloat64Array=m.feed.displacement(id,ref)
	result.append_array(m.feed.displacement(id,ref,true))
	return result


static func mass_at(m,id:String):
	var body:Dictionary=m.feed.bodies.get(id,{})
	if body.is_empty():
		return null
	var t:float=m.review.time()
	if not is_finite(t):
		return float(m.game.api.header.mass_kg[int(body.idx)])
	# Mass samples are right limits. Never borrow a live balance or
	# interpolate across an impulse when inspecting the incoming side.
	var index:int=m.times.bsearch(t)
	if index>=m.times.size() or m.times[index]!=t or m.review.side!="right":
		return null
	if id==m.pilot and (m.review.branch=="draft" or (m.review.branch=="base" and m.review.draft.is_empty())):
		if index<m.forecast_fuel.size():
			return float(body.tags.dry_kg)+float(m.forecast_fuel[index])
	elif m.review.branch=="base" and m.review.draft.is_empty():
		var masses:PackedFloat64Array=m.feed.tracks.get(id,{}).get("mass_kg",PackedFloat64Array())
		if index<masses.size():
			return masses[index]
	return null


static func read(m,id:String,origin:String,primary:String) -> Dictionary:
	var feed=m.feed
	if not m.known(id) or (origin!="" and not m.known(origin)) or (primary!="" and not feed.slots.has(primary)):
		return {}
	var state:=row(m,id,origin)
	if state.size()!=6:
		return {}
	var predicted:=is_finite(m.review.time())
	var t:float=m.review.time() if predicted else feed.clock
	var item:={"body_id":id,"state":{"position_m":Array(state.slice(0,3)),"velocity_m_s":Array(state.slice(3,6))},
			"mass":{},"energy":{},"elements":{},"attitude":{},"issues":[]}
	var b:Dictionary=feed.bodies.get(id,{})
	var mass=mass_at(m,id)
	if not b.is_empty():
		if m.is_ship(id):
			var dry:=float(b.tags.dry_kg)
			item.mass={"dry_kg":dry,"fuel_kg":maxf(0.,mass-dry) if mass!=null else null}
			if not predicted:
				var pose:Dictionary=m.attitude(id)
				var q:Quaternion=Quaternion(pose.q[0],pose.q[1],pose.q[2],pose.q[3]).normalized()
				var goal:Quaternion=Quaternion(pose.goal[0],pose.goal[1],pose.goal[2],pose.goal[3]).normalized()
				item.attitude={"q_xyzw":pose.q,"target_q_xyzw":pose.goal if m.targets.has(id) else null,
					"angular_velocity_body_rad_s":pose.omega,"remaining_angle_rad":q.angle_to(goal) if m.targets.has(id) else null,
					"status":"跟踪" if m.tracked.has(id) else ("保持" if m.targets.has(id) else "自由")}
			else:
				item.issues.append({"field":"姿态","code":"该预测未提供"})
	if primary!="" and primary!=id:
		var gm:float=feed.info.G*(float(feed.bodies[primary].m)+float(b.get("m",0.)))
		var values:=orbit(row(m,id,primary),gm,mass)
		item.merge(values,true)
	if item.elements.is_empty():
		item.issues.append({"field":"轨道根数","code":"请选择有质量且不同的主星"})
	if m.plot.valid and m.plot.rotating:
		var frame:=row(m,m.plot.anchor,m.plot.primary)
		var pos:=Frames.components(frame,state.slice(0,3))
		var vel:=Frames.components(frame,state.slice(3,6))
		if not pos.is_empty() and not vel.is_empty():
			item.rtn={"position_m":Array(pos),"projected_velocity_m_s":Array(vel)}
	if not predicted and id==m.pilot and feed.frame.proximity.get("compatible",false):
		var pair:Dictionary=feed.frame.proximity
		item.port={"target_id":m.partner,"gap_m":pair.gap_m,"closing_m_s":pair.closing_m_s,
			"offset_m":pair.offset_m,"drift_m_s":pair.drift_m_s,"angle_deg":pair.angle_deg,"roll_deg":pair.roll_deg}
	return {"schema":"orbit_game.observation.v1","frame_seq":int(feed.frame.frame_sequence),"t_s":t,
		"paused":m.game.api.paused,"context_revision":feed.frame.context_revision,"axes":"XYZ",
		"source":"preview" if predicted else "live","branch":m.review.branch if predicted else "live",
		"origin_id":origin,"primary_id":primary,"bodies":[item]}
