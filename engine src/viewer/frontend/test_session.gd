extends Node
## Integration test against the real sandbox connection, including client-side
## selection, rendering and subscription changes. No plugin script is preloaded.
const CONTROLLERS := ["attitude","propulsion","sunlight"]
const AU := 149597870700.

var host
var replies := {}
var events := []
var deadline := 0
var failure := ""
var initial := []
var workbench := false


func run(api) -> void:
	host = api
	deadline = Time.get_ticks_msec()+37000
	host.reply.connect(_reply)
	host.event_received.connect(_event)
	initial = host.frontend_ids().duplicate()
	initial.sort()
	workbench = initial.has("workbench")
	var ok: bool = await _exercise()
	host.finish_test(ok, failure if not ok else "Sandbox, renderer and frontend lifecycle passed")


func _reply(packet: Dictionary) -> void:
	replies[str(packet.get("request_id",""))] = packet


func _event(event: Dictionary) -> void:
	events.append(event)


func _check(condition: bool, why: String) -> bool:
	if not condition and failure.is_empty():
		failure = why
	return condition


func _settle(reason: String) -> bool:
	# The roster, state and topic acknowledgements can arrive on separate polls.
	# Also allow one presentation frame after the last accepted snapshot.
	var stable := 0
	while Time.get_ticks_msec() <= deadline:
		await get_tree().process_frame
		if not _check(host.failures == 0,"Backend rejected a command during " + reason):
			return false
		if host.ready_state and host.idle() and host.rows.size() == 6*host.bodies.size():
			stable += 1
			if stable >= 2:
				return true
		else:
			stable = 0
	return _check(false,"Timeout during " + reason)


func _queued(key: String) -> bool:
	return _check(not key.is_empty(),"Client did not queue a test command")


func _exercise() -> bool:
	if not await _settle("startup"):
		return false
	var backend: Array = host.mods.duplicate()
	backend.sort()
	for id in initial:
		if id != "workbench" and not _check(backend.has(id),"Missing backend for " + id):
			return false
	if initial.size() == 4:
		if not _check(initial == ["attitude","propulsion","sunlight","workbench"] and backend == CONTROLLERS,
				"Unexpected default module set"):
			return false
	if not _check(host.paused and is_zero_approx(host.time_s),"Expected a paused first frame at epoch zero"):
		return false
	if workbench:
		if not _check(host.bodies.size() == 3 and host.selected == "probe" and
				not host.body("sun").is_empty() and not host.body("moon").is_empty(),
				"Workbench did not assemble its three bodies"):
			return false
	else:
		if not _check(host.bodies.is_empty() and host.rows.is_empty(),"No workbench should leave an empty world"):
			return false
		for id in ["origin","probe"]:
			var x := AU if id == "origin" else AU+2.
			var body := {"id":id,"radius_m":.08,"position_m":[x,0.,0.],
				"inertial_mass_kg":1000.,"gravity_mass_kg":0.,"inertia_kg_m2":[1.,1.,1.,0.,0.,0.]}
			if not _queued(host.send("body.spawn",{"body":body})):
				return false
		if not await _settle("astronomical spawn"):
			return false
		if not _check(host.bodies.size() == 2 and host.rows[6]-host.rows[0] == 2.,"Lost metre-scale FP64 offset"):
			return false
	var view = host.viewport_3d
	var other := "moon" if workbench else "origin"
	host.select(other)
	view.focus(other)
	if not _check(host.selected == other and view.anchor == other,"Selection and focus were not applied"):
		return false
	host.select("probe")
	view.fit_all()
	if not await _settle("fit and selection"):
		return false
	var point: Vector2 = view.screen_position("probe")
	var second: Vector2 = view.screen_position(other)
	if not _check(point.is_finite() and second.is_finite() and point.distance_to(second) > 12.
			and view.pick(point) == "probe" and view.pick(second) == other,"Projection, FP64 subtraction or picking failed"):
		return false
	if not await _controls():
		return false
	if workbench and initial.size()==4 and not await _panel_controls():
		return false
	if not await _lifecycle():
		return false
	if not workbench:
		for id in ["probe","origin"]:
			var body: Dictionary = host.body(id)
			if not _queued(host.send("body.remove",{"body":{"id":id,"generation":int(body.generation)}})):
				return false
		if not await _settle("remove to zero"):
			return false
		if not _queued(host.send("clock.step",{"ticks":1})) or not await _settle("empty world step"):
			return false
		return _check(host.bodies.is_empty() and host.rows.is_empty() and host.ready_state
				and absf(float(host.time_s)-1.05)<1.e-9 and _observed("body.removed",""),
				"Removed objects remained visible or empty world stopped")
	host.select("probe")
	view.fit_all()
	return await _settle("restore composed viewport")


func _observed(kind: String, source: String) -> bool:
	for e in events:
		if e.get("kind","") == kind and (source.is_empty() or e.get("channel",{}).get("source","") == source):
			return true
	return false


