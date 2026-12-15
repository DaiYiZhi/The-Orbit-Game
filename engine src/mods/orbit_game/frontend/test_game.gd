extends Node
## Run against the installed frontend and its authenticated live C++ game session.
var host
var game
var reason := ""
var deadline := 0
var waiting_for := ""
var receipts := 0
var impulse := false


func run(api) -> void:
	host = api
	game = host._instances.orbit_game.node
	host.reply.connect(_reply)
	host.event_received.connect(_event)
	deadline = Time.get_ticks_msec()+85000
	var ok: bool = await _suite()
	host.finish_test(ok,"Game catalog, design, flight, drafts, prediction and execution passed" if ok else reason)


func _reply(packet: Dictionary) -> void:
	if packet.get("command") == "app.command":
		receipts += 1
		if not packet.get("ok",false) and reason.is_empty():
			reason = waiting_for+" rejected: "+str(packet.get("error","unknown"))


func _event(event: Dictionary) -> void:
	if event.get("kind") == "impulse" and event.get("bodies",[]).has(game.pilot):
		impulse = true


func _check(ok: bool, detail: String) -> bool:
	if not ok and reason.is_empty():
		reason = detail + "  " + str(game.last_error)
	return ok


func _settle(stage: String) -> bool:
	waiting_for = stage
	var frames := 0
	while Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
		if not _check(host.failures == 0,stage+" command failure"):
			return false
		if host.ready_state and host.idle() and host.bodies.size()*6 == host.rows.size():
			frames += 1
			if frames >= 3:
				return _check(game.last_error.is_empty(),stage+" error")
		else:
			frames = 0
	return _check(false,stage+" timeout")


func _request(key: String, stage: String) -> bool:
	if not _check(not key.is_empty(),stage+" was not queued"):
		return false
	var before := receipts
	if not await _settle(stage):
		return false
	return _check(receipts > before,stage+" did not receive a game acknowledgement")


func _capture(suffix: String) -> bool:
	if host._screenshot.is_empty() or DisplayServer.get_name() == "headless":
		return true
	await get_tree().create_timer(.35).timeout
	await RenderingServer.frame_post_draw
	var screenshot := get_viewport().get_texture().get_image()
	var path := str(host._screenshot).get_basename()+"-"+suffix+".png"
	return _check(screenshot != null and screenshot.save_png(path)==OK,"Failed to save "+suffix)


func _mass() -> float:
	var i := int(host.body(game.pilot).idx)
	return float(host.header.mass_kg[i])


func _fleet() -> bool:
	if not await _request(game.load_level("stress-burn"),"fleet launch"):
		return false
	if not _check(game.fleet_button.is_visible_in_tree() and not game.fleet_button.disabled,"Fleet panel missing"):
		return false
	game.fleet_button.pressed.emit()
	if not await _settle("fleet preview"):
		return false
	var expected := 1000.*12000.*300./(1200.*9.80665)
	if not _check(absf(float(game.preview.total_fuel_kg)-expected)<1.e-5 and game.fleet_consumed==0. and
			host.time_s==0. and game.fleet_confirm.is_visible_in_tree(),"Invalid fleet preview"):
		return false
	game.fleet_confirm.pressed.emit()
	if not await _settle("fleet confirmation") or not _check(game.fleet_confirmed,"Missing fleet receipt"):
		return false
	if not await _request(game.step_seconds(10.),"fleet ignition"):
		return false
	if not _check(game.fleet_active.size()==1000 and absf(game.fleet_consumed-expected*8./300.)<1.e-5,
			"Fleet failed to start in unison") or not await _capture("fleet"):
		return false
	game.fleet_step.pressed.emit()
	if not await _settle("fleet cutoff"):
		return false
	if not _check(game.fleet_active.is_empty() and host.time_s==304. and
			absf(game.fleet_consumed-expected)<1.e-5,"Incorrect total fleet consumption"):
		return false
	print("ORBIT_FLEET 1000 starts and stops, t=304, consumed_kg=",game.fleet_consumed)
	return await _request(game.return_menu(),"fleet exit")


