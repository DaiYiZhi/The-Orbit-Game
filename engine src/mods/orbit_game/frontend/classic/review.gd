extends RefCounted
## All displayed samples for one branch belong to a single immutable forecast.
const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Coordinates = preload("res://mods/orbit_game/frontend/classic/coordinates.gd")
var pinned := NAN
var hover := NAN
var side := "left"
var branch := "base"
var fixed_branch := "base"
var fixed_side := "left"
var watched := {}
var selected_lines:Dictionary={}
var selection:Dictionary={}
## Only explicit line actions mutate watched. A one-shot group forecast
## owns a snapshot of its requested IDs, independent of the live selection.
var requested:Dictionary={}
var hidden:Dictionary={}
var line_revision:=0
var show_future:=true
var all_ships:=false
var show_sky:=true
var groups := []
var draft := {}
var ideal := {}
var nodes := []
var frames := []
var path_revision := 0
var replay := {}
var candidates := []
var sticky := {}
var event_frame := {}
var _sky_cache:Dictionary={}


func time() -> float:
	return hover if is_finite(hover) else pinned


func shows_live_time(feed) -> bool:
	# A pin at the clock (including T+0) has a real matching pose, even
	# before the first forecast arrives. Draft and ideal paths stay isolated.
	var t := time()
	return not is_finite(t) or (branch=="base" and t==feed.display_clock)


func current() -> void:
	pinned = NAN
	hover = NAN
	side = "left"
	branch = "base"
	fixed_branch = "base"
	fixed_side = "left"
	sticky.clear()
	candidates.clear()
	event_frame.clear()


func pin(t: float, edge := "left", path := "base") -> void:
	event_frame.clear()
	hover = NAN
	pinned = t
	fixed_side = edge
	fixed_branch = path
	leave()


func leave() -> void:
	hover = NAN
	side = fixed_side
	branch = fixed_branch
	sticky = {}
	candidates = []


func remember(feed) -> void:
	var revision := int(feed.frame.get("origin_revision",-1))
	if not frames.is_empty() and (feed.clock < frames.back().time or feed.scale != frames.back().scale or frames.back().origin_revision != revision):
		frames.clear()
	var events: Array = feed.frame.get("trajectory_events",[])
	var cut: bool = feed.frame.get("trajectory_break",false)
	if frames.is_empty() or feed.clock-frames.back().time >= .25 or cut or not events.is_empty():
		if frames.size() >= (240 if feed.info.get("scene",{}).get("fleet",false) else 720):
			frames.pop_front()
		frames.append({"time":feed.clock,"rows":feed.rows,"slots":feed.slots,
			"origin_revision":revision,"frame":feed.inertial_shift,"pair":feed.pair_ids,"delta":feed.pair_state,
			"scale":feed.scale,"cut":cut,"events":events})


func _flush_history(id: String, xyz: PackedFloat64Array, times: PackedFloat64Array, ongoing := false) -> void:
	if times.size() >= 2 or (ongoing and not times.is_empty()):
		groups.append({"xyz":xyz,"times":times,"id":id,"branch":"history","ongoing":ongoing})


func _history(id: String, ref: String, points: Dictionary) -> void:
	var xyz := PackedFloat64Array()
	var times := PackedFloat64Array()
	var prior := -INF
	for snap in frames:
		var known: bool = snap.slots.has(id) and (ref=="" or snap.slots.has(ref) or points.has(ref))
		if snap.cut or not known:
			_flush_history(id,xyz,times)
			xyz = PackedFloat64Array()
			times = PackedFloat64Array()
		if not known:
			prior = snap.time
			continue
		for event in snap.events:
			if event.time_s < prior or event.time_s > snap.time:
				continue
			for edge in ["left","right"]:
				if edge == "right":
					_flush_history(id,xyz,times)
					xyz = PackedFloat64Array()
					times = PackedFloat64Array()
				var states: Dictionary = event.get(edge,{})
				if states.has(id) and (ref == "" or states.has(ref)):
					times.append(event.time_s)
					for d in 3:
						var origin := float(states[ref][0][d]) if ref != "" else 0.
						var offset := Coordinates.offset(snap.frame,event.time_s,d) if ref=="" else 0.
						xyz.append((states[id][0][d]-origin)*snap.scale+offset)
		if points.has(ref):
			var delta := Coordinates.virtual_displacement(snap.rows,snap.slots,id,ref,snap.scale,snap.frame,snap.time,points)
			if not delta.is_empty():
				times.append(snap.time)
				xyz.append_array(delta)
			else:
				_flush_history(id,xyz,times)
				times = PackedFloat64Array()
				xyz = PackedFloat64Array()
			prior = snap.time
			continue
		times.append(snap.time)
		xyz.append_array(Coordinates.displacement(snap.rows,snap.slots,id,ref,snap.scale,
				snap.frame,snap.time,snap.pair,snap.delta))
		prior = snap.time
	_flush_history(id,xyz,times,true)


