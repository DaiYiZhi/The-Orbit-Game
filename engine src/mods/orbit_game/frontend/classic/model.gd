extends RefCounted
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
const Geo = preload("res://mods/orbit_game/frontend/classic/geometry.gd")
const ARM = preload("res://mods/orbit_game/frontend/classic/proximity.gd").ARM
signal changed
signal notice(value: String)
var feed = preload("res://mods/orbit_game/frontend/classic/feed.gd").new()
var game
var sky_open := false
var docking := false
var port_view := false
var engagement := false
var plot = preload("res://mods/orbit_game/frontend/classic/relative_plot.gd").new()
var edit_pose := false
var grid := true
var inertial := false
var selected := ""
var reference := ""
var partner := ""
var pilot := ""
var review = preload("res://mods/orbit_game/frontend/classic/review.gd").new()
const FlightForecast=preload("res://mods/orbit_game/frontend/classic/flight_forecast.gd")
var future=FlightForecast.new()
var plan_ends:Dictionary={}
var steering=preload("res://mods/orbit_game/frontend/classic/attitude_commands.gd").new()
var fleet_selection=preload("res://mods/orbit_game/frontend/classic/fleet_selection.gd").new()
var pending_direction := Vector3.ZERO
var point_sequence := 0
var event_log := []
var instance := ""
const Solar = preload("res://mods/orbit_game/frontend/classic/solar.gd")
var port_frame: Basis
var horizon := 7200.0
var orbit_window = preload("res://mods/orbit_game/frontend/classic/orbit_window.gd").new()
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
var appearance := {"current":{}}

func label(key: String) -> String:
	if feed.lagrange.points.has(key):
		return feed.lagrange.points[key].name
	if titles.has(key):
		return titles[key]
	var title := str(feed.bodies.get(key,{}).get("id",key))
	if not is_ship(key):
		return Catalog.t(Solar.NAMES.get(key,title))+(Catalog.t("质心") if key.ends_with("_barycenter") and Solar.NAMES.has(key) else "")
	return key+" · "+title if not title.contains(key) else title


func localize() -> void:
	# Ship and design names are literal scenario or user data.
	for id in world_ids:
		titles.erase(id)
		titles[id]=label(id)
	for system in feed.lagrange.systems.values():
		for id in system.ids:
			var point: Dictionary = feed.lagrange.points[id]
			system.name = label(point.a)+"·"+label(point.b)
			point.name = system.name+" L%d"%point.n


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
	return parent if parent!=id and feed.slots.has(parent) else ""


func analysis_ship() -> String:
	# Looking at a ship never takes control of it.
	for id in [pilot,selected,plot.focus_ship,partner]:
		if feed.slots.has(id) and is_ship(id):
			return id
	return ""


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
	for body_id in world_ids:
		if float(feed.bodies[body_id].get("m",0))>0.:
			return body_id
	return ""


func node_frame() -> Basis:
	var key := pilot if pilot!="" else selected
	var ref := primary(key)
	return Geo.rtn(feed.display_relative(key,ref),feed.display_relative(key,ref,true))


func axes() -> Basis:
	if port_view:
		return port_frame
	if inertial:
		return Basis.IDENTITY

	var b := node_frame()
	return b if b.determinant()>0.5 else Basis.IDENTITY


func attitude(key: String) -> Dictionary:
	if not feed.replay.is_empty():
		return feed.replay.attitudes.get(key,{})
	if not review.event_frame.is_empty():
		var value = review.event_frame.get("attitudes",{}).get(key,{})
		return {"q":value,"goal":value} if value is Array else value
	if not ships.has(key) or not feed.frame.has("orientation_xyzw"):
		return {}
	var i:int=feed.slots[key]
	var q:Array=feed.frame.orientation_xyzw[i]
	return {"q":q,"goal":targets.get(key,q),"tracking":tracked.get(key,{}),"omega":feed.frame.angular_velocity_rad_s[i]}


func center_of_mass(id:String) -> Array:
	if not ships.has(id) or not feed.frame.has("centers_m"):
		return [0.,0.,0.]
	return feed.frame.centers_m[feed.slots[id]]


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

	return basis_for(subject())