func _button(panel: String, caption: String) -> Button:
	for child in host.panels.get_node(panel).find_children("*","Button",true,false):
		if child.text==caption or child.text==child.tr(caption):
			return child
	return null


func _panel_controls() -> bool:
	# Go through actual controls, including the explicit budget confirmation.
	var fold := _button("propulsion","设置")
	if not _check(fold!=null,"Missing propulsion settings"):
		return false
	fold.pressed.emit()
	var preview := _button("propulsion","预算预览")
	if not _check(preview!=null and preview.is_visible_in_tree() and not preview.disabled,"Preview button unavailable"):
		return false
	preview.pressed.emit()
	if not await _settle("panel preview"):
		return false
	var confirmation := _button("propulsion","确认点火")
	if not _check(confirmation!=null and confirmation.is_visible_in_tree() and not confirmation.disabled,"Preview did not arm confirmation UI"):
		return false
	confirmation.pressed.emit()
	if not await _settle("panel confirm"):
		return false
	if not _check(host.status("propulsion")[0]==1,"Unconfirmed panel state"):
		return false
	_button("propulsion","停止").pressed.emit()
	if not await _settle("panel stop"):
		return false
	_button("workbench","面板").pressed.emit()
	var c := _button("workbench","attitude") as CheckBox
	if not _check(c!=null and c.button_pressed,"Missing panel switch"):
		return false
	c.button_pressed=false
	if not await _settle("hide panel") or not _check(not host.frontend_ids().has("attitude") and host.mods.has("attitude"),"Panel changed backend"):
		return false
	c.button_pressed=true
	return await _settle("restore panel")


func _controls() -> bool:
	var index := int(host.body("probe").idx)
	var original := float(host.header.mass_kg[index])
	var sunlight: bool = initial.has("sunlight")
	var attitude: bool = initial.has("attitude")
	var propulsion: bool = initial.has("propulsion")
	if sunlight and not _queued(host.mod_command("sunlight","force","probe",[1.,0.,0.])):
		return false
	if attitude and not _queued(host.mod_command("attitude","hold","probe",[0.,0.,sin(.25),cos(.25),2.,1.])):
		return false
	if not await _settle("controller setup"):
		return false
	if propulsion:
		var key: String = host.mod_command("propulsion","preview","probe",[40.,0.,0.,1000./9.80665,800.,1.])
		if not _queued(key) or not await _settle("propulsion preview"):
			return false
		var result: Array = replies.get(key,{}).get("result",[])
		if not _check(result.size()==2 and absf(float(result[1])-original+.04)<1.e-8 and
				float(host.header.mass_kg[index])==original,"Preview changed the world or used the wrong mass"):
			return false
		if not _queued(host.mod_command("propulsion","confirm","probe",[result[0],1.])):
			return false
		if not await _settle("explicit confirmation"):
			return false
	if not _queued(host.send("clock.step",{"ticks":20})) or not await _settle("one simulated second"):
		return false
	var expected := original - (.04 if propulsion else 0.)
	if not _check(absf(float(host.time_s)-1.)<1.e-9 and absf(float(host.header.mass_kg[index])-expected)<1.e-8,
			"Incorrect committed time or mass"):
		return false
	if attitude:
		var rates: Array = host.header.get("angular_velocity_rad_s",[])
		var quats: Array = host.header.get("orientation_xyzw",[])
		if not _check(_observed("torque.begin","attitude") and rates.size()>index and quats.size()>index
				and float(rates[index][2])>0. and float(quats[index][2])>0.,"Torque did not rotate the probe"):
			return false
	for id in CONTROLLERS:
		if not initial.has(id):
			continue
		var status: Array = host.status(id)
		if not _check(status.size() == 3 and float(status[1]) > 0. and float(status[2]) > 0.,
				"Missing mod status subscription for " + id):
			return false
		if id != "attitude" and not _check(_observed("force.begin",id),"Missing force event for " + id):
			return false
		var verb := "disable" if id == "sunlight" else "stop"
		if not _queued(host.mod_command(id,verb,"probe",[])):
			return false
	return await _settle("stop controllers")


func _lifecycle() -> bool:
	var count: int = host.bodies.size()
	var before: Array = host.mods.duplicate()
	for id in initial:
		if not _check(host.disable_frontend(id),"Could not unmount " + id):
			return false
	if not await _settle("unmount"):
		return false
	if not _check(host.frontend_ids().is_empty() and host.panels.get_child_count()==0 and
			host.mods==before and host.bodies.size()==count,"Frontend unload changed the world or leaked panels"):
		return false
	for id in initial:
		if not _check(host.enable_frontend(id),"Could not remount " + id):
			return false
	if not await _settle("remount"):
		return false
	var restored: Array = host.frontend_ids().duplicate()
	restored.sort()
	return _check(restored==initial and host.panels.get_child_count()==initial.size()
			and host.mods==before and host.bodies.size()==count,"Incorrect panel count or world after remount")
