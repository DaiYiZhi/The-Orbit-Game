extends RefCounted
const Geo = preload("res://flight/geometry.gd")
const Session = preload("res://flight/session.gd")
const ARM = preload("res://flight/proximity.gd").ARM
signal changed
signal notice(value: String)
var session := Session.new()
var feed = session.feed
var live: bool:
	get: return session.streaming()
var sky_open := false
var docking := false
var engagement := false
var plot = preload("res://flight/relative_plot.gd").new()
var edit_pose := false
var grid := true
var inertial := false
var selected := ""
var reference := ""
var partner := ""
var pilot := ""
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
var horizon := 7200.0
var orbit_window = preload("res://flight/orbit_window.gd").new()
var last_history := -INF
var last_future := -INF
var last_forecast_revision := -1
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
var hull_models := {}
var appearance = preload("res://flight/appearance.gd").new()

# Small coordinates below are always in the target port frame.
var practice_tracking := {}
var center: Vector3:
	set(value):
		center = value
		if practice_tracking.get("kind")=="body":
			var dir := practice_direction(practice_tracking.id)
			if not dir.is_zero_approx():
				command_direction(dir,false,practice_tracking)
var angles: Vector3:
	set(value):
		angles = value
		practice_tracking = {}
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


func end_session() -> void:
	session.close()
	playing = false
	sky_open = false
	docking = false
	engagement = false
	plot.reset()
	port_view = false
	edit_pose = false
	previous_ref = ""
	inertial = false
	grid = true
	horizon = 7200.
	offset = 0.
	delta = 20.
	burn = Vector3.UP
	example.clear()
	_practice.clear()


func begin_session(id: String, scene: Dictionary, shared_port: int) -> String:
	var error := session.open(id,scene,shared_port)
	if error.is_empty() and session.source==Session.Source.TUTORIAL:
		configure_practice(scene)
	return error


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
	practice_tracking = {}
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
	if feed.lagrange.points.has(key):
		return feed.lagrange.points[key].name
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


func visual_color(key: String, field: String, fallback: Color) -> Color:
	var metadata: Dictionary = feed.bodies.get(key,{}).get("visual",{})
	return Color.from_string(metadata.get(field,""),fallback)


func radius(key: String) -> float:
	var info: Dictionary = feed.info
	return float(feed.bodies.get(key,{}).get("r",0.0))*feed.scale*float(info.get("position_scale",1.0))/maxf(1e-30,float(info.get("radius_scale",info.get("position_scale",1.0))))


func reset_geometry() -> void:
	last_history = -INF
	last_future = -INF
	last_forecast_revision = -1


func on_loss() -> void:
	orbit_window.reset()
	feed.lagrange.visible_pair = ""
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
	hull_models.clear()
	reset_geometry()
	review = preload("res://flight/review.gd").new()
	pilot = ""
	selected = ""
	partner = ""
	pending_point = ""
	reference = ""
	instance = ""
	plot.reset()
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
	hull_models.clear()
	var types := {}
	var catalogue: Dictionary = feed.info.get("ship_types",{}) if local() else {}
	for kind in catalogue:
		var spec: Dictionary = catalogue[kind]
		if spec.get("schema") in ["the_orbit_game.ship-type.v2","cde2.ship-type.v2"]:
			types[kind] = ship_mesh(spec,kind)
	for key in feed.info.get("maneuver_capabilities",{}).get("target_ids",[]):
		controllable[key] = true
	for key in feed.order:
		var tags: Dictionary = feed.bodies[key].get("tags",{})
		if tags.get("dynamic",false) or tags.get("group","") in ["ship","probe"] or controllable.has(key):
			ship_ids.append(key)
			ships[key] = true
			var kind = tags.get("ship_type")
			var fallback := -float(tags.port.position_m[2]) if tags.get("port") else radius(key)
			hull_radii[key] = catalogue.get(kind,{}).get("display_radius_m",fallback)
			if types.has(kind):
				hull_models[key] = types[kind]
				hull_radii[key] = maxf(fallback,hull_radii[key])
		else:
			world_ids.append(key)
	for key in feed.order:
		titles[key] = label(key)
	feed.lagrange.configure(self)
	if not feed.slots.has(orbit_window.body) or not feed.slots.has(orbit_window.primary):
		orbit_window.reset()
	if fresh:
		reference = str(feed.info.get("scene",{}).get("reference","earth"))
	for role in ["selected","pilot","partner","reference"]:
		if get(role)!="" and not known(get(role)):
			if not fresh:
				notice.emit("对象已离开本局 · "+get(role))
			set(role,"")
	if engagement:
		plot.choose(self,reference,plot.rotating)
	for key in review.watched.keys():
		if not feed.slots.has(key):
			review.watched.erase(key)
	if review.selection_track!=selected or not ships.has(selected):
		review.selection_track = ""
	reset_geometry()
	changed.emit()