func pair_ready() -> bool:
	return feed.ready and feed.metric and not pilot.is_empty() and subject()!=partner and is_ship(subject()) and is_ship(partner) and feed.slots.has(subject()) and feed.slots.has(partner)



const Assets = preload("res://mods/orbit_game/frontend/classic/assets.gd")
var targets: Dictionary = {}
var tracked: Dictionary = {}
var last_track := -INF
var times := PackedFloat64Array()
var sky_tracks:Dictionary={}
var forecast_fuel: Array = []
var branch_kind := ""
var mesh_cache := {}


func local() -> bool:
	return true


func begin(owner_mod) -> void:
	game=owner_mod
	var api=game.api
	var scene: Dictionary=game.level.duplicate()
	instance="%s-%s"%[scene.level,api.header.metadata_revision]
	fleet=api.bodies.size()>256
	scene.fleet=fleet
	pilot=scene.pilot
	selected=pilot
	partner=scene.target
	reference=scene.get("reference",scene.primary)
	feed.info={"scene":scene,"G":6.67430e-11,"position_scale":1.,"ship_types":{}}
	feed.scene=scene.level
	for s in game.ships:
		feed.info.ship_types[s.id]=s
	feed.ready=true
	feed.metric=true
	_append_bodies(api.bodies,scene)
	for id in ["earth","moon"]:
		if feed.slots.has(id):
			var path:="res://mods/orbit_game/frontend/bodies/%s/albedo.jpg"%id
			var image:=Image.new()
			if FileAccess.file_exists(path) and image.load_jpg_from_buffer(FileAccess.get_file_as_bytes(path))==OK:
				image.generate_mipmaps()
				appearance.current["body/"+id]={"albedo":ImageTexture.create_from_image(image)}
	feed.lagrange.configure(self)
	var path:String="user://orbit_game_test_formations_%s.json"%OS.get_process_id() if OS.get_cmdline_user_args().has("--self-test") else fleet_selection.FILE
	fleet_selection.begin(scene.level,ships,path)
	fleet_selection.select([pilot])
	review.sync_selection(fleet_selection.members)
	sync()


func append_catalog() -> void:
	# An accepted flight extension can append only. Preserve the camera,
	# selection, history and plotting reference. Older history owns old slots.
	feed.slots=feed.slots.duplicate()
	feed.motion.clear()
	_append_bodies(game.api.bodies.slice(feed.order.size()),feed.info.scene)
	instance="%s-%s"%[feed.scene,game.api.header.metadata_revision]
	fleet=feed.order.size()>256
	feed.info.scene.fleet=fleet
	future=FlightForecast.new()
	restore_forecast()
	sync()


func _append_bodies(entries: Array,scene: Dictionary) -> void:
	for item in entries:
		var id: String=item.body_id
		var b: Dictionary=item.duplicate(true)
		feed.order.append(id)
		feed.bodies[id]=b
		feed.slots[id]=int(b.idx)
		if b.tags.dynamic:
			ship_ids.append(id)
			ships[id]=true
			if not scene.has("dock"):
				controllable[id]=true
			if b.tags.port_id!="":
				b.tags.port={"id":b.tags.port_id,"position_m":b.tags.port_position_m,"radius_m":b.tags.port_radius_m}
			var kind: String=b.tags.model
			hull_radii[id]=maxf(.01,float(b.r))
			if not mesh_cache.has(kind):
				mesh_cache[kind]=load_mesh(kind)
			var mesh: Dictionary=mesh_cache[kind]
			if mesh.has("mesh"):
				var local_transform:Transform3D=mesh.local
				var ratio:=1.
				if scene.get("fit_hulls",false) or b.tags.get("auxiliary",false):
					ratio=float(b.r)/float(mesh.extent)
				hull_models[id]={"mesh":mesh.mesh,"basis":local_transform.basis.scaled(Vector3.ONE*ratio),
					"offset":local_transform.origin*ratio,"aft_scale":ARM/(float(mesh.extent)*ratio)}
				hull_radii[id]=float(mesh.extent)*ratio
		else:
			world_ids.append(id)
		titles[id]=label(id)


