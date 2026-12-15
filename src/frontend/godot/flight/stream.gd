extends RefCounted
## Keep wire coordinates as doubles until subtraction.
signal catalog
signal snapshot
signal forecast_changed
signal message(packet: Dictionary)
signal lost
signal step_sample(header: Dictionary, state: PackedFloat64Array)

const Sampling = preload("res://flight/sampling.gd")
const Coordinates = preload("res://flight/coordinates.gd")
var lagrange = preload("res://flight/lagrange.gd").new()
var scene := ""
var trial_ship := ""
var frame := {}
var craft_status := {}
var url := ""
var socket: WebSocketPeer
var reconnect_at := 0
var subscribed := false
var info := {}
var bodies := {}
var order := []
var slots := {}
var by_index := {}
var rows := PackedFloat64Array()
var inertial_shift := PackedFloat64Array()
var pair_ids := []
var pair_state := PackedFloat64Array()
var pending_forecast := {}
var motion = preload("res://flight/motion.gd").new()
var pending_cut := false
var prediction_context := -1
var prediction_motion := -1
var track_context := -1
var track_motion := -1
var replay := {}
var display_rows: PackedFloat64Array:
	get:
		if not replay.is_empty():
			return replay.rows
		return rows if motion.samples.is_empty() else motion.rows
var display_clock: float:
	get:
		if not replay.is_empty():
			return replay.t
		return clock if motion.samples.is_empty() else motion.clock
var timing := {}
var tracks := {}
var forecast_revision := 0
var window := {}
# Event-side knots belong to display tracks. FT3 deltas extend only the
# unmodified fixed-time rail grid retained here.
var rail_grid := {}
var clock := 0.0
var layout := {}
var scale := 1.0
var metric := false
var error := ""
var ready := false
var sequence := 0


func clear_state() -> void:
	lagrange.points.clear()
	lagrange.systems.clear()
	craft_status.clear()
	replay = {}
	ready = false
	clock = 0.
	metric = false
	scale = 1.
	frame = {}
	rows = PackedFloat64Array()
	inertial_shift = PackedFloat64Array()
	pair_ids = []
	pair_state = PackedFloat64Array()
	pending_forecast = {}
	motion.clear()
	pending_cut = false
	prediction_context = -1
	prediction_motion = -1
	track_context = -1
	track_motion = -1
	tracks.clear()
	window.clear()
	rail_grid.clear()
	layout.clear()
	timing.clear()
	bodies.clear()
	slots = {}
	order.clear()
	by_index.clear()
	info = {}


func close() -> void:
	if socket:
		socket.close()
	socket = null
	if not scene.is_empty():
		url = ""
	subscribed = false
	clear_state()
	lost.emit()
	reconnect_at = Time.get_ticks_msec() + 1800


func poll() -> void:
	if not socket:
		if url.is_empty() or Time.get_ticks_msec() < reconnect_at:
			return
		socket = WebSocketPeer.new()
		socket.inbound_buffer_size = 32 * 1024 * 1024
		if socket.connect_to_url(url) != OK:
			close()
			return
	socket.poll()
	if socket.get_ready_state() == WebSocketPeer.STATE_CLOSED:
		close()
		return
	if socket.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	if not subscribed and not scene.is_empty():
		var auth := {"auth":OS.get_environment("THE_ORBIT_GAME_FLIGHT_KEY"),"scene":scene}
		if scene=="ferry" and trial_ship!="":
			auth.trial_ship = trial_ship
		subscribed = send(auth)
	elif not subscribed:
		subscribed = send({"type":"display_subscribe", "state_format":"the_orbit_game.live-state.v1",
				"kinematic_format":"the_orbit_game.kinematics.v1", "frame_credit":1,
				"future_format":"the_orbit_game.rail-window.v1"})
	var start := Time.get_ticks_usec()
	while socket and socket.get_available_packet_count() > 0:
		var data := socket.get_packet()
		if socket.was_string_packet():
			var packet = JSON.parse_string(data.get_string_from_utf8())
			if packet is Dictionary:
				control(packet)
		elif not binary(data):
			error = "无效显示帧，正在重新连接"
			close()
			return
		if Time.get_ticks_usec() - start > 6000:
			break


func send(packet: Dictionary) -> bool:
	return socket != null and socket.get_ready_state() == WebSocketPeer.STATE_OPEN and socket.send_text(JSON.stringify(packet, "", true, true)) == OK