func refresh_hulls() -> void:
	if not local():
		return
	var by_type := {}
	for key in hull_models:
		var kind: String = feed.bodies[key].tags.ship_type
		if not by_type.has(kind):
			by_type[kind] = ship_mesh(feed.info.ship_types[kind],kind)
		# A fresh value invalidates the paused aft view's last_hull snapshot.
		hull_models[key] = by_type[kind]


func hull_for(key: String) -> Dictionary:
	if hull_models.has(key):
		return hull_models[key]
	if local() and feed.bodies.has(key):
		var kind: String = feed.bodies[key].get("tags",{}).get("ship_type","")
		var art: Dictionary = appearance.current.get("ship/"+kind,{})
		if art.has("mesh") and hull_radii.get(key,0.)>0.:
			return {"mesh":art.mesh,"basis":art.basis,"offset":art.offset,"aft_scale":ARM/hull_radii[key],"rig":art.get("rig",{})}
	return {}


func ship_mesh(spec: Dictionary, kind := "") -> Dictionary:
	# Only the local installed catalogue may select a mesh. Share the loaded
	# resource and the body-space transform across every instance of a type.
	var d: Dictionary = spec.dimensions_m
	var aft_scale := minf(5.8/float(d.height),8.5/float(d.width))
	aft_scale = minf(aft_scale,44./float(d.length))
	var art: Dictionary = appearance.current.get("ship/"+kind,{})
	if art.has("mesh"):
		return {"mesh":art.mesh,"basis":art.basis,"offset":art.offset,"aft_scale":aft_scale,"rig":art.get("rig",{})}
	var visual = spec.get("visual")
	if visual is Dictionary:
		var path: String = visual.model_path
		if path.begins_with("res://art/ships/") and path.ends_with(".tres") and path.simplify_path()==path and ResourceLoader.exists(path,"Mesh"):
			var mesh := load(path) as Mesh
			if mesh:
				var q: Array = visual.get("rotation_xyzw",[0.,0.,0.,1.])
				var rotation := Basis(Quaternion(q[0],q[1],q[2],q[3]).normalized())
				var v: Array = visual.get("offset_m",[0.,0.,0.])
				return {"mesh":mesh,"basis":rotation.scaled(Vector3.ONE*visual.get("scale",1.)),
					"offset":Vector3(v[0],v[1],v[2]),"aft_scale":aft_scale}
		if not path.ends_with(".glb"):
			notice.emit("模型加载失败，按船体尺寸显示 · "+spec.name)
	var placeholder := BoxMesh.new()
	placeholder.size = Vector3(d.width,d.height,d.length)
	return {"mesh":placeholder,"basis":Basis.IDENTITY,"offset":Vector3.ZERO,"aft_scale":aft_scale}


func known(id: String) -> bool:
	return feed.slots.has(id) or feed.lagrange.points.has(id)


func physical_ref() -> String:
	return feed.lagrange.points[reference].a if feed.lagrange.points.has(reference) else reference


func parent_body(id: String) -> String:
	if is_ship(id):
		return primary(id)
	var tags: Dictionary = feed.bodies.get(id,{}).get("tags",{})
	var key = tags.get("parent_body_id",tags.get("primary",""))
	var parent := str(key) if key else ""
	if id=="moon" and feed.slots.has("earth"):
		parent = "earth"
	elif parent=="" and solar.NAMES.has(id):
		parent = "sun"
	return parent if parent!=id and feed.slots.has(parent) else ""