func load_mesh(kind: String) -> Dictionary:
	if kind.begins_with("personal:"):
		var key:=kind.trim_prefix("personal:")
		if key.is_empty() or not key.is_valid_filename() or key.contains("."):
			return {}
		var root:=OS.get_environment("ORBIT_SHIP_DIR")
		if not root.is_absolute_path():
			root=ProjectSettings.globalize_path("res://").trim_suffix("/").get_base_dir().path_join("ships")
		return Assets.decode(root.path_join(key).path_join("model.glb"))
	if kind.is_valid_filename() and not kind.contains("."):
		return Assets.decode("res://mods/orbit_game/frontend/ships/%s/model.glb"%kind)
	return {}


func hull_for(id: String) -> Dictionary:
	return hull_models.get(id,{})


func sync() -> void:
	var api=game.api
	var h:Dictionary=api.header
	feed.clock=api.time_s
	feed.rows=api.rows
	feed.timing={"paused":api.paused,"time_scale":api.time_scale}
	# Snapshot columns are immutable. Index them with this catalog only,
	# materializing a presentation dictionary just for requested hulls.
	feed.frame={"frame_sequence":h.frame_sequence,"origin_revision":h.origin_revision,
		"trajectory_break":h.get("trajectory_break",false),"metadata_revision":h.metadata_revision,
		"context_revision":h.context_revision,"pilot":pilot,"target":partner,"slots":feed.slots,
		"orientation_xyzw":h.orientation_xyzw,"angular_velocity_rad_s":h.angular_velocity_rad_s,"centers_m":h.centers_m}
	feed.frame.proximity=ports()
	if not api.paused and api.until_s<=0.:
		feed.motion.add(feed.clock,feed.rows,feed.frame,api.time_scale,Time.get_ticks_usec())
	else:
		feed.motion.clear()
	if feed.clock>last_history:
		review.remember(feed)
		last_history=feed.clock
		if feed.clock-last_future>.5:
			review.refresh_history(self)
			last_future=feed.clock
	if not api.paused and not steering.busy() and not tracked.is_empty() and feed.clock-last_track>=.25 and api.idle():
		last_track=feed.clock
		for id in tracked.keys():
			if id!=pilot:
				continue
			var target:Dictionary=tracked[id]
			var dir:=tracking_direction(target)
			if dir.is_finite() and dir.length_squared()>.5:
				command_direction(dir,target.kind=="align",target)
	send_steering(true)


func ports() -> Dictionary:
	if not pair_ready():
		return {}
	var a:Dictionary=feed.bodies[pilot].tags
	var b:Dictionary=feed.bodies[partner].tags
	var pos:=feed.relative(pilot,partner)
	var vel:=feed.relative(pilot,partner,true)
	var pair:={"distance":pos.length(),"speed":vel.length(),"compatible":false}
	if not a.has("port") or not b.has("port") or a.port.id!=b.port.id:
		return pair
	var own:=pose(pilot)
	var other:=pose(partner)
	var first:=own*port_arm(pilot)
	var second:=other*port_arm(partner)
	var shift:Vector3=pos+first-second
	var relative:Vector3=vel+(own*vec(attitude(pilot).omega)).cross(first)-(other*vec(attitude(partner).omega)).cross(second)
	# Target interface +Z points outwards. The same frame resolves all
	# corrections, including the component of velocity due to rotation.
	var axes_target:=Basis(-other.x,other.y,-other.z)
	port_frame=axes_target
	var delta:=axes_target.transposed()*shift
	var rate:=axes_target.transposed()*relative
	var projected:=own.y.slide(axes_target.z)
	var align:Vector3=other.z
	var roll:=0. if projected.length_squared()<1.e-10 else rad_to_deg(axes_target.y.signed_angle_to(projected.normalized(),axes_target.z))
	var gap:=float(delta.z)
	if game.level.has("dock"):
		gap=float(game.dock.data.get("gap_m",gap))
	pair.merge({"gap_m":gap,"closing_m_s":-rate.z,"offset_m":[delta.x,delta.y],"drift_m_s":[rate.x,rate.y],
		"angle_deg":rad_to_deg((-own.z).angle_to(align)),"roll_deg":roll,"align_direction":[align.x,align.y,align.z],
		"frame":axes_target,"rate":rate,"displacement":delta,"locked":game.level.has("dock") and bool(game.dock.data.get("locked",false))})
	pair.compatible=true
	return pair