func request_basis() -> Dictionary:
	if scene.is_empty() or not frame.has("frame_sequence"):
		return {}
	return {"basis_frame_sequence":int(frame.frame_sequence),
			"basis_context_revision":int(frame.get("context_revision",0)),
			"origin_revision":int(frame.get("origin_revision",0))}


func command(name: String, fields := {}) -> String:
	if not ready:
		return ""
	sequence += 1
	var id := "godot-%s-%s" % [Time.get_ticks_usec(), sequence]
	var request := {"type":"command", "target":"streamer", "command":name,
			"request_id":id, "stream_instance_id":info.get("stream_instance_id", "")}
	if info.has("sim_core_protocol"):
		request.command_id = id
	if name in ["maneuver.preview","maneuver.abort","flight.window","flight.transfer","flight.transfer_windows"]:
		request.merge(request_basis())
	request.merge(fields)
	return id if send(request) else ""


func control(p: Dictionary) -> void:
	match p.get("type", ""):
		"init":
			var old_timing = timing.duplicate()
			var same: bool = info.get("stream_instance_id", "") == p.get("stream_instance_id", null)
			var old_crafts := craft_status.duplicate()
			var replacing := not info.is_empty() and not same
			clear_state()
			if replacing:
				lost.emit()
			if same:
				timing = old_timing
				craft_status = old_crafts
			info = p
			var caps: Dictionary = info.get("maneuver_capabilities", {})
			var unit = caps.get("meters_per_unit")
			if not unit:
				unit = {"m":1.0, "km":1000.0, "cm":0.01}.get(info.get("units", {}).get("position", ""))
			metric = unit != null and float(unit) > 0 and float(p.get("position_scale", 1)) > 0
			scale = float(unit) / float(p.get("position_scale", 1)) if metric else 1.0
			for row in p.bodies:
				var key := str(row.get("body_id", row.id))
				if key.is_empty():
					key = str(row.idx)
				slots[key] = order.size()
				order.append(key)
				by_index[int(row.idx)] = key
				bodies[key] = row
			catalog.emit()
		"state_layout":
			layout = p
		"state":
			if not p.has("bodies") or p.bodies.size() != order.size():
				return
			var next := PackedFloat64Array()
			next.resize(6 * order.size())
			for row in p.bodies:
				var id = by_index.get(int(row.idx))
				if not id:
					return
				var k: int = slots[id] * 6
				for field in ["x","y","z","vx","vy","vz"]:
					var num = row.get(field)
					if num == null or not is_finite(float(num)):
						return
					next[k] = num
					k += 1
			accept(p, next)
		"stream_delivery":
			if not p.get("connected", false):
				clear_state()
				lost.emit()
		"runtime_seek":
			if p.get("ok", false):
				ready = false
				motion.clear()
				pending_cut = true
				pending_forecast = {}
				window.clear()
				rail_grid.clear()
				tracks.clear()
				lost.emit()
		"runtime_timing":
			if p.get("ok", true):
				if p.get("paused",true) or timing.get("time_scale",1) != p.get("time_scale",1):
					motion.clear()
				timing = p
		"maneuver_event","flight.event":
			if not scene.is_empty() and p.get("stream_instance_id") == info.get("stream_instance_id"):
				if p.type=="maneuver_event" or p.get("event",{}).get("kind")!="contact":
					motion.clear()
				if p.type=="maneuver_event" or p.get("event",{}).get("kind")=="locked":
					pending_cut = true
		"body_visuals":
			if p.get("ok",true) and p.get("stream_instance_id",info.get("stream_instance_id"))==info.get("stream_instance_id"):
				for item in p.get("bodies",[]):
					var body_id: String = by_index.get(int(item.get("idx",-1)),"")
					if bodies.has(body_id) and item.get("visual") is Dictionary:
						bodies[body_id].visual = item.visual
		"maneuver_result":
			if p.get("ok",false) and p.get("state") is Dictionary and p.state.get("type")=="maneuver_state":
				control(p.state)
		"maneuver_state":
			if p.get("stream_instance_id") == info.get("stream_instance_id"):
				craft_status.clear()
				for craft in p.get("crafts",[]):
					craft_status[craft.body_id] = craft
				# A new forecast can arrive before its first KIN1 if the
				# preceding frame still occupies the client's frame credit.
				prediction_context = int(p.get("context_revision",-1))
				prediction_motion = int(p.get("motion_revision",-1))
		"future_trails":
			var next := {}
			for t in p.get("trails", []):
				var arr := PackedFloat64Array()
				for pt in t.get("points", []):
					if pt is Array and pt.size() >= 4:
						arr.append_array(PackedFloat64Array(pt.slice(0,4)))
				next[by_index.get(int(t.get("idx", t.get("source_index", -1))), "")] = {"a":arr, "stride":4}
			_receive_forecast(p,next,{}, {})
	message.emit(p)


