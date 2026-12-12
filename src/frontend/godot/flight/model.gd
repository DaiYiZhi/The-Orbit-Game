extends RefCounted
const Geo = preload("res://flight/geometry.gd")
const Stream = preload("res://flight/stream.gd")
signal changed
signal notice(value: String)
var feed = Stream.new()
var live := false
var mode := 0
var edit_pose := false
var grid := true
var inertial := false
var selected := ""
var reference := ""
var partner := ""
var pilot := ""
var burn_reference := ""
var review = preload("res://flight/review.gd").new()
var pending_point := ""
var pending_direction := Vector3.ZERO
var point_sequence := 0
var event_log := []
var instance := ""
var previous_ref := ""
var offset: float
var delta: float
var burn: Vector3
var solar = preload("res://flight/solar.gd").new()
# The exercise follows one pair from lunar orbit all the way to the mating plane.
# This constant frame places the port's +Z outward normal in inertial axes.
var port_frame: Basis
var port_origin: Vector3

var example := {}
var history := PackedVector3Array()
var future := PackedVector3Array()
var preview_line := PackedVector3Array()
var preview_node := {}
var preview_id := ""
var preview_epoch := 0.0
var token := ""
var commit_id := ""
var request_start := 0
var revision := 0
var context := 0
var horizon := 7200.0
var last_history := -INF
var last_future := -INF
var forecast_dirty := false
var active_draft := {}
var fuel := ""
var events: Array[String] = []
var track_request := ""
var subscribed_ids := []
var tracks_dirty := true
var subscribed_focus := ""
var fleet := false
var ship_ids := []
var world_ids := []
var ships := {}
var controllable := {}
var titles := {}
var hull_radii := {}

# Small coordinates below are always in the target port frame.
var center: Vector3
var angles: Vector3
var velocity: Vector3
var elapsed := 0.0
var playing := false
var port_view := false
var step: float
var _practice := {}
var practice_names := []
var practice_port := ""


func _init() -> void:
	# A standalone client can render before the menu supplies a level.
	configure_practice({})
	feed.catalog.connect(on_catalog)
	feed.snapshot.connect(on_state)
	feed.forecast_changed.connect(refresh_track)
	feed.message.connect(on_message)
	feed.lost.connect(on_loss)


func configure_practice(scene: Dictionary) -> void:
	if live:
		return
	_practice = scene.get("practice",{}).duplicate(true)
	practice_names = _practice.get("names",["本船","目标"])
	practice_port = _practice.get("port_id","")
	previous_ref = scene.get("reference","moon")
	offset = _practice.get("node_s",0.)
	delta = _practice.get("delta_v_m_s",20.)
	var direction: Array = _practice.get("burn_deg",[0.,0.])
	burn = -Geo.pose(Basis.IDENTITY,direction[0],direction[1]).z
	reset_practice()
	var pose: Array = _practice.get("attitude_deg",[0.,0.,0.])
	port_frame = Geo.pose(Geo.orbit(offset),pose[0],pose[1],pose[2])*dock_body().transposed()
	port_origin = Geo.orbit(0).x*Geo.RADIUS-port_frame*center
	refresh_example()


func reset_practice() -> void:
	# Reset the close-range exercise without discarding orbit edits or moving the port.
	if live:
		return
	var position: Array = _practice.get("center_m",[0.,0.,6.5])
	var rotation: Array = _practice.get("angles_deg",[0.,0.,0.])
	var drift: Array = _practice.get("velocity_m_s",[0.,0.,0.])
	center = Vector3(position[0],position[1],position[2])
	angles = Vector3(rotation[0],rotation[1],rotation[2])
	velocity = Vector3(drift[0],drift[1],drift[2])
	step = _practice.get("step_m",.01)
	playing = false
	elapsed = 0.
	port_view = false


func label(key: String) -> String:
	if titles.has(key):
		return titles[key]
	var title := str(feed.bodies.get(key,{}).get("id",key))
	if not is_ship(key):
		return solar.NAMES.get(key,title)+("质心" if key.ends_with("_barycenter") and solar.NAMES.has(key) else "")
	return key+" · "+title if not title.contains(key) else title


func is_ship(key: String) -> bool:
	if not ships.is_empty():
		return ships.has(key)
	var tags = feed.bodies.get(key,{}).get("tags",{})
	return tags.get("dynamic",false) or tags.get("group","") in ["ship","probe"] or key in feed.info.get("maneuver_capabilities",{}).get("target_ids",[])


