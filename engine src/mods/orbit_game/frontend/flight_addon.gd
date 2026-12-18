extends RefCounted
## Flight add-on v1. OrbitGame owns integration with the ordinary map, clock,
## selection and catalogs. Panels receive value snapshots and named operations.
const DIRECTORY := "res://mods/orbit_game/frontend/addons/orbit_combat/"
var flight
var panel
var layer: Control
var available := false
var missiles:=false
var fault := ""
var waiting_catalog := false
var version := -1
var followed := ""
var last_offset := Vector3.ZERO


func setup(ui) -> void:
	flight=ui
	flight.field.overlay.draw.connect(_redraw)


func _redraw() -> void:
	if is_instance_valid(layer):
		layer.queue_redraw()


func close() -> void:
	available=false
	missiles=false
	flight.field.pick_extension=Callable()
	followed=""
	flight.field.sample_focus=Callable()
	fault=""
	waiting_catalog=false
	if is_instance_valid(panel):
		panel.unmount()
		panel.get_parent().remove_child(panel)
		panel.queue_free()
		panel=null
	if is_instance_valid(layer):
		layer.get_parent().remove_child(layer)
		layer.queue_free()
		layer=null
	flight.layers.engage.hide()


func _fault(reason: String) -> void:
	fault=reason
	flight.notify(reason)


func arrive(level: Dictionary) -> void:
	close()
	if level.has("dock") or level.get("count",0)<2:
		return
	var installed:=FileAccess.file_exists(DIRECTORY+"mod.json")
	if level.has("combat_fault"):
		_fault(level.combat_fault)
		return
	if not installed and not level.has("combat_protocol"):
		return
	if not installed or level.get("combat_protocol")!=2:
		_fault("战斗扩展安装不完整，请同时安装配套的面板和后端。")
		return
	var m=JSON.parse_string(FileAccess.get_file_as_string(DIRECTORY+"mod.json"))
	if not m is Dictionary or m.get("application")!="orbit_game" or m.get("id")!="orbit_combat" or m.get("flight_addon")!=1 or m.get("protocol")!=2 or m.get("entry")!="main.gd":
		_fault("战斗面板与当前飞行版本不兼容")
		return
	if level.get("missile_api",0)!=m.get("missile_api",0) or (m.has("missile_api") and m.missile_api!=1):
		_fault("导弹接口不匹配，请同时更新普通飞行和战斗包。")
		return
	var entry=load(DIRECTORY+"main.gd")
	if not entry is GDScript or not entry.can_instantiate():
		_fault("战斗面板加载失败")
		return
	panel=entry.new()
	flight.combat_box.add_child(panel)
	layer=Control.new()
	flight.field.add_child(layer)
	layer.mouse_filter=Control.MOUSE_FILTER_IGNORE
	layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	available=true
	version=int(flight.game.api.header.metadata_revision)
	var bindings:={
		"send":request,"frame":frame,"project":project,"unit":unit,"choose_pair":choose_pair,
		"pose":pose,"nearest":nearest,"notify":flight.notify,"event":log_event,
		"roster_refresh":roster_refresh,"visible_units":visible_units,
		"panel":open_layer,"viewport":map_state,
		"follow":follow,"release":release,"idle":idle,
		"round_changed":round_changed,"show_paths":show_paths}
	panel.mount(bindings,layer)
	missiles=m.get("missile_api",0)==1
	if missiles:
		flight.field.pick_extension=pick_round
	flight.layers.engage.show()
	refresh()


func live() -> bool:
	return available and flight.feed.ready and flight.game.api.ready_state and not waiting_catalog and not is_finite(flight.model.review.time()) and flight.feed.replay.is_empty() and flight.model.review.event_frame.is_empty()


func idle() -> bool:
	var g=flight.game
	return live() and g.api.idle() and g._pending=="" and not g._cruise and not g.searching and g._clock_request==""


func active_battle() -> bool:
	return available and panel.running()


func pick_round(pixel:Vector2,focus:bool) -> bool:
	if not missiles or not live() or not panel.running() or not panel.pick_round(pixel,focus):
		return false
	flight.set_layer("engage",true)
	flight.update_values()
	return true


func selected_round() -> String:
	return panel.selected_round() if missiles and live() and panel.running() else ""


func round_changed() -> void:
	if available:
		flight.update_values()


func show_paths() -> void:
	if available and live():
		flight.field.set_paths_visible(true)
		flight.model.refresh_track()
		flight.field.refresh()
		refresh()


func clear_round() -> void:
	if missiles:
		panel.clear_round()


func focus_round() -> bool:
	if selected_round()=="":
		return false
	panel.focus_round()
	return true