func _merge_metadata(p: Dictionary) -> Dictionary:
	# Only copy a mapping when it changes. Motion samples retain the prior
	# attitude map and the immutable records for untouched ships.
	var merged := p.duplicate()
	for key in ["attitudes","fuel"]:
		var previous: Dictionary = frame.get(key,{})
		var patch: Dictionary = p.get(key,{})
		if patch.is_empty():
			merged[key] = previous
		else:
			var updated := previous.duplicate()
			updated.merge(patch,true)
			merged[key] = updated
	# A shared burn can move thousands of mass centres without changing
	# any orientation. Keep those vectors separate from the pose records.
	var centers: Dictionary = frame.get("centers",{})
	var changes: Array = p.get("com_updates",[])
	if not changes.is_empty() or (not centers.is_empty() and not p.get("attitudes",{}).is_empty()):
		centers = centers.duplicate()
		for id in p.get("attitudes",{}):
			centers.erase(id)
		for group in changes:
			for slot in group.slots:
				centers[order[int(slot)]] = group.com_body_m
	merged.centers = centers
	return merged


# A local forecast is sent independently of the KIN1 frame credit. Retain at
# most one future generation and never publish it over an older live frame.
func _compare_generation(p: Dictionary, current: Dictionary) -> int:
	var ahead := false
	for key in ["origin_revision","context_revision","motion_revision"]:
		var incoming := int(p.get(key,-1))
		var active := int(current.get(key,-1))
		if incoming < active:
			return -1
		if incoming > active:
			ahead = true
	return 1 if ahead else 0


func matches_preview(result: Dictionary) -> bool:
	return scene.is_empty() or not frame.has("origin_revision") or _compare_generation(result,frame)==0


func _receive_forecast(p: Dictionary, next: Dictionary, w: Dictionary, grid: Dictionary) -> void:
	if not scene.is_empty():
		if p.get("stream_instance_id",info.get("stream_instance_id")) != info.get("stream_instance_id"):
			return
		if p.has("origin_revision") or frame.has("origin_revision"):
			var comparison := _compare_generation(p,frame)
			if comparison < 0:
				return
			if comparison > 0:
				if pending_forecast.is_empty() or _compare_generation(p,pending_forecast.header)>=0:
					pending_forecast = {"header":p,"tracks":next}
				return
	window = w
	rail_grid = grid
	tracks = next
	forecast_revision += 1
	track_context = int(p.get("context_revision",prediction_context))
	track_motion = int(p.get("motion_revision",prediction_motion))
	Sampling.bind_events(tracks,p.get("trajectory_events",[]))
	forecast_changed.emit()