func role(kind: String, id: String) -> void:
	if id!="" and (not known(id) or (feed.lagrange.points.has(id) and kind not in ["select","reference"])):
		return
	match kind:
		"select":
			if fleet and selected==id:
				return
			selected = id
			review.selection_track = id if local() and ships.has(id) else ""
		"reference":
			reference = id
			if engagement:
				plot.choose(self,id,plot.rotating)
		"target": partner = id
		"pilot":
			if id!="" and not controllable.has(id):
				return
			if pilot!=id:
				pending_point = ""
				pilot = id
				if id!="":
					_watch(id)
					if not local():
						feed.command("maneuver.status",{"body_id":id})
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
	if kind in ["reference","pilot","track"] or (kind=="select" and (local() or engagement)) or (engagement and kind=="target"):
		refresh_track()


func analysis_ship() -> String:
	# Looking at a ship never takes control of it.
	for id in [pilot,selected,plot.focus_ship,partner]:
		if feed.slots.has(id) and is_ship(id):
			return id
	return ""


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
		var ids: Array = review.watched.keys()
		if engagement:
			for id in [partner,plot.anchor,plot.primary]:
				if feed.slots.has(id) and not ids.has(id):
					ids.append(id)
		return ids
	var result: Array[String] = []
	for id in [pilot,partner,plot.anchor,plot.primary,reference,orbit_window.body,selected,focus]:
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
	return session.source==Session.Source.LOCAL


func primary(id: String) -> String:
	var key = feed.bodies.get(id,{}).get("tags",{}).get("primary")
	if key and feed.slots.has(key):
		return key
	# A drawing reference must never change a maneuver's physical primary.
	var parent = feed.bodies.get(id,{}).get("tags",{}).get("parent_body_id","")
	if parent and feed.bodies.get(parent,{}).get("m",0)>0:
		return parent
	var central: String = feed.info.get("scene",{}).get("primary","")
	if feed.bodies.get(central,{}).get("m",0)>0:
		return central
	if feed.slots.has("earth"):
		return "earth"
	for body_id in world_ids:
		if float(feed.bodies[body_id].get("m",0))>0.:
			return body_id
	return ""


func on_state() -> void:
	if not feed.ready:
		return
	if feed.frame.get("origin_changed",false):
		review.draft = {}
		review.ideal = {}
		review.nodes = []
		review.current()
		last_forecast_revision = -1
	if is_finite(review.pinned) and feed.clock>last_history and last_history<=review.pinned and feed.clock>=review.pinned:
		notice.emit("已到达固定预览时刻")
		review.current()
	if feed.clock > last_history or feed.frame.get("trajectory_break",false) or feed.frame.get("trajectory_events"):
		review.remember(feed)
		last_history = feed.clock
	# A context change can revoke the forecast without a motion cut.
	if last_forecast_revision!=feed.forecast_revision or feed.frame.get("trajectory_break",false) or feed.frame.get("trajectory_events"):
		refresh_track()
	elif feed.clock-last_future >= 1.:
		if local():
			# Local FT2 groups retain their event sides. Drawing and picking
			# clip them together at the advancing presentation clock.
			review.refresh_history(self)
			last_future = feed.clock
		else:
			refresh_track()


func refresh_track() -> void:
	last_future = feed.clock
	last_forecast_revision = feed.forecast_revision
	review.rebuild(self)


func set_preview(paths: Dictionary, ideal: Dictionary, nodes: Array) -> bool:
	var had_preview: bool = not review.draft.is_empty() or not review.ideal.is_empty()
	review.draft = paths
	review.ideal = ideal
	review.nodes = nodes
	if not local() or last_forecast_revision!=feed.forecast_revision:
		refresh_track()
	elif had_preview or not paths.is_empty() or not ideal.is_empty():
		review.refresh_draft(self)
	else:
		# Invalidating an unpreviewed edit has no geometry to remove.
		return false
	return true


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
	if kind in ["flight.event","maneuver_event","sim_core_events","runtime_seek","add_body_result","future_settings"]:
		var stamp: float = p.event.get("time_s",feed.clock) if kind=="flight.event" else feed.clock
		events.push_front("%.2f s   %s" % [stamp, str(p.get("event",p.get("events",kind))).left(130)])
		events.resize(mini(events.size(),35))
	if kind in ["sim_core_ack","runtime_timing","command_ack","add_body_result","future_settings","body_visuals"] and p.get("ok",true) == false:
		notice.emit(str(p.get("error","请求未生效")))