func sync_selection(members:Dictionary) -> void:
	if members==selection:
		return
	for id in selected_lines.keys():
		if not members.has(id):
			selected_lines.erase(id)
	for id in members:
		if not selection.has(id):
			hidden.erase(id)
			selected_lines[id]=true
	selection=members.duplicate()
	line_revision+=1


func checked(id:String) -> bool:
	return watched.has(id) or selected_lines.has(id)


func checked_ids() -> Array:
	var ids:=watched.duplicate()
	ids.merge(selected_lines)
	return ids.keys()


func set_line(id:String,enabled:bool) -> void:
	line_revision+=1
	if enabled:
		hidden.erase(id)
		watched[id]=true
	else:
		watched.erase(id)
		selected_lines.erase(id)
		hidden[id]=line_revision
	if sticky.get("id")==id or not enabled:
		leave()


func clear_ship_lines(model) -> void:
	line_revision+=1
	# A draft temporarily replaces the displayed paths. Clear the stored
	# forecast's lines too, so discarding the draft cannot bring them back.
	for id in model.ship_ids:
		if focused(id) or all_ships or model.future.requested.has(id) or model.future.all_ships:
			hidden[id]=line_revision
		watched.erase(id)
	selected_lines.clear()
	leave()


func reveal_temporary(ids:Array,started:int) -> void:
	# A paged request can finish after one row was hidden. Keep that edit
	# without discarding the rest of this explicitly requested group.
	for id in ids:
		if hidden.get(id,0)<=started:
			hidden.erase(id)
	line_revision+=1


func focused(id:String) -> bool:
	return checked(id) or requested.has(id)


func line_enabled(model,id:String) -> bool:
	if hidden.has(id):
		return false
	if focused(id):
		return true
	if model.ships.has(id):
		return show_sky and all_ships and model.feed.tracks.has(id)
	return show_sky and (model.feed.tracks.has(id) or model.feed.sky_paths.has(id))


func temporary_line(model,id:String) -> bool:
	return model.ships.has(id) and not checked(id) and show_future and line_enabled(model,id)


func _predicted_ids(model) -> Array:
	var ids:Array=[]
	if not show_future:
		return ids
	for id in model.world_ids:
		if line_enabled(model,id):
			ids.append(id)
	var candidates:Array
	if bulk_paths():
		var interactive:Dictionary=watched.duplicate() if watched.size()<=32 else {}
		if selected_lines.size()<=32:
			interactive.merge(selected_lines)
		for key in [model.pilot,model.selected,model.partner,model.plot.focus_ship]:
			interactive[key]=true
		candidates=interactive.keys()
	else:
		candidates=model.feed.tracks.keys()
	for id in candidates:
		if model.ships.has(id) and model.feed.tracks.has(id) and line_enabled(model,id) and not context_ship(model,id):
			ids.append(id)
	return ids


func bulk_paths() -> bool:
	return all_ships or requested.size()>32 or watched.size()>32 or selected_lines.size()>32