func accept(p: Dictionary, values: PackedFloat64Array, kin := false, received_usec := Time.get_ticks_usec()) -> void:
	var t := float(p.get("authoritative_time_s", p.get("t", p.get("time", 0))))
	var local_kin := kin and not scene.is_empty()
	if local_kin and (p.get("stream_instance_id") != info.get("stream_instance_id") or (ready and p.get("frame_sequence",0) < frame.get("frame_sequence",0))):
		return
	if local_kin and ready and int(p.get("origin_revision",-1)) < int(frame.get("origin_revision",-1)):
		return
	if local_kin and p.has("journey_primary") and bodies.has("SC-01") and bodies.has(p.journey_primary):
		bodies["SC-01"].tags.primary = p.journey_primary
	if local_kin and p.get("metadata_delta",false):
		if not ready or not frame.has("attitudes") or not frame.has("fuel"):
			return
		p = _merge_metadata(p)
	var new_origin: bool = local_kin and ready and p.get("origin_revision") != frame.get("origin_revision")
	var pair: Dictionary = p.get("pair_delta",{}) if local_kin else {}
	var ids: Array = pair.get("ids",[])
	var delta := PackedFloat64Array(pair.get("state",[]))
	if ids.size()!=2 or delta.size()!=6 or ids[0]==ids[1] or not slots.has(ids[0]) or not slots.has(ids[1]):
		ids = []
		delta = PackedFloat64Array()
	var new_motion: bool = local_kin and ready and p.get("motion_revision") != frame.get("motion_revision")
	var new_context: bool = local_kin and ready and p.get("context_revision") != frame.get("context_revision")
	var cut: bool = pending_cut or new_motion or new_origin or (ready and pair_ids!=ids)
	pending_cut = false
	if new_motion or new_context or new_origin:
		var current_context: bool = track_context == int(p.get("context_revision",-1))
		var current_motion: bool = track_motion == int(p.get("motion_revision",-1))
		if new_origin or not current_context or (new_motion and not current_motion and not (new_context and track_motion < 0)):
			tracks.clear()
			forecast_revision += 1
			window.clear()
			rail_grid.clear()
	if ready and t < clock:
		cut = true
		pending_forecast = {}
		tracks.clear()
		window.clear()
		rail_grid.clear()
		lost.emit()
	if p.get("trajectory_break", false) or p.get("trajectory_events"):
		cut = true
		tracks.clear()
		window.clear()
		rail_grid.clear()
	if cut or not local_kin or timing.get("paused",true) or frame.get("context_revision") != p.get("context_revision"):
		motion.clear()
	pair_ids = ids
	pair_state = delta
	if local_kin and (new_origin or not ready):
		inertial_shift = Coordinates.transform(info.get("inertial_origin",{}),p.get("inertial_origin",{}))
	if local_kin and not timing.get("paused",true):
		var rate := float(timing.get("effective_time_scale",timing.get("time_scale",1.)))
		if is_finite(rate) and rate > 0:
			motion.add(t,values,p,rate,received_usec,pair_state)
	frame = p.duplicate() if cut else p
	if new_origin:
		frame.origin_changed = true
	if cut and not p.get("trajectory_events"):
		frame.trajectory_break = true
	rows = values
	clock = t
	ready = not order.is_empty()
	error = ""
	snapshot.emit()
	if not pending_forecast.is_empty():
		var pending := pending_forecast
		pending_forecast = {}
		_receive_forecast(pending.header,pending.tracks,{}, {})


func binary(data: PackedByteArray) -> bool:
	if data.size() < 16:
		return false
	var magic := data.slice(0,8).get_string_from_ascii()
	if magic in ["TOG_FT1","TOG_FT2","TOG_FT3"]:
		return forecast(data, magic)
	if data.size() < 24 or magic not in ["TOG_KIN1","TOG_POS1"]:
		return false
	var kin := magic == "TOG_KIN1"
	var count := data.decode_u32(12)
	var length := data.decode_u32(16)
	var offset := data.decode_u32(20)
	var stride := 6 if kin else 29
	var rev := int(info.get("metadata_revision", -1) if kin else layout.get("revision", -1))
	if data.decode_u32(8) != rev or count != order.size() or offset != ((24 + length + 7) & ~7) or data.size() != offset + count * stride * 8:
		return false
	var p = JSON.parse_string(data.slice(24,24+length).get_string_from_utf8())
	if not p is Dictionary or p.get("type") != "state":
		return false
	if kin and not scene.is_empty() and p.get("metadata_delta",false) and not ready:
		return false
	var next := data.slice(offset).to_float64_array()
	if not kin:
		if layout.bodies.size() != count:
			return false
		var compact := PackedFloat64Array()
		compact.resize(count * 6)
		for i in count:
			var key = by_index.get(int(layout.bodies[i].idx))
			if not key:
				return false
			for j in 6:
				compact[slots[key]*6+j] = next[i*stride+j]
		next = compact
	for x in next:
		if not is_finite(x):
			return false
	if kin and not scene.is_empty() and p.has("step_id"):
		# Step samples consume one frame credit each. They never replace the
		# authoritative state, enter its history or provide a command basis.
		if p.get("stream_instance_id")==info.get("stream_instance_id"):
			step_sample.emit(p,next)
	else:
		accept(p, next, kin)
	if kin and (info.has("sim_core_protocol") or not scene.is_empty()) and p.has("frame_sequence"):
		send({"type":"kinematic_received", "stream_instance_id":info.stream_instance_id, "frame_sequence":int(p.frame_sequence)})
	return true


func resync() -> bool:
	window = {}
	tracks = {}
	rail_grid.clear()
	send({"type":"rail_window_resync"})
	return true