func predict_round() -> void:
	flight.set_layer("engage",true)
	panel.predict_round()


func request(verb: String, args: Dictionary) -> String:
	if not available or waiting_catalog:
		return ""
	var read:=verb in ["status","catalog","configure","solve","nearby"] or (missiles and verb=="predict_missile")
	if not read and (verb not in ["start","end","order","deploy","preview","confirm"] or not live()):
		return ""
	var g=flight.game
	if not read and (g._pending!="" or g._cruise or g.searching):
		return ""
	if not g.preview.is_empty() and (verb in ["start","end","deploy"] or args.get("kind")=="mission"):
		flight.notify("请先确认或放弃当前飞行预览。")
		return ""
	var fields: Dictionary=args.duplicate(true)
	var name:="combat."+verb
	if verb in ["preview","confirm"]:
		if not g.api.paused or not g.preview.is_empty():
			flight.notify("请暂停并先完成或放弃当前机动预览。")
			return ""
		name="stations."+verb
		var members: Array=[]
		for id in args.ships:
			if not flight.model.ships.has(id):
				return ""
			members.append({"id":id,"generation":g.api.body(id).generation})
		fields.members=members
		fields.erase("ships")
	return g.api.send("app.query" if read else "app.command",
			{"verb":name,"args":fields,"wait_for_frame":true})


func reply(packet: Dictionary) -> void:
	if not available or not panel.owns(packet.request_id):
		return
	if packet.get("ok",false) and panel.operation(packet.request_id)=="deploy":
		waiting_catalog=true
	if packet.get("ok",false) and panel.operation(packet.request_id)=="confirm":
		flight.model.future=flight.model.FlightForecast.new()
		flight.model.restore_forecast()
		flight.game.invalidate()
		flight.setup_prediction()
	panel.receive(packet.duplicate(true))


func snapshot() -> void:
	if not available:
		return
	var g=flight.game
	if waiting_catalog and int(g.api.header.metadata_revision)>version:
		version=int(g.api.header.metadata_revision)
		waiting_catalog=false
		flight.model.append_catalog()
		g.invalidate()
		g.api.select(g.pilot)
		flight.setup_choices()
		g.editor.populate()
		flight.roster.refresh()
		flight.setup_prediction()
		panel.roster_changed()
	refresh()
	panel.snapshot()


func refresh() -> void:
	if not available or waiting_catalog:
		return
	if not panel.engaged() and not panel.is_visible_in_tree():
		return
	var m=flight.model
	var g=flight.game
	panel.context({"pilot":m.pilot,"target":m.partner,"selected":m.selected,
		"selection":m.fleet_selection.members.keys(),"revision":m.fleet_selection.revision,
		"show_future":m.review.show_future,"count":m.ship_ids.size(),"paused":g.api.paused,"live":live(),"time":g.api.time_s,
		"orbit_only":g.level.get("orbit_only",false),"seeking":g._cruise,"scale":g.api.time_scale})


func unit(id: String) -> Dictionary:
	if not available or not flight.model.ships.has(id):
		return {}
	var body: Dictionary=flight.feed.bodies[id]
	return {"id":id,"generation":body.generation,"name":flight.model.label(id),"r":body.r,
		"primary":flight.model.primary(id),"type":body.tags.ship_type,"auxiliary":body.tags.get("auxiliary",false)}


func pose(id: String) -> Array:
	if not available or not flight.feed.slots.has(id):
		return []
	var i:=6*int(flight.feed.slots[id])
	return Array(flight.feed.rows.slice(i,i+6))


func nearest(anchor: String,exclude: Array) -> String:
	if not available or not flight.model.ships.has(anchor):
		return ""
	var best:=INF
	var found:=""
	var ignore:={}
	for id in exclude:
		ignore[id]=true
	for id in flight.model.ship_ids:
		if id==anchor or ignore.has(id) or flight.feed.bodies[id].tags.get("auxiliary",false):
			continue
		var d:float=flight.feed.relative(id,anchor).length_squared()
		if d<best:
			best=d
			found=id
	return found


func details(id: String) -> Dictionary:
	if not available or not live():
		return {}
	return panel.marker(id).duplicate()


func roster_refresh() -> void:
	if available and flight.roster.visible:
		flight.roster.last_update=[]
		flight.roster.update_details()


func visible_units() -> Dictionary:
	# Use the same occlusion, interpolation and FP64 subtraction as picking.
	var pixels: Dictionary={}
	for id in flight.field.near.labels:
		var point: Dictionary=flight.field.near.labels[id]
		if point.ship and is_instance_valid(layer) and Rect2(Vector2.ZERO,layer.size).has_point(point.pos):
			pixels[id]=point.pos
	return pixels