func radius(key: String) -> float:
	var info: Dictionary = feed.info
	return float(feed.bodies.get(key,{}).get("r",0.0))*feed.scale*float(info.get("position_scale",1.0))/maxf(1e-30,float(info.get("radius_scale",info.get("position_scale",1.0))))


func reset_geometry() -> void:
	history.clear()
	future.clear()
	last_history = -INF
	last_future = -INF
	forecast_dirty = true
	invalidate()


func invalidate() -> void:
	revision += 1
	review.legacy = {}
	if not local():
		review.draft = {}
		review.nodes = []
	preview_line.clear()
	preview_id = ""
	preview_node = {}
	token = ""


func on_loss() -> void:
	subscribed_ids = []
	tracks_dirty = true
	subscribed_focus = ""
	track_request = ""
	fleet = false
	ship_ids.clear()
	world_ids.clear()
	ships.clear()
	controllable.clear()
	titles.clear()
	hull_radii.clear()
	reset_geometry()
	review = preload("res://flight/review.gd").new()
	fuel = ""
	pilot = ""
	selected = ""
	partner = ""
	pending_point = ""
	burn_reference = ""
	reference = ""
	instance = ""
	commit_id = ""
	event_log.clear()
	events.clear()
	changed.emit()


func on_catalog() -> void:
	var id := str(feed.info.get("stream_instance_id",""))
	var fresh := instance != id or id.is_empty()
	if fresh:
		on_loss()
	instance = id
	tracks_dirty = true
	fleet = local() and feed.info.get("scene",{}).get("fleet",false)
	ship_ids.clear()
	world_ids.clear()
	ships.clear()
	controllable.clear()
	titles.clear()
	hull_radii.clear()
	for key in feed.info.get("maneuver_capabilities",{}).get("target_ids",[]):
		controllable[key] = true
	for key in feed.order:
		var tags: Dictionary = feed.bodies[key].get("tags",{})
		if tags.get("dynamic",false) or tags.get("group","") in ["ship","probe"] or controllable.has(key):
			ship_ids.append(key)
			ships[key] = true
			hull_radii[key] = -float(tags.port.position_m[2]) if tags.get("port") else radius(key)
		else:
			world_ids.append(key)
	for key in feed.order:
		titles[key] = label(key)
	context = int(feed.info.get("context_revision",0))
	if fresh:
		reference = str(feed.info.get("scene",{}).get("reference","earth"))
	for role in ["selected","pilot","partner","reference","burn_reference"]:
		if get(role)!="" and not feed.bodies.has(get(role)):
			if not fresh:
				notice.emit("对象已离开本局 · "+get(role))
			set(role,"")
	for key in review.watched.keys():
		if not feed.slots.has(key):
			review.watched.erase(key)
	if not fleet or review.selection_track!=selected or not ships.has(selected):
		review.selection_track = ""
	reset_geometry()
	changed.emit()


func role(kind: String, id: String) -> void:
	if id!="" and not feed.slots.has(id):
		return
	match kind:
		"select":
			if fleet and selected==id:
				return
			selected = id
			review.selection_track = id if fleet and ships.has(id) else ""
		"reference":
			reference = id
			if not preview_node.is_empty() and (review.draft.is_empty() or (id!="" and not review.draft.has(id))):
				invalidate()
				notice.emit("缺少该参考系的预测，请重新预览")
			else:
				preview_line.clear()
		"target": partner = id
		"pilot":
			if id!="" and not controllable.has(id):
				return
			if pilot!=id:
				invalidate()
				pending_point = ""
				fuel = ""
				pilot = id
				burn_reference = primary(id)
				if id!="":
					_watch(id)
		"track":
			if review.watched.has(id):
				review.watched.erase(id)
				if review.selection_track==id:
					review.selection_track = ""
			else:
				_watch(id)
	if kind in ["pilot","target"] and local():
		feed.command("flight.roles",{"pilot":pilot,"target_id":partner})
	tracks_dirty = true
	if kind in ["reference","pilot","track"] or (fleet and kind=="select"):
		refresh_track()


func _watch(id: String) -> void:
	if fleet and is_ship(id) and not review.watched.has(id):
		var dynamic := []
		for key in review.watched:
			if is_ship(key):
				dynamic.append(key)
		if dynamic.size()>=16:
			var dropped: String = dynamic[1] if dynamic[0]==pilot else dynamic[0]
			review.watched.erase(dropped)
			notice.emit("最多关注 16 艘船，已取消 "+dropped+" 的轨迹")
	review.watched[id] = true