func forecast(data: PackedByteArray, magic: String) -> bool:
	var length := data.decode_u32(8)
	var start := data.decode_u32(12)
	if start != ((16 + length + 7) & ~7) or start > data.size() or data.size() % 8:
		return false
	var p = JSON.parse_string(data.slice(16,16+length).get_string_from_utf8())
	if not p is Dictionary or not p.get("trails") is Array:
		return false
	var w: Dictionary = p.get("rail_window", {})
	if magic == "TOG_FT3" and w.is_empty():
		return false
	var delta: bool = not w.is_empty() and w.first != w.append
	if delta and (window.is_empty() or w.generation != window.generation or w.append != window.stop or w.first < window.first or w.capacity != window.capacity or w.limit != window.limit or window.dt != p.dt):
		return resync()
	var next := {}
	var grid := {}
	var stride := 4 if magic == "TOG_FT1" else 7
	var at := 0
	for item in p.trails:
		var id = by_index.get(int(item.idx))
		var n := int(item.count)
		var end := start + (at+n)*stride*8
		if id == null or next.has(id) or n < 0 or at != int(item.offset) or end > data.size():
			return false
		var a := data.slice(start+at*stride*8,end).to_float64_array()
		if item.kind == "rail" and not w.is_empty():
			if n != w.stop - w.append or w.stop-w.first > w.capacity or w.first > w.append:
				return resync()
			if delta:
				if not rail_grid.has(id) or rail_grid[id].size() != (window.stop-window.first)*7:
					return resync()
				var keep: PackedFloat64Array = rail_grid[id].slice(int(w.first-window.first)*7)
				keep.append_array(a)
				a = keep
			grid[id] = a
		next[id] = {"a":a, "stride":stride}
		at += n
	if p.has("pair_delta"):
		var pair: Dictionary = p.pair_delta
		var count := int(pair.get("count",-1))
		if stride!=7 or not w.is_empty() or count<=0 or int(pair.get("offset",-1))!=at or start+(at+count)*56!=data.size():
			return false
		var pair_data := data.slice(start+at*56).to_float64_array()
		if not Sampling.bind_pair(next,pair.get("ids",[]),pair_data,p.get("trajectory_events",[])):
			return false
		at += count
	if start + at*stride*8 != data.size():
		return false
	if not w.is_empty():
		w.dt = p.dt
	_receive_forecast(p,next,w,grid)
	return true


func relative(a: String, b: String, velocity := false) -> Vector3:
	return _relative(a,b,velocity,false)


func display_relative(a: String, b: String, velocity := false) -> Vector3:
	return _relative(a,b,velocity,true)


func displacement(a: String, b: String, velocity := false, display := false) -> PackedFloat64Array:
	if lagrange.points.has(a) or lagrange.points.has(b):
		var data := display_rows if display else rows
		var dt := display_clock if display else clock
		var frame_shift: PackedFloat64Array = replay.shift if display and not replay.is_empty() else inertial_shift
		return Coordinates.virtual_displacement(data,slots,a,b,scale,frame_shift,dt,lagrange.points,velocity)
	if display and not replay.is_empty():
		return Coordinates.displacement(replay.rows,slots,a,b,scale,replay.shift,replay.t,
				replay.ids,replay.delta,velocity)
	var delayed: bool = display and not motion.samples.is_empty()
	return Coordinates.displacement(display_rows if delayed else rows,slots,a,b,scale,inertial_shift,
			display_clock if delayed else clock,pair_ids,motion.delta if delayed else pair_state,velocity)


func _relative(a: String, b: String, velocity: bool, display: bool) -> Vector3:
	if ready and (lagrange.points.has(a) or lagrange.points.has(b)):
		var offset := displacement(a,b,velocity,display)
		return Vector3(offset[0],offset[1],offset[2]) if not offset.is_empty() else Vector3.INF
	if not ready or not slots.has(a):
		return Vector3.ZERO
	if (b!="" or (inertial_shift.is_empty() and replay.is_empty())) and not Coordinates.pair_sign(pair_ids,a,b):
		var state := display_rows if display else rows
		var k := 3 if velocity else 0
		return relative_rows(state,slots[a]*6+k,state,slots.get(b,-1)*6+k,scale)
	var p := displacement(a,b,velocity,display)
	return Vector3(p[0],p[1],p[2])


static func relative_rows(a, i: int, b, j: int, factor: float) -> Vector3:
	if j < 0:
		return Vector3(a[i]*factor, a[i+1]*factor, a[i+2]*factor)
	return Vector3((a[i]-b[j])*factor, (a[i+1]-b[j+1])*factor, (a[i+2]-b[j+2])*factor)