func context_ship(model,id:String) -> bool:
	# Both renderers consume the same visibility decision. The mesh only
	# changes how visible lines are drawn and cannot revive a cached path.
	if not show_future or not bulk_paths() or not line_enabled(model,id):
		return false
	if id==model.pilot or id==model.partner or id==model.selected or id==model.plot.focus_ship:
		return false
	if watched.has(id) and watched.size()<=32:
		return false
	if selected_lines.has(id) and selected_lines.size()<=32:
		return false
	return true


func rebuild(model) -> void:
	path_revision += 1
	groups.clear()
	var feed = model.feed
	var ref: String = model.reference
	var plot = model.get("plot")
	if plot and plot.active():
		var ids := _predicted_ids(model)
		for id in ids:
			if id!=plot.anchor:
				add_relative(model,id,"base")
	else:
		for id in watched:
			if feed.slots.has(id):
				_history(id,ref,feed.lagrange.points)
		var tracks := tracks_for(feed,"base",ref)
		for id in _predicted_ids(model):
			if not feed.slots.has(id):
				continue
			if id!=ref:
				add_path(tracks_for(feed,"base",ref,id) if feed.sky_paths.has(id) else tracks,
					id,ref,feed.scale,feed.display_clock,"base",feed.inertial_shift)
	_add_draft(model)


func refresh_draft(model) -> void:
	# The paused preview changes only its own branches. Keep the existing
	# base, including any event splits and the moving reference trajectory.
	path_revision += 1
	groups = groups.filter(func(group): return group.branch not in ["draft","ideal"])
	_add_draft(model)


func _add_draft(model) -> void:
	if not show_future or draft.is_empty() or model.pilot=="" or hidden.has(model.pilot):
		return
	var feed = model.feed
	var ref: String = model.reference
	var plot = model.get("plot")
	for path in ["ideal","draft"]:
		if path=="ideal" and ideal.is_empty():
			continue
		if plot and plot.active():
			add_relative(model,model.pilot,path)
		else:
			add_path(tracks_for(feed,path,ref),model.pilot,ref,1.,feed.clock,path,feed.inertial_shift)


func add_relative(model, id: String, path: String) -> void:
	var plot = model.plot
	var projection: Dictionary = plot.projection(model,id,path)
	if projection.is_empty():
		return
	for part in Sampling.segments({},id,plot.anchor,1.,model.feed.display_clock,PackedFloat64Array(),projection):
		part.id = id
		part.branch = path
		groups.append(part)


func refresh_history(model) -> void:
	if model.get("plot") and model.plot.active():
		return
	var predictions := groups.filter(func(group): return group.branch!="history")
	groups.clear()
	for id in watched:
		if model.feed.slots.has(id):
			_history(id,model.reference,model.feed.lagrange.points)
	groups.append_array(predictions)


func add_path(tracks: Dictionary, id: String, ref: String, scale: float, since: float, path: String, frame: PackedFloat64Array) -> void:
	if not tracks.has(id) or (ref!="" and not tracks.has(ref)):
		return
	# Display-only Rail bundles are independent of the spacecraft forecast.
	# Reuse geometry only while the exact same bundle and epoch are bound.
	var cache:bool=path=="base" and tracks[id].get("sky_path",false) and (ref=="" or tracks[ref].get("sky_path",false))
	if cache:
		var old:Dictionary=_sky_cache.get(id,{})
		if old.get("ref")==ref and old.since==since and old.scale==scale and old.frame==frame and is_same(old.tracks,tracks):
			groups.append_array(old.parts)
			return
	var parts:=Sampling.segments(tracks,id,ref,scale,since,frame)
	for part in parts:
		part.id = id
		part.branch = path
		groups.append(part)
	if cache:
		_sky_cache[id]={"ref":ref,"since":since,"scale":scale,"frame":frame,"tracks":tracks,"parts":parts}


func clear_sky_cache() -> void:
	_sky_cache.clear()