func forecast_ids(focus := "") -> Array:
	if not fleet:
		return review.watched.keys()
	var result: Array[String] = []
	for id in [pilot,partner,reference,selected,focus]:
		if id!="" and is_ship(id) and not result.has(id):
			result.append(id)
	var watched: Array = review.watched.keys()
	watched.reverse()
	for id in watched:
		if is_ship(id) and not result.has(id):
			result.append(id)
		if result.size()>=16:
			break
	return result


func sync_tracks(focus := "") -> void:
	if not fleet or not feed.ready or not track_request.is_empty():
		return
	if not tracks_dirty and subscribed_focus==focus:
		return
	subscribed_focus = focus
	tracks_dirty = false
	var ids := forecast_ids(focus)
	var keep := {}
	for id in ids:
		keep[id] = true
	var dropped := false
	for id in review.watched.keys():
		if is_ship(id) and not keep.has(id):
			review.watched.erase(id)
			dropped = true
	if dropped:
		refresh_track()
		notice.emit("已优先保留当前对象和最近勾选的 16 艘船")
	ids.sort()
	if ids==subscribed_ids:
		return
	track_request = feed.command("flight.tracks",{"ids":ids})
	if not track_request.is_empty():
		subscribed_ids = ids
	else:
		tracks_dirty = true


func local() -> bool:
	return live and not feed.scene.is_empty()


func primary(id: String) -> String:
	var key = feed.bodies.get(id,{}).get("tags",{}).get("primary")
	if key and feed.slots.has(key):
		return key
	if feed.bodies.get(reference,{}).get("m",0)>0:
		return reference
	return "earth" if feed.slots.has("earth") else ""


func on_state() -> void:
	if not feed.ready:
		return
	if feed.frame.get("origin_changed",false):
		invalidate()
		review.draft = {}
		review.nodes = []
		review.current()
		forecast_dirty = true
	if feed.clock != preview_epoch and (not token.is_empty() or not preview_id.is_empty()):
		invalidate()
	if is_finite(review.pinned) and last_history<review.pinned and feed.clock>=review.pinned:
		notice.emit("已到达固定预览时刻")
		review.current()
	if feed.clock > last_history or feed.frame.get("trajectory_break",false) or feed.frame.get("trajectory_events"):
		review.remember(feed)
		last_history = feed.clock
	if forecast_dirty or feed.frame.get("trajectory_break",false) or feed.frame.get("trajectory_events"):
		refresh_track()
	elif feed.clock-last_future >= 1.:
		if fleet:
			# display_group clips the same immutable forecast at display time.
			# Refreshing the accepted history must not resample all FT2 curves.
			review.refresh_history(self)
			last_future = feed.clock
		else:
			refresh_track()


func refresh_track() -> void:
	last_future = feed.clock
	forecast_dirty = false
	review.rebuild(self)
	future.clear()
	for group in review.groups:
		if group.branch=="base" and group.id==pilot:
			future = group.points
			break


func on_message(p: Dictionary) -> void:
	var kind = p.get("type","")
	if p.get("stream_instance_id",instance)!=instance and kind!="init":
		return
	if kind=="command_ack" and p.get("request_id","-")==pending_point:
		pending_point = ""
		if not p.get("ok",true):
			changed.emit()
	if kind=="command_ack" and not track_request.is_empty() and p.get("request_id","-")==track_request:
		track_request = ""
	if kind=="flight.event":
		var event: Dictionary = p.event
		event_log.push_front(event)
		event_log.resize(mini(64,event_log.size()))
		if event.kind!="point":
			notice.emit(str(event.get("reason","已锁定" if event.kind=="locked" else event.kind))+"   "+", ".join(event.get("bodies",[])))
	if kind == "maneuver_state":
		if p.get("stream_instance_id","") != instance:
			return
		if int(p.get("context_revision",context)) != context:
			context = int(p.context_revision)
			forecast_dirty = true
			invalidate()
		for c in p.get("crafts",[]):
			if c.get("body_id") == pilot and c.get("fuel_mass_kg") != null:
				fuel = "燃料 %.2f kg  %s" % [c.fuel_mass_kg,c.get("status","")]
	if kind == "command_ack" and not p.get("ok",true):
		if p.get("request_id") == preview_id:
			invalidate()
		if p.get("request_id") == commit_id:
			commit_id = ""
	if kind == "runtime_timing" and not paused():
		invalidate()
	if kind in ["flight.event","maneuver_event","sim_core_events","runtime_seek","add_body_result","future_settings"]:
		events.push_front("%.2f s   %s" % [feed.clock, str(p.get("event",p.get("events",kind))).left(130)])
		events.resize(mini(events.size(),35))
	var id := str(p.get("request_id",""))
	if not id.is_empty() and id == commit_id and kind == "maneuver_result":
		commit_id = ""
		notice.emit("运行时已接受机动" if p.get("ok",false) else str(p.get("error","提交失败")))
		changed.emit()
		return
	if kind in ["sim_core_ack","runtime_timing","command_ack","add_body_result","future_settings"] and p.get("ok",true) == false:
		notice.emit(str(p.get("error","请求未生效")))
	if kind != "maneuver_result" or id.is_empty() or id != preview_id or p.get("queued",false) or p.get("progress",false):
		return
	if p.get("stream_instance_id","") != instance or p.get("body_id","") != pilot or p.get("command") != "maneuver.preview":
		return
	preview_id = ""
	if not p.get("ok",false):
		notice.emit(str(p.get("error","预览失败")))
		return
	var result: Dictionary = p.get("preview",{})
	var paths: Dictionary = result.get("tracks_m",{})
	if not paused() or feed.clock != preview_epoch or int(p.get("context_revision",-1)) != context or int(p.get("edit_revision",revision)) != revision or not result.get("complete",false) or not feed.matches_preview(result):
		notice.emit("预览已失效，请重新预览")
		return
	if not paths.has(pilot) or not paths.has(reference) or paths[pilot].size() != paths[reference].size() or result.get("nodes",[]).is_empty():
		notice.emit("缺少飞船或参考体预测")
		return
	for i in paths[pilot].size():
		preview_line.append(Stream.relative_rows(paths[pilot][i],0,paths[reference][i],0,1.0))
	preview_node = result.nodes[0]
	if result.has("times_s"):
		review.draft = preload("res://flight/sampling.gd").preview_tracks(result)
		review.nodes = result.nodes
		refresh_track()
	else:
		review.legacy = paths
	token = str(p.preview_token) if p.get("preview_token") else ""
	notice.emit("预览完成 · 请核对轨道后再确认")
	changed.emit()