func port_arm(id:String,display:=false) -> Vector3:
	var center:=vec(center_of_mass(id))
	if display:
		center=feed.motion.com(id,center)
	return vec(feed.bodies[id].tags.port.position_m)-center


static func vec(a: Array) -> Vector3:
	return Vector3(a[0],a[1],a[2])


func pose(id:String) -> Basis:
	var q:Array=attitude(id).get("q",[0.,0.,0.,1.])
	return Basis(Quaternion(q[0],q[1],q[2],q[3]).normalized())


func refresh_track() -> void:
	review.rebuild(self)


func accept_route(receipt:Dictionary,preview:Dictionary) -> void:
	# The receipt carries the newly committed revision before KIN1 arrives.
	# Never promote another branch if the operator edited during the request.
	future=FlightForecast.new()
	var plan:Dictionary=receipt.result
	plan_ends.erase(pilot)
	if review.draft.has(pilot) and preview.get("plan_id")==plan.plan_id and preview.get("revision")==plan.revision:
		plan_ends[pilot]=times[-1]
		future.store(pilot,receipt,times,review.draft,forecast_fuel,plan.nodes,false,{pilot:true})
	restore_forecast()


func restore_forecast() -> void:
	review.current()
	review.draft={}
	review.ideal={}
	review.nodes=future.markers
	review.all_ships=future.all_ships
	review.requested=future.requested
	times=future.times
	forecast_fuel=future.fuel
	horizon=0. if times.is_empty() else times[-1]-feed.clock
	feed.tracks=sky_tracks if times.is_empty() else future.paths
	feed.forecast_revision+=1
	refresh_track()


func update_forecast() -> bool:
	if future.expired(pilot,game.api.header,feed.clock):
		future=FlightForecast.new()
		if review.draft.is_empty():
			restore_forecast()
			return true
	if not times.is_empty():
		horizon=maxf(0.,times[-1]-feed.clock)
		if review.time()<feed.clock:
			review.current()
	return false


func bind_sky(paths:Dictionary) -> void:
	review.clear_sky_cache()
	var fresh:Dictionary={}
	for id in paths:
		fresh[id]=paths[id][id]
	sky_tracks=fresh
	feed.sky_paths=paths
	if times.is_empty():
		feed.tracks=sky_tracks
	feed.forecast_revision+=1
	refresh_track()


func bind_prediction(packet:Dictionary) -> void:
	review.all_ships=false
	review.requested={pilot:true}
	times=PackedFloat64Array(packet.times_s)
	forecast_fuel=packet.fuel_samples_kg
	var shared:Dictionary={}
	var impulses:Dictionary=packet.get("impulses",{})
	for id in packet.reference_states:
		shared[id]=track(packet.reference_states[id])
		if impulses.get("references",{}).has(id):
			feed.Sampling.split_impulses(shared[id],impulses.references[id],0.)
	for path in packet.tracks:
		var data:=shared.duplicate()
		if not path.states.is_empty():
			data[path.id]=track(path.states)
			if shared.has(path.origin):
				feed.Sampling.mark_sparse_arcs(data[path.id],shared[path.origin])
			if impulses.has(path.kind):
				feed.Sampling.split_impulses(data[path.id],impulses[path.kind],0.)
		match path.kind:
			"base": feed.tracks=data
			"draft":
				for id in packet.get("draft_states",{}):
					data[id]=track(packet.draft_states[id])
				if data.has(path.id) and not impulses.has(path.kind):
					feed.Sampling.split_impulses(data[path.id],packet.get("nodes",[]),packet.effective_s)
				review.draft=data
			"ideal": review.ideal=data
	review.nodes=[]
	for node in packet.get("nodes",[]):
		review.nodes.append({"node_id":node.id,"time_s":packet.effective_s+node.at_s,"duration_s":node.duration_s})
	feed.forecast_revision+=1
	horizon=times[-1]-feed.clock
	refresh_track()