func _draft() -> bool:
	if not game.editor.visible:
		game.show_editor()
	game.editor.horizon.text = "20"
	game.editor.vector[0].text = "0.1"
	game.editor._add()
	if not _check(game.draft.size()==2 and game.draft[0].id!=game.draft[1].id,"Distinct node IDs"):
		return false
	var path: String = game._draft_location(0)
	if not _check(game.save_slot(0),"Test draft save failed"):
		return false
	var saved: Array = game.draft.duplicate(true)
	game.editor._remove()
	var ok: bool = game.load_slot(0)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	if not _check(ok and game.draft.size()==2 and game.preview.is_empty(),"Draft restore changed execution state"):
		return false
	for i in 2:
		if not _check(saved[i].id == game.draft[i].id and saved[i].vector == game.draft[i].vector,
				"Node identity or vector changed on read"):
			return false
	game.editor.nodes.select(1)
	game.editor._choose(1)
	game.editor._remove()
	return _check(game.draft.size()==1 and game.draft[0].id==saved[0].id,"Draft removal changed surviving ID")


func _docking() -> bool:
	if not await _request(game.load_level("docking"),"dock launch"):
		return false
	if not _check(game.dock.visible and not game.dock.data.armed,"Initial docking state"):
		return false
	game.dock.advance.pressed.emit()
	if not await _settle("bounce") or not _check(not game.dock.data.locked and
			game.dock.data.hits.size()==1 and game.dock.data.hits[0].impulse_ns>0.,"Unarmed bounce"):
		return false
	if not await _request(game.load_level("docking"),"dock reset"):
		return false
	game.dock.arm.pressed.emit()
	if not await _settle("arm") or not _check(game.dock.data.armed,"Not armed"):
		return false
	game.dock.advance.pressed.emit()
	if not await _settle("lock") or not _check(game.dock.data.locked and
			game.dock.release.is_visible_in_tree(),"Jolt lock did not reach UI"):
		return false
	if not await _capture("docking"):
		return false
	game.dock.release.pressed.emit()
	if not await _settle("release") or not await _request(game.step_seconds(2.),"drift"):
		return false
	if not _check(not game.dock.data.locked and game.dock.data.gap_m>.39,"Expected separation"):
		return false
	return await _request(game.return_menu(),"exit dock")


func _tour() -> bool:
	if not await _request(game.load_level("jovian"),"Jupiter system"):
		return false
	game.show_editor()
	var controls=game.editor.journey
	for i in controls.destination.item_count:
		if controls.destination.get_item_metadata(i)=="ganymede":
			controls.destination.select(i)
	controls.days.text="3"
	controls.auto_via.button_pressed=true
	controls.finite.button_pressed=true
	if not _check(controls.save_route(),"Route save failed"):
		return false
	controls.days.text="1"
	controls.finite.button_pressed=false
	var loaded: bool=controls.load_route()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(controls._path()))
	if not _check(loaded and controls.days.text.to_float()==3. and controls.finite.button_pressed and
			game.preview.is_empty(),"Route draft reload did not preserve parameters"):
		return false
	if not await _request(game.preview_plan("journey"),"finite gravity assist"):
		return false
	if not _check(game.preview.encounters.size()>=2 and game.preview.nodes[0].duration_s>0.
			and game.preview.encounters[-1].id=="ganymede" and host.time_s==0.,"Incomplete tour preview"):
		return false
	var arrival:=float(game.preview.end_s)
	var mass:=float(game.preview.mass_after_kg)
	if not await _capture("tour") or not await _request(game.confirm_plan(),"confirm tour"):
		return false
	game._next_station.pressed.emit()
	while game._cruise and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not await _settle("intermediate flyby") or not _check(host.time_s>0 and host.time_s<arrival
			and game.reference==game._route[0].id,"Missed intermediate stop"):
		return false
	game._arrival.pressed.emit()
	while game._cruise and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not await _settle("tour arrival") or not _check(absf(float(host.time_s)-arrival)<1.e-6
			and game.reference=="ganymede" and absf(_mass()-mass)<1.e-6,"Tour fuel or clock mismatch"):
		return false
	print("ORBIT_TOUR live arrival=",arrival," mass=",mass)
	return await _request(game.return_menu(),"tour exit")