func paused() -> bool:
	return feed.ready and feed.timing.get("paused",false)


func can_plan() -> bool:
	var caps = feed.info.get("maneuver_capabilities",{})
	return feed.ready and feed.metric and not instance.is_empty() and pilot != burn_reference and caps.get("enabled",false) and pilot in caps.get("target_ids",[]) and float(feed.bodies.get(burn_reference,{}).get("m",0)) > 0


func request_preview() -> void:
	if not live or not can_plan() or not paused() or delta<=0 or not commit_id.is_empty():
		notice.emit("请选择可机动飞船和引力参考体，并等待运行时暂停")
		return
	invalidate()
	var segment := {"id":"impulse-1","kind":"impulse","start_s":offset,"duration_s":0,
			"isp_s":300,"delta_v_m_s":delta,"direction":{"mode":"frame","frame":"RTN",
			"reference_body_id":burn_reference,"vector":[burn.x,burn.y,burn.z]}}
	var plan := {"schema":"cde2.maneuver-plan.v1", "id":"flight-%s"%Time.get_ticks_usec(),
			"name":"Godot · N01","revision":1,"body_id":pilot,
			"scene_frame":feed.info.maneuver_capabilities.scene_frame,"segments":[segment]}
	preview_epoch = feed.clock
	request_start = Time.get_ticks_msec()
	preview_id = feed.command("maneuver.preview",{"body_id":pilot,"plan":plan,
			"effective_time_s":preview_epoch,"horizon_s":maxf(offset+600,minf(horizon,86400)),
			"reference_body_id":burn_reference,"view_reference_body_id":reference,
			"samples":360,"edit_revision":revision,"selected_node_id":"impulse-1"})
	notice.emit("请求已发送 · 等待运行时预览" if not preview_id.is_empty() else "当前未连接")


func can_confirm() -> bool:
	return live and can_plan() and paused() and preview_epoch == feed.clock and not token.is_empty() and commit_id.is_empty()


func confirm(expected: String) -> void:
	if not can_confirm() or expected != token:
		notice.emit("预览已失效")
		return
	commit_id = feed.command("maneuver.commit",{"body_id":pilot,"preview_token":token})
	invalidate()
	notice.emit("等待运行时确认" if not commit_id.is_empty() else "提交失败")
	changed.emit()


func refresh_example() -> void:
	if not live:
		example = Geo.practice(offset,burn*delta,previous_ref=="earth",solar.moon_position,solar.lunar_velocity)


func set_selection(key: String, ref: String) -> void:
	if live:
		role("select",key)
		role("reference",ref)
	else:
		previous_ref = ref
		refresh_example()
	changed.emit()