func track(states:Array,epochs:Array=[]) -> Dictionary:
	var data:=PackedFloat64Array()
	for i in states.size():
		data.append(times[i] if epochs.is_empty() else epochs[i])
		data.append_array(PackedFloat64Array(states[i]))
	return {"a":data,"stride":7,"trajectory_id":instance,"snapshot_id":instance}


func can_aim() -> bool:
	return feed.ready and not pilot.is_empty() and not game.level.has("dock") and feed.bodies[pilot].tags.get("rotational",false) and game.api.commands.has("attitude.hold") and not is_finite(review.time()) and review.event_frame.is_empty() and not game._cruise


func tracking_direction(target:Dictionary) -> Vector3:
	match target.kind:
		"align": return pose(target.id).z if pair_ready() and target.id==partner else Vector3.ZERO
		"body": return feed.relative(target.id,pilot).normalized()
		"xyz","rtn":
			var i:=int(target.id)
			var axes_target:=Basis.IDENTITY if target.kind=="xyz" else node_frame()
			return axes_target[i%3]*(1. if i<3 else -1.)
	return Vector3.ZERO


func command_direction(dir:Vector3, align:=false, tracking:={}) -> void:
	if not can_aim() or not dir.is_finite() or dir.is_zero_approx():
		return
	var frame:=axes()
	var desired:=Geo.look(-dir.normalized(),frame.z,frame.y)
	if align and pair_ready():
		desired=Geo.look(-dir.normalized(),pose(partner).y,pose(partner).x)
	hold(desired,tracking)


func command_roll(degrees:float) -> void:
	var previous:=basis_for(pilot,"goal")
	hold(Basis(-previous.z,deg_to_rad(degrees))*previous,tracked.get(pilot,{}))


func hold(desired:Basis,tracking:={}) -> void:
	if not can_aim() or not desired.is_finite():
		return
	var q:=desired.orthonormalized().get_rotation_quaternion()
	var v:=[float(q.x),float(q.y),float(q.z),float(q.w)]
	var mag:=sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2]+v[3]*v[3])
	for i in 4:
		v[i]/=mag
	pending_direction=-desired.z
	steering.queue(game.api,pilot,v,tracking)
	point_sequence+=1
	send_steering()


func stop_hold() -> void:
	if not feed.ready or pilot=="" or game.level.has("dock") or not game.api.commands.has("attitude.stop"):
		return
	if game._cruise:
		game._stop_seek()
	tracked.erase(pilot)
	pending_direction=-basis_for(pilot).z
	steering.queue(game.api,pilot)
	point_sequence+=1
	send_steering()


func send_steering(after_frame:=false) -> void:
	if not steering.dispatch(game.api,after_frame):
		notice.emit(Catalog.t("姿态控制器不可用。"))


func reply(packet:Dictionary) -> void:
	var pending:Dictionary=steering.receive(packet)
	if pending.is_empty():
		return
	if pending.has("pause_failed"):
		notice.emit(Catalog.t("未能暂停仿真，姿态指令未发送。"))
		game._refresh()
		return
	var id:String=pending.id
	if packet.ok:
		if not pending.q.is_empty():
			targets[id]=pending.q
		else:
			targets.erase(id)
			notice.emit(Catalog.t("已解除姿态控制，保留当前角速度。"))
		tracked.erase(id)
		if not steering.busy() and not pending.tracking.is_empty() and id==pilot:
			tracked[id]=pending.tracking
		if steering.resume_pending and not steering.busy():
			if game.api.paused and not game.at_limit() and game._clock_request=="" and game._pending=="":
				game._clock_request=steering.resume(game.api)
			else:
				steering.cancel_resume()
	else:
		notice.emit(Catalog.t("姿态命令被拒绝。"))
	game.ui.update_values()
	game.ui.field.refresh()