func _suite() -> bool:
	if not await _settle("catalog"):
		return false
	if not _check(game.menu.visible and not game.levels.is_empty() and game.ships.size()>=2 and
			host.bodies.is_empty() and host.paused,"Expected populated game menu with no live world"):
		return false
	if not await _capture("menu"):
		return false
	var designer = game.menu.designer
	designer.open()
	designer.picker.select(1)
	designer._choose(1)
	designer.fields[1].text = "4000"
	designer._changed("")
	if not _check(designer.visible and is_instance_valid(designer.model_root),"Ship model missing from designer"):
		return false
	if not await _capture("designer"):
		return false
	designer.apply_design()
	if not _check(not designer.visible and game.menu.custom.button_pressed,"Ship design was not staged"):
		return false
	var menu = game.menu
	for i in menu.missions.item_count:
		if menu.missions.get_item_metadata(i) == "ferry":
			menu.missions.select(i)
			menu._mission(i)
			break
	if not _check(menu.missions.get_item_metadata(menu.missions.selected)=="ferry" and
			not menu.launch.disabled,"Ferry mission is unavailable"):
		return false
	menu.launch.pressed.emit()
	if not await _settle("launch"):
		return false
	if not _check(not menu.visible and game.level.get("level")=="ferry" and
			host.selected==game.pilot and not game.pilot.is_empty() and host.bodies.size()>=2,
			"Ferry roster or pilot mismatch"):
		return false
	var original := _mass()
	if not _check(absf(original-8000.)<1.e-7,"Custom design was not used by the backend"):
		return false
	game.close_view()
	if not await _settle("close camera"):
		return false
	if not _check(host.viewport_3d.anchor==game.pilot and host.viewport_3d.screen_position(game.pilot).is_finite(),
			"Camera failed to center on current ship"):
		return false
	if not await _capture("flight") or not _draft():
		return false
	game.overview()
	if not await _request(game.preview_plan("manual"),"isolated proposal"):
		return false
	if not _check(not game.preview.is_empty() and not game.preview.token.is_empty() and
			game.tracks.size()>=2 and game.preview.nodes[0].id==game.draft[0].id and
			_mass()==original and host.time_s==0. and not impulse,"Preview altered the committed flight"):
		return false
	var expected := float(game.preview.mass_after_kg)
	if not _check(expected < original and game.editor.confirm.visible and
			not game.editor.confirm.disabled,"Confirmation UI was not armed"):
		return false
	game.editor.confirm.pressed.emit()
	if not await _settle("explicit confirmation"):
		return false
	if not _check(game.preview.is_empty() and _mass()==original,"Confirmation moved the simulation clock"):
		return false
	if not await _request(game.step_seconds(3.),"committed step"):
		return false
	if not _check(impulse and absf(_mass()-expected)<1.e-7 and absf(float(host.time_s)-3.)<1.e-8,
			"Live step differed from preview or missed the impulse"):
		return false
	if not await _request(game.read_history(),"mass history") or not _check(
			game._journal.visible and game._history.text.contains("已执行"),"Missing executed history"):
		return false
	game._journal.hide()
	if not await _request(game.forecast(),"forecast") or not _check(not game.tracks.is_empty(),"Missing forecast"):
		return false
	if not await _request(game.return_menu(),"close mission"):
		return false
	if not _check(menu.visible and host.bodies.is_empty(),"Old roster survived return to menu"):
		return false
	if not await _docking() or not await _fleet():
		return false
	if OS.get_environment("ORBIT_GAME_TEST_TOUR")=="1" and not await _tour():
		return false
	if not await _request(game.load_level("tutorial"),"lunar tutorial"):
		return false
	game.show_editor()
	game.editor.mode.select(2)
	game.editor._mode(2)
	game.editor.submit.pressed.emit()
	if not await _settle("rendezvous") or not _check(game.preview.nodes.size()==2 and
			game.preview.relative_speed_m_s<.001,"Missing rendezvous result"):
		return false
	if not await _capture("rendezvous") or not await _request(game.return_menu(),"tutorial exit"):
		return false
	if not await _request(game.load_level("ferry"),"restart"):
		return false
	if not _check(not menu.visible and host.paused and host.time_s==0. and _mass()>original,"Restart retained the custom mass"):
		return false
	game.show_editor()
	game.editor.mode.select(1)
	game.editor._mode(1)
	game.editor.submit.pressed.emit()
	if not await _settle("transfer") or not _check(game.preview.nodes.size()==2 and
			absf(game.preview.altitude_m-800000.)<750.,"Missing automatic transfer"):
		return false
	if not await _capture("transfer"):
		return false
	game.editor.adopt.pressed.emit()
	if not _check(game.draft.size()==2 and game.preview.is_empty(),"Adopted plan remained executable"):
		return false
	game._new_draft()
	game.editor.horizon.text = "300"
	game.editor.vector[0].text = "25"
	game.editor.vector[1].text = "80"
	game.overview()
	if not await _request(game.preview_plan("manual"),"comparison"):
		return false
	return _check(game.preview.has("token") and game.tracks.size()>=2 and host.time_s==0.,
			"Comparison view requires a fresh uncommitted preview")