func paused() -> bool:
	return feed.ready and feed.timing.get("paused",false)


func refresh_example() -> void:
	if not live:
		example = Geo.practice(offset,burn*delta,previous_ref=="earth",solar.moon_position,solar.lunar_velocity)
		if practice_tracking.get("kind")=="rtn":
			var axis := int(practice_tracking.id)
			var frame := practice_axes(practice_tracking.earth)
			command_direction(frame[axis%3]*(1. if axis<3 else -1.),false,practice_tracking)


func practice_reference(ref: String) -> void:
	if live:
		return
	previous_ref = ref
	refresh_example()
	changed.emit()


func node_frame() -> Basis:
	if not live:
		return Geo.orbit(offset)
	var key := pilot if pilot!="" else selected
	var ref := primary(key)
	if local():
		return Geo.rtn(feed.display_relative(key,ref),feed.display_relative(key,ref,true))
	return Geo.rtn(feed.relative(key,ref),feed.relative(key,ref,true))


func axes() -> Basis:
	if port_view and not live:
		return port_frame
	if inertial:
		return Basis.IDENTITY
	if not live:
		return practice_axes(previous_ref=="earth")
	var b := node_frame()
	return b if b.determinant()>0.5 else Basis.IDENTITY


func practice_axes(earth: bool) -> Basis:
	var b := Geo.orbit(offset)
	if not earth:
		return b
	var frame := Geo.lunar_displacement(offset,solar.moon_position,solar.lunar_velocity)
	return Geo.rtn(frame[0]+b.x*Geo.RADIUS,frame[1]+b.y*Geo.RADIUS*Geo.RATE)


func practice_direction(id: String) -> Vector3:
	var p: Vector3 = -port_frame.z*ARM if id=="@target" else solar.objects[id].p-port_origin
	return (p-port_frame*center).normalized()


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


func can_aim() -> bool:
	return not live or (local() and feed.ready and pilot!="" and attitude(pilot).has("q")
			and not is_finite(review.time()) and review.event_frame.is_empty() and feed.replay.is_empty())


func command_roll(degrees: float) -> void:
	if not can_aim():
		return
	if not live:
		var tracking := practice_tracking
		angles.z = wrapf(angles.z+degrees,-180.,180.)
		practice_tracking = tracking
		return
	send_point({"roll_delta_deg":degrees},-basis_for(pilot,"goal").z)


func command_direction(v: Vector3, align := false, tracking := {}) -> void:
	if not live:
		var editing := edit_pose
		edit_pose = true
		set_direction(v)
		edit_pose = editing
		practice_tracking = tracking
		return
	if not can_aim():
		notice.emit("当前仅可观察")
		return
	if not tracking.is_empty():
		send_point({"tracking":tracking},v)
	elif align:
		send_point({"align_to":partner},v)
	else:
		send_point({"direction":[v.x,v.y,v.z]},v)


func send_point(payload: Dictionary, v: Vector3) -> void:
	point_sequence += 1
	payload.body_id = pilot
	payload.sequence = point_sequence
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
		refresh_example()


func set_direction(v: Vector3) -> void:
	var a := Geo.angles(axes(),Geo.look(-v,axes().z,axes().y))
	a.z = current_angles().z
	set_angles(a)


func dock_body() -> Basis:
	return Basis(Vector3.UP,-deg_to_rad(angles.x))*Basis(Vector3.RIGHT,deg_to_rad(angles.y))*Basis(Vector3.BACK,-deg_to_rad(angles.z))


func tip() -> Vector3:
	return center-dock_body().z*ARM


func pair_ready() -> bool:
	return feed.ready and feed.metric and subject()!=partner and is_ship(subject()) and is_ship(partner) and feed.slots.has(subject()) and feed.slots.has(partner)


func advance(dt: float) -> void:
	if not live and playing and docking:
		if velocity.z < 0:
			dt = minf(dt,maxf(0,-tip().z/velocity.z))
		elapsed += dt
		center += velocity*dt
		if tip().z <= 0.000001 and velocity.z <= 0:
			playing = false