func node_frame() -> Basis:
	if not live:
		return Geo.orbit(offset)
	if preview_node.get("basis_rtn"):
		var v = preview_node.basis_rtn
		return Basis(Vector3(v[0][0],v[0][1],v[0][2]),Vector3(v[1][0],v[1][1],v[1][2]),Vector3(v[2][0],v[2][1],v[2][2]))
	var key := pilot if pilot!="" else selected
	var ref := primary(key)
	if local():
		return Geo.rtn(feed.display_relative(key,ref),feed.display_relative(key,ref,true))
	return Geo.rtn(feed.relative(key,ref),feed.relative(key,ref,true))


func axes() -> Basis:
	if mode == 2 and not live:
		return port_frame
	if mode == 2 or inertial:
		return Basis.IDENTITY
	if not live and previous_ref == "earth":
		var b := Geo.orbit(offset)
		var frame := Geo.lunar_displacement(offset,solar.moon_position,solar.lunar_velocity)
		return Geo.rtn(frame[0]+b.x*Geo.RADIUS,frame[1]+b.y*Geo.RADIUS*Geo.RATE)
	var b := node_frame()
	return b if b.determinant()>0.5 else Basis.IDENTITY


func attitude(key: String) -> Dictionary:
	if not feed.replay.is_empty():
		return feed.replay.attitudes.get(key,{})
	if not review.event_frame.is_empty():
		var value = review.event_frame.get("attitudes",{}).get(key,{})
		return {"q":value,"goal":value} if value is Array else value
	return feed.frame.get("attitudes",{}).get(key,{})


func basis_for(key: String, field := "q") -> Basis:
	var q = attitude(key).get(field)
	if q is Array and q.size()==4:
		var orientation := Quaternion(q[0],q[1],q[2],q[3]).normalized()
		if local() and field=="q" and review.event_frame.is_empty():
			orientation = feed.motion.attitude(key,orientation)
		return Basis(orientation)
	return Basis.IDENTITY


func subject() -> String:
	return pilot if pilot!="" else selected


func body() -> Basis:
	if not live:
		return port_frame*dock_body()
	return basis_for(subject())


func command_direction(v: Vector3, align := false) -> void:
	if not live:
		edit_pose = true
		set_direction(v)
		return
	if pilot=="" or not local() or not review.event_frame.is_empty() or attitude(pilot).is_empty():
		notice.emit("当前仅可观察")
		return
	point_sequence += 1
	var payload := {"body_id":pilot,"sequence":point_sequence}
	if align:
		payload.align_to = partner
	else:
		payload.direction = [v.x,v.y,v.z]
	pending_point = feed.command("flight.point",payload)
	pending_direction = v


func burn_world() -> Vector3:
	return node_frame()*burn


func current_angles() -> Vector3:
	var b := body()
	if not edit_pose:
		var f := burn_world()
		if f.is_zero_approx():
			return Vector3.ZERO
		b = Geo.look(-f,axes().z,axes().y)
	return Geo.angles(axes(),b)


func set_angles(value: Vector3) -> void:
	var b := Geo.pose(axes(),value.x,value.y,value.z)
	if edit_pose:
		if live:
			command_direction(-b.z)
		else:
			var e := (port_frame.transposed()*b).get_euler(EULER_ORDER_YXZ)
			angles = Vector3(-rad_to_deg(e.y),rad_to_deg(e.x),-rad_to_deg(e.z))
	else:
		var frame := node_frame()
		if frame.determinant()<0.5:
			return
		burn = (frame.transposed()*-b.z).normalized()
		invalidate()
		refresh_example()


func set_direction(v: Vector3) -> void:
	var a := Geo.angles(axes(),Geo.look(-v,axes().z,axes().y))
	a.z = current_angles().z
	set_angles(a)


func dock_body() -> Basis:
	return Basis(Vector3.UP,-deg_to_rad(angles.x))*Basis(Vector3.RIGHT,deg_to_rad(angles.y))*Basis(Vector3.BACK,-deg_to_rad(angles.z))


func tip() -> Vector3:
	return center-dock_body().z*5.5


func pair_ready() -> bool:
	return feed.ready and feed.metric and subject()!=partner and is_ship(subject()) and is_ship(partner) and feed.slots.has(subject()) and feed.slots.has(partner)


func advance(dt: float) -> void:
	if not preview_id.is_empty() and Time.get_ticks_msec()-request_start > 45000:
		invalidate()
		notice.emit("预览超时，请重试")
	if not live and playing and mode == 2:
		if velocity.z < 0:
			dt = minf(dt,maxf(0,-tip().z/velocity.z))
		elapsed += dt
		center += velocity*dt
		if tip().z <= 0.000001 and velocity.z <= 0:
			playing = false