func frame(ids: Array) -> void:
	if not available or ids.is_empty():
		return
	for id in ids:
		if not flight.model.ships.has(id):
			return
	flight.field.frame_selection(ids)


func choose_pair(a: String,b: String) -> void:
	if not live() or not flight.model.ships.has(a) or not flight.model.ships.has(b):
		return
	flight.select_ships([a])
	frame([a,b])


func open_layer(key: String) -> void:
	if not available:
		return
	match key:
		"plan": flight.open_plan()
		"roster": flight.toggle_list()
		"formation": flight.open_formation()
		"sky": flight.set_layer("sky",true)
		"events": flight.show_events()
		"current": flight.current()


func log_event(t: float, kind: String, text: String) -> void:
	if available:
		var events: Array=flight.game.recent
		events.push_front([t,kind,text])
		if events.size()>64:
			events.pop_back()


func map_state() -> Dictionary:
	var f=flight.field
	if not live() or f.model.port_view or f.model.plot.rotating or not f.near.visible:
		return {}
	return {"time":flight.feed.display_clock,"span":f.span,"size":f.size,"origin":f.near.origin_id,
		"view":f.camera,"focus":f.focus,"scale":flight.feed.scale}


func project(position: Array, offset: Vector3=Vector3.ZERO) -> Vector2:
	if position.size()<3 or not available:
		return Vector2.INF
	var chart=flight.field.near
	var f=flight.feed
	var point: Vector3
	if f.slots.has(chart.origin_id):
		var i:=6*int(f.slots[chart.origin_id])
		point=Vector3(position[0]-f.display_rows[i],position[1]-f.display_rows[i+1],position[2]-f.display_rows[i+2])
	elif chart.origin_id=="":
		point=Vector3(position[0],position[1],position[2])
	else:
		return Vector2.INF
	return chart.anchor(point+offset)


func _same_view() -> bool:
	var f=flight.field
	return followed!="" and f.focus==followed and f.near.focus_offset==last_offset and not f.near.frame_pair


func _point_offset(position: Array) -> Vector3:
	# Match project() exactly, including interpolation and FP64 subtraction.
	var i:=6*int(flight.feed.slots[followed])
	var rows: PackedFloat64Array=flight.feed.display_rows
	return Vector3(position[0]-rows[i],position[1]-rows[i+1],position[2]-rows[i+2])


func _sample_focus(sample: Callable) -> void:
	if not _same_view() or not sample.is_valid():
		flight.field.sample_focus=Callable()
		followed=""
		return
	if not live() or flight.model.port_view or flight.model.plot.rotating:
		return
	var point: Array=sample.call(flight.feed.display_clock)
	if point.size()>=3:
		last_offset=_point_offset(point)
		flight.field.near.focus_offset=last_offset


func follow(anchor: String, position: Array, height: float, sample:=Callable()) -> bool:
	if not live() or not flight.model.ships.has(anchor) or position.size()<3:
		return false
	var f=flight.field
	if height>0.:
		if followed=="":
			f.remember_view()
		f.sample_focus=Callable()
		f.near.frame_pair=false
		f.fly(height,anchor)
		followed=anchor
	elif followed!=anchor or not _same_view():
		# Normal navigation has taken over, possibly on the same ship.
		followed=""
		f.sample_focus=Callable()
		return false
	f.sample_focus=_sample_focus.bind(sample) if sample.is_valid() else Callable()
	last_offset=_point_offset(position)
	if f.near.focus_offset!=last_offset:
		f.near.focus_offset=last_offset
		if height>0. or flight.game.api.paused:
			f.refresh()
		else:
			f.request_refresh()
	return true


func release() -> void:
	flight.field.sample_focus=Callable()
	if available and _same_view():
		flight.field.near.focus_offset=Vector3.ZERO
		flight.field.refresh()
	followed=""


# Called only by the optional OrbitGame --self-test scenario.
func exercise(stage: String) -> Dictionary:
	if not available:
		return {"ok":false,"message":"Missing combat extension"}
	var manifest=JSON.parse_string(FileAccess.get_file_as_string(DIRECTORY+"mod.json"))
	if not manifest is Dictionary or manifest.get("test_entry")!="test_combat.gd":
		return {"ok":false,"message":"Missing test manifest"}
	var script=load(DIRECTORY+manifest.test_entry)
	if not script is GDScript:
		return {"ok":false,"message":"Missing combat extension"}
	var test=script.new()
	return await test.run(panel,stage)