func tracks_for(feed, path: String, ref := "", subject := "", at:=NAN) -> Dictionary:
	var tracks: Dictionary = ideal if path=="ideal" else draft if path=="draft" else feed.tracks
	# Use the same-time reference samples delivered with each curve. A
	# shorter reference path must not cut off a planet's displayed orbit.
	if path=="base" and feed.sky_paths.has(subject):
		var bundle:Dictionary=feed.sky_paths[subject]
		var samples:PackedFloat64Array=bundle[subject].a
		if is_finite(at) and (at<samples[0] or at>samples[-7]):
			# The shared prediction can outlive the chosen display length.
			return Sampling.with_point(tracks,ref,feed.lagrange.points)
		if ref=="" or bundle.has(ref) or (feed.lagrange.points.has(ref) and bundle.has(feed.lagrange.points[ref].a) and bundle.has(feed.lagrange.points[ref].b)):
			tracks=bundle
		elif tracks.has(ref) and not feed.sky_paths.has(ref):
			var pair:Dictionary={}
			pair[subject]=bundle[subject]
			pair[ref]=tracks[ref]
			tracks=pair
	return Sampling.with_point(tracks,ref,feed.lagrange.points)


func sample_scene(model, path: String, t: float, shift := PackedFloat64Array([0.,0.,0.])) -> Dictionary:
	var feed = model.feed
	var tracks := tracks_for(feed,path,model.reference)
	var factor: float = 1. if path in ["ideal","draft"] else feed.scale
	var ref: String = model.reference
	var result := {}
	for id in tracks:
		if not show_future or feed.lagrange.points.has(id) or not line_enabled(model,id):
			continue
		var a: PackedFloat64Array
		if model.get("plot") and model.plot.active():
			a = model.plot.sample(model,id,t,side,path)
		else:
			var source:=tracks_for(feed,path,ref,id,t) if feed.sky_paths.has(id) else tracks
			a = Sampling.relative(source,id,ref,t,side,factor,feed.inertial_shift)
		if a.is_empty():
			continue
		var row := {"p":Sampling.translated(a,[],1.,shift)}
		if a.size()==6:
			row.v = Vector3(a[3],a[4],a[5])
		result[id] = row
	return result


func relative(model, first: String, second: String, path: String) -> Dictionary:
	var feed = model.feed
	if not is_finite(time()):
		if not (feed.slots.has(first) or feed.lagrange.points.has(first)) or (second!="" and not (feed.slots.has(second) or feed.lagrange.points.has(second))):
			return {}
		var p: Vector3 = feed.relative(first,second)
		return {"p":p,"v":feed.relative(first,second,true)} if p.is_finite() else {}
	var tracks := Sampling.with_point(tracks_for(feed,path,second,first,time()),first,feed.lagrange.points)
	var scale: float = 1. if path in ["ideal","draft"] else feed.scale
	var a := Sampling.relative(tracks,first,second,time(),side,scale,feed.inertial_shift)
	if a.is_empty():
		return {}
	var result := {"p":Vector3(a[0],a[1],a[2])}
	if a.size()==6:
		result.v = Vector3(a[3],a[4],a[5])
	return result


## Retain exact event samples only. An absent or differently timed ship
## must not be presented as a historical position.
func recall(event: Dictionary) -> void:
	current()
	event_frame = event.duplicate(true)
	if event.has("q") and event.get("bodies",[]).size()==1:
		event_frame.attitudes = {event.bodies[0]:event}
	for i in range(frames.size()-1,-1,-1):
		var snap: Dictionary = frames[i]
		if snap.time==event.time_s:
			event_frame.snapshot = snap
			break


func event_position(id: String,origin: String) -> Vector3:
	var positions: Dictionary = event_frame.get("positions_m",{})
	if positions.get(id) is Array and (origin=="" or positions.get(origin) is Array):
		var a: Array = positions[id]
		var b: Array = positions.get(origin,[0.,0.,0.])
		if a.size()==3 and b.size()==3:
			return Vector3(a[0]-b[0],a[1]-b[1],a[2]-b[2])
	var snap: Dictionary = event_frame.get("snapshot",{})
	if snap.is_empty() or not snap.slots.has(id) or (origin!="" and not snap.slots.has(origin)):
		return Vector3.INF
	var delta := Coordinates.displacement(snap.rows,snap.slots,id,origin,snap.scale,snap.frame,snap.time,snap.pair,snap.delta)
	return Vector3(delta[0],delta[1],delta[2])
