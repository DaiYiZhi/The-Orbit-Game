extends Node
## Run against the installed frontend and its authenticated live C++ game session.
var host
var game
var reason := ""
var deadline := 0
var waiting_for := ""
var receipts := 0
var impulse := false
var impulse_pending := false
var impulse_cut := false


func run(api) -> void:
	host = api
	game = get_tree().get_first_node_in_group("orbit_game_session")
	host.reply.connect(_reply)
	host.event_received.connect(_event)
	host.snapshot.connect(_watch_motion)
	deadline = Time.get_ticks_msec()+85000
	var scenario:=OS.get_environment("ORBIT_GAME_TEST_SCENARIO")
	if scenario!="":
		var verified:bool=await _scenario(scenario)
		host.finish_test(verified,scenario+" passed" if verified else reason)
		return
	if OS.get_environment("ORBIT_GAME_TEST_TRANSFER")=="1":
		var passed:bool=await _interplanetary()
		DirAccess.remove_absolute(ProjectSettings.globalize_path(game.settings.file_path))
		host.finish_test(passed,"Interplanetary transfer and level settings passed" if passed else reason)
		return
	var ok: bool = await _suite()
	host.finish_test(ok,"Game catalog, classic cockpit, flight, drafts, prediction and execution passed" if ok else reason)


func _reply(packet: Dictionary) -> void:
	if packet.get("command") in ["app.command","app.query"]:
		receipts += 1
		if not packet.get("ok",false) and reason.is_empty():
			reason = waiting_for+" rejected: "+str(packet.get("error","unknown"))


func _event(event: Dictionary) -> void:
	if event.get("kind") == "impulse" and event.get("bodies",[]).has(game.pilot):
		impulse = true
		impulse_pending = true


func _watch_motion() -> void:
	if impulse_pending:
		impulse_cut = host.header.get("trajectory_break",false)
		impulse_pending = false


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
		if host.ready_state and host.idle() and not game.ui.model.steering.busy() and not game.searching and not game._cruise and game._pending.is_empty() and host.bodies.size()*6 == host.rows.size():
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
	var output:=""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--screenshot="):
			output=arg.trim_prefix("--screenshot=")
	if output.is_empty() or DisplayServer.get_name() == "headless":
		return true
	await get_tree().create_timer(.35).timeout
	await RenderingServer.frame_post_draw
	var screenshot := get_viewport().get_texture().get_image()
	var path := output.get_basename()+"-"+suffix+".png"
	return _check(screenshot != null and screenshot.save_png(path)==OK,"Failed to save "+suffix)


func _mass() -> float:
	var i := int(host.body(game.pilot).idx)
	return float(host.header.mass_kg[i])


func _scenario(scenario:String) -> bool:
	if not await _settle("scenario catalog"):
		return false
	if scenario=="combat":
		return await _combat()
	if scenario in ["absent","incomplete"]:
		if not await _request(game.load_level("stress-burn"),"plain flight"):
			return false
		var addon=game.ui.addon
		if not _check(not addon.available and not game.ui.layers.engage.visible and
			(addon.fault!="" if scenario=="incomplete" else addon.fault==""),"extension discovery mismatch"):
			return false
		game.ui.action("select","SC-03")
		if not await _request(game.step_seconds(1.),"ordinary step"):
			return false
		return _check(game.ui.model.selected=="SC-03" and host.time_s==1. and game.ui.model.ships.size()==1000,"damaged ordinary flight")
	var level:="expedition"
	if scenario.begins_with("torch"):
		level="torch"
	elif scenario in ["meeting","window"]:
		level="solar"
	elif scenario in ["assist30","assist_fleet"]:
		if scenario=="assist_fleet":
			level="stress"
		var rail:=OS.get_environment("ORBIT_RAIL_DIR").path_join("solar-transfer-20260522/10-solar-30y.trk")
		game.settings.options.levels[level]={"rail_path":rail,"sha256":FileAccess.get_sha256(rail)}
		if scenario=="assist_fleet":
			game.settings.options.levels[level].duration_s=10900.*86400.
	elif scenario=="sky":
		level="ferry"
		var file:=OS.get_environment("ORBIT_RAIL_DIR").path_join("expedition-2026-05-22.trk")
		game.settings.options.levels[level]={"rail_path":file,"sha256":FileAccess.get_sha256(file),"duration_s":7000.*86400.}
	if not await _request(game.load_level(level),scenario+" load"):
		return false
	var ui=game.ui
	var m=ui.model
	if scenario=="sky":
		if not _check(game.level.count==2 and ui.sky_button.visible and not game.editor.mode.is_item_disabled(4),
				"Missing multi-ship Rail controls"):
			return false
		for body in ["moon","mars"]:
			ui.action("select",body)
			ui.sky_button.pressed.emit()
			var dialog=ui.get_child(-1)
			if not _check(dialog is AcceptDialog and dialog.selected_id==body,"Wrong orbit settings target"):
				return false
			dialog._preset(8192 if body=="moon" else 768)
			dialog.frame.button_pressed=true
			if not await _capture(body+"-options"):
				return false
			if not _check(dialog.get_ok_button().visible and not dialog.get_ok_button().disabled and
					dialog.get_ok_button().get_global_rect().end.y<=dialog.size.y,"Sky apply control inaccessible"):
				return false
			dialog.get_ok_button().pressed.emit()
			if not await _settle(body+" orbit") or not _check(not game.sky_paths.failed and
					m.sky_tracks.has(body) and m.reference==m.parent_body(body),"Missing body track or reference"):
				return false
			var data:PackedFloat64Array=m.sky_tracks[body].a
			var days:=data[-7]/86400.
			var count:=data.size()/7-1
			var expected:=27.32 if body=="moon" else 687.
			if not _check(absf(days-expected)<expected*.05 and count==(8192 if body=="moon" else 768),
					"Incorrect duration or density for "+body):
				return false
			var paths:Array=m.review.groups.filter(func(g):return g.id==body and g.branch=="base")
			if not _check(paths.size()==1 and paths[0].times.size()==count+1,"Truncated display "+body):
				return false
			print("ORBIT_SKY id=",body," days=",days," segments=",count," ref=",m.reference)
			ui.field.span=ui.field.goal
			ui.field.refresh()
			if not await _capture(body+"-orbit"):
				return false
		game.forecast_seconds=90000.
		game.forecast_intervals=200
		if not await _request(game.forecast(game.ForecastScope.ALL),"multi-body day forecast") or not _check(
				m.times[-1]==90000. and m.feed.tracks.has("SC-02") and m.review.groups.any(
					func(g):return g.id=="mars" and g.branch=="base" and g.times[-1]>680.*86400.),
				"Fleet forecast replaced long planet track"):
			return false
		ui.rate.text="1e6"
		ui.apply_rate()
		if not await _settle("rate") or not _check(host.paused and host.time_scale==1.e6,"Custom rate rejected"):
			return false
		ui.step_unit.select(2)
		ui.step_field.text="2"
		ui.step_forward()
		return await _settle("long step") and _check(host.time_s==172800. and host.paused,"Two-day step missed target")
	if scenario=="window":
		game.show_editor()
		var editor=game.editor
		editor.mode.select(2)
		editor._mode(2)
		editor.wait_time.text="10"
		editor.earliest_time.text="1"
		editor.flight_time.text="60"
		var plot=game.window_plot
		if not await _request(game.scan_meeting(),"window scan"):
			return false
		if not _check(plot.visible and plot.done and plot.data.cells.size()==289 and game.preview.is_empty()
				and host.time_s==0.,"Missing read-only grid"):
			return false
		for key in ["min_dv","shortest","earliest","balanced"]:
			plot.pick(key)
			if not _check(plot.selected>=0 and plot.data.cells[plot.selected].status=="estimate","Invalid window pick"):
				return false
		if not await _capture("window"):
			return false
		var click:=InputEventMouseButton.new()
		click.button_index=MOUSE_BUTTON_LEFT
		click.pressed=true
		var choice:=int(plot.data.best.min_dv)
		click.position=plot.cell_rect(choice).get_center()
		plot._point(click)
		if not _check(plot.selected==choice and plot.goal=="","Manual cell missed"):
			return false
		if not await _request(game.review_window_cell(choice),"window review"):
			return false
		if not _check(absf(game.preview.end_s-plot.data.cells[choice].arrival_s)<1.e-6 and host.time_s==0.,"Wrong chosen epoch"):
			return false
		game.scan_meeting()
		if not _check(plot.visible,"Window did not reopen"):
			return false
		plot.pick("earliest")
		if not await _request(game.review_window_cell(plot.selected),"second window review"):
			return false
		if not _check(absf(game.preview.end_s-plot.data.cells[plot.selected].arrival_s)<1.e-6,"Reopened grid changed time"):
			return false
		editor.wait_time.text="9"
		editor.wait_time.text_changed.emit("9")
		if not _check(game.window_id=="" and game.preview.is_empty(),"Window survived parameter change"):
			return false
		editor.wait_time.text="10"
		for i in 4:
			editor.limits.objective.select(i)
			if not await _request(game.auto_meeting(),"automatic meeting %d"%i):
				return false
			print("ORBIT_WINDOW ",i," end=",game.preview.end_s," dv=",game.preview.delta_v_m_s)
		return _check(host.time_s==0. and not game.preview.is_empty(),"Planning advanced the live world")
	if scenario=="meeting":
		game.show_editor()
		var ed=game.editor
		ed.mode.select(2)
		ed._mode(2)
		if not _check(ed.search.arguments().get("contact_mode")=="surfaces","Unexpected meeting contact default"):
			return false
		ed.search.first.text="1"
		ed.search.last.text="2"
		ed.search.results.text="2"
		ed.scan.button_pressed=true
		ed.earliest_time.text="5800"
		ed.flight_time.text="12400"
		ed.wait_time.text="0"
		if not await _request(game.preview_plan("rendezvous"),"multi-rev rendezvous"):
			return false
		if not _check(game.choices.size()==2 and game.preview.branches[0].revolutions>=1 and
				game.preview.contact_mode=="surfaces","Missing multi-rev choices or contact policy"):
			return false
		var prior:String=game.preview.token
		ed.alternatives.select(1)
		ed.alternatives.item_selected.emit(1)
		if not await _settle("switch candidate") or not _check(game.preview.token!=prior and
				game.preview.delta_v_m_s>=game.choices[0].delta_v_m_s and host.time_s==0.,"Stale choice"):
			return false
		print("ORBIT_MEET turns=",game.preview.branches[0].revolutions," dv=",game.preview.delta_v_m_s,
			" error_m=",game.preview.miss_m," velocity_error=",game.preview.velocity_error_m_s)
		if not await _capture("multirev"):
			return false
		var plan:Dictionary=game.preview
		if not await _request(game.confirm_plan(),"multi-rev commit"):
			return false
		game._arrival.pressed.emit()
		if not await _settle("multi-rev live"):
			return false
		var target:String=ed.target.get_item_metadata(ed.target.selected)
		var clearance:float=game.relative(game.pilot,target).length()-host.body(game.pilot).r-host.body(target).r
		print("ORBIT_MEET live clearance=",clearance," relative_m_s=",game.relative(game.pilot,target,true).length())
		return _check(absf(clearance-plan.clearance_m)<.05 and game.relative(game.pilot,target,true).length()<.001
				and host.time_s==plan.end_s and absf(_mass()-plan.mass_after_kg)<1.e-6,"Live rendezvous mismatch")
	game.show_editor()
	var route=game.editor.journey
	route.search.results.text="1"
	if scenario=="uranus" or scenario.begins_with("assist"):
		game.editor.mode.select(4)
		game.editor._mode(4)
		for i in route.destination.item_count:
			if route.destination.get_item_metadata(i)=="uranus_barycenter":
				route.destination.select(i)
				route.destination.item_selected.emit(i)
		if scenario=="assist_fleet":
			route.max_assists.text="3"
			route.beam_width.text="6"
		elif scenario!="assist30":
			route.maximum.text="7000"
		if scenario.begins_with("assist"):
			route.auto_via.button_pressed=true
	elif scenario in ["torch-force","torch-accel"]:
		var drive:=2 if scenario=="torch-force" else 3
		route.propulsion.select(drive)
		route.propulsion.item_selected.emit(drive)
		route.days.text="65"
	elif scenario!="torch":
		return _check(false,"Unknown mission")
	if not await _request(game.preview_plan("journey"),scenario+" proposal"):
		return false
	var plan:Dictionary=game.preview
	if scenario in ["uranus","torch","assist","assist30"]:
		var display_points:=0
		for strip in ui.model.review.groups:
			if strip.id!=game.pilot or strip.branch!="draft":
				continue
			var part:Dictionary=ui.feed.Sampling.display_group(strip,PackedFloat64Array([0.,0.,0.]),
				ui.feed.clock,Vector3.ZERO,ui.field.span,900.)
			display_points+=part.get("times",[]).size()
		var launch:float=plan.effective_s+plan.nodes[0].at_s
		var cruise:int=plan.times_s.size()-plan.times_s.bsearch(launch)
		print("ORBIT_ROUTE ",scenario," samples=",plan.times_s.size()," after_launch=",cruise," vertices=",display_points)
		if not _check(cruise>64 and display_points>=cruise,"Missing reviewed flight vertices"):
			return false
	if scenario.begins_with("assist"):
		if not _check(plan.encounters.size()>=2 and plan.encounters[0].altitude_m>=100000.,"Missing intermediate assist"):
			return false
		print("ORBIT_ASSIST ",plan.encounters)
		print("ORBIT_ASSIST_INPUT ",route.arguments())
	if not _check(plan.encounters[-1].id=="uranus_barycenter" and plan.torch==scenario.begins_with("torch")
			and host.time_s==0. and plan.remaining_kg>0.,scenario+" preview mismatch"):
		return false
	print("ORBIT_OUTER ",scenario," days=",plan.end_s/86400.," dv=",plan.delta_v_m_s," miss_m=",plan.miss_m)
	if scenario=="assist_fleet":
		print("ORBIT_FLEET ",game.search_text)
		return _check(game.level.count==2000 and game.pilot=="SC-01" and plan.omitted_ships==1999 and
			plan.contact_mode=="surfaces" and game.search_text.contains("1999") and
			plan.reference_states.has("earth") and not plan.reference_states.has("SC-02") and
			not host.body("SC-02").is_empty() and not impulse,"Incorrect fleet preview scope")
	if not await _capture(scenario+"-plan") or not await _request(game.confirm_plan(),scenario+" commit"):
		return false
	game._arrival.pressed.emit()
	if not await _settle(scenario+" execution"):
		return false
	var position:PackedFloat64Array=ui.feed.displacement(game.pilot,"uranus_barycenter")
	var radius:=sqrt(position[0]**2+position[1]**2+position[2]**2)
	var error:=absf(radius-float(host.body("uranus_barycenter").r)-float(plan.altitude_m))
	print("ORBIT_OUTER live error_m=",error," mass=",_mass()," expected=",plan.mass_after_kg)
	return _check(error<500. and absf(_mass()-plan.mass_after_kg)<1.e-6 and host.time_s==plan.end_s,
			"Uranus arrival disagrees with review")


func _interplanetary() -> bool:
	if not await _settle("catalog"):
		return false
	var menu=game.menu
	var panel=game.settings
	var id:=OS.get_environment("ORBIT_GAME_TEST_LEVEL")
	if id.is_empty():
		id="expedition"
	for i in menu.scenes.size():
		if menu.scenes[i].id==id:
			menu.choose(i)
	if not _check(menu.scenes[menu.index].id==id,"Missing interplanetary level"):
		return false
	var file:=ProjectSettings.globalize_path("user://星历 测试/expedition-2026-05-22.trk")
	menu.level_options.pressed.emit()
	panel.picker.dir_selected.emit(file.get_base_dir())
	panel.units.select(0)
	panel.duration.text="7301"
	panel._describe()
	if not _check(panel.save.disabled,"Out-of-coverage duration accepted"):
		return false
	panel.duration.text="365"
	panel.save.pressed.emit()
	if not await _settle("catalog after setting directory") or not _check(not menu.start.disabled,
			"JSON default file was not found in selected folder"):
		return false
	menu.level_options.pressed.emit()
	panel.folder.clear()
	panel.picker.file_selected.emit(file)
	if not await _capture("settings"):
		return false
	panel.save.pressed.emit()
	if not await _settle("explicit Rail") or not _check(panel.read_options()==panel.options and
			panel.options.levels[id].duration_s==365.*86400. and panel.options.rail_dir.is_empty() and
			not menu.start.disabled,"File and duration settings did not persist"):
		return false
	if not await _capture("level"):
		return false
	menu.start.pressed.emit()
	if not await _settle("interplanetary launch") or not _check(game.level.get("level")==id and
			game.end_time()==365.*86400. and game.level.coverage_s==7300.*86400.,"Wrong level duration"):
		return false
	var expected:=OS.get_environment("ORBIT_GAME_TEST_DEFAULT_SHIP")
	if not _check((expected=="" or host.body(game.pilot).tags.ship_type==expected) and
			host.body(game.pilot).tags.ship_type==menu.scenes[menu.index].pilot_ship and
			not game.ui.model.hull_for(game.pilot).is_empty(),"Wrong default ship or missing model"):
		return false
	print("ORBIT_TRANSFER level=",game.level.level," ship=",host.body(game.pilot).tags.ship_type)
	game.show_editor()
	var route=game.editor.journey
	var target:String=route.destination.get_item_metadata(route.destination.selected)
	var initial:=_mass()
	if not _check(target=="venus" and route.days.text.to_float()==140. and
			route.altitude.text.to_float()==300. and not route.capture.button_pressed,
			"Transfer defaults did not come from the configured level"):
		return false
	if not await _request(game.preview_plan("journey"),"Earth to Venus"):
		return false
	var before:Dictionary=game.preview
	if not _check(host.time_s==0. and _mass()==initial and before.has("token") and
			before.encounters[-1].id==target and before.end_s<=game.end_time(),"Invalid preview or changed world"):
		return false
	if not await _capture("transfer") or not await _request(game.confirm_plan(),"confirm flyby"):
		return false
	game._arrival.pressed.emit()
	while game._cruise and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not await _settle("arrival"):
		return false
	var r:=game.ui.feed.displacement(game.pilot,target) as PackedFloat64Array
	var h:=sqrt(r[0]*r[0]+r[1]*r[1]+r[2]*r[2])-float(host.body(target).r)
	print("ORBIT_TRANSFER days=",host.time_s/86400.," altitude_m=",h," mass_kg=",_mass(),
			" preview_kg=",before.mass_after_kg," rail_s=",game.level.coverage_s," limit_s=",game.end_time())
	if not _check(absf(host.time_s-before.end_s)<1.e-6 and absf(_mass()-before.mass_after_kg)<1.e-6
			and absf(h-300000.)<500. and game.reference==target,"Live Venus flyby disagrees with preview"):
		return false
	if not await _capture("arrival") or not await _request(game.return_menu(),"return from Venus"):
		return false
	menu.level_options.pressed.emit()
	panel.units.select(2)
	panel.duration.text="0.225"
	panel.save.pressed.emit()
	if not await _settle("shortened transfer session"):
		return false
	menu.start.pressed.emit()
	if not await _settle("reopen expedition"):
		return false
	game._toggle()
	while (not game.at_limit() or not host.paused) and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not await _settle("automatic pause"):
		return false
	print("ORBIT_TRANSFER paused=",host.paused," at_s=",host.time_s)
	return _check(host.paused and absf(host.time_s-.225)<1.e-9,"Custom time limit was exceeded")


func _fleet() -> bool:
	if not await _request(game.load_level("stress-burn"),"fleet launch"):
		return false
	if not await _formations():
		return false
	if not _check(game.fleet_button.is_visible_in_tree() and not game.fleet_button.disabled,"Fleet panel missing"):
		return false
	game.ui.action("track","SC-02")
	game.fleet_button.pressed.emit()
	if not await _settle("fleet preview"):
		return false
	var expected := 1000.*12000.*300./(1200.*9.80665)
	if not _check(game.ui.model.review.draft.has("SC-02") and
			game.ui.model.review.draft["SC-02"].a!=game.ui.feed.tracks["SC-02"].a,
			"Watched fleet member incorrectly reused a coasting trajectory"):
		return false
	if not _check(absf(float(game.preview.total_fuel_kg)-expected)<1.e-5 and game.fleet_consumed==0. and
			host.time_s==0. and game.fleet_confirm.is_visible_in_tree(),"Invalid fleet preview"):
		return false
	var companion:PackedFloat64Array=game.ui.model.review.draft["SC-02"].a
	game.fleet_confirm.pressed.emit()
	if not await _settle("fleet confirmation") or not _check(game.fleet_confirmed,"Missing fleet receipt"):
		return false
	if not await _request(game.step_seconds(10.),"fleet ignition"):
		return false
	if not _check(game.ui.feed.tracks["SC-02"].a==companion and game.ui.model.review.draft.is_empty() and
			game.ui.model.review.nodes[0].duration_s==300. and game.fleet_active.size()==1000 and absf(game.fleet_consumed-expected*8./300.)<1.e-5,
			"Fleet failed to start in unison") or not await _capture("fleet"):
		return false
	game.fleet_step.pressed.emit()
	if not await _settle("fleet cutoff"):
		return false
	if not _check(host.paused and game.fleet_active.is_empty() and host.time_s==304. and game.ui.model.times.is_empty() and
			absf(game.fleet_consumed-expected)<1.e-5,"Incorrect total fleet consumption"):
		return false
	print("ORBIT_FLEET 1000 starts and stops, t=304, consumed_kg=",game.fleet_consumed)
	if host.commands.has("attitude.hold") and not await _fleet_steering():
		return false
	return await _request(game.return_menu(),"fleet exit")


func _formations() -> bool:
	var ui=game.ui
	var roster=ui.roster
	var m=ui.model
	ui.toggle_list()
	await get_tree().process_frame
	await get_tree().process_frame
	for id in ["SC-03","SC-04"]:
		var mouse:=InputEventMouseButton.new()
		roster.tree.scroll_to_item(roster.entries[id])
		await get_tree().process_frame
		# Hit-test in Tree coordinates including the theme's heading and scroll.
		for y in range(0,int(roster.tree.size.y),2):
			var at:=Vector2(70,y)
			if roster.tree.get_item_at_position(at)==roster.entries[id] and roster.tree.get_column_at_position(at)==1:
				mouse.position=at
				break
		if not _check(mouse.position.x>0.,"Roster row outside the visible area "+id+" "+str(roster.tree.size)):
			return false
		mouse.button_index=MOUSE_BUTTON_LEFT
		mouse.pressed=true
		mouse.ctrl_pressed=id=="SC-04"
		roster._tree_input(mouse)
	if not _check(m.fleet_selection.members.keys()==["SC-03","SC-04"],"Roster Ctrl click failed "+str(m.fleet_selection.members)):
		return false
	ui.select_ships(["SC-975"],"toggle")
	roster.next_button.pressed.emit()
	roster.search.text="SC-975"
	roster.refresh()
	if not _check(roster.entries["SC-975"].is_checked(3) and m.fleet_selection.members.size()==3 and
			not m.review.watched.has("SC-03"),"Selection lost across roster pages or changed watched tracks"):
		return false
	roster._change_group("转移组 A",false)
	if not _check(m.fleet_selection.groups.has("转移组 A"),"Missing saved group"):
		return false
	var other=preload("res://mods/orbit_game/frontend/classic/fleet_selection.gd").new()
	other.begin("another-level",m.ships,m.fleet_selection._path)
	if not _check(other.groups.is_empty(),"Saved selection crossed level boundaries"):
		return false
	var partial=preload("res://mods/orbit_game/frontend/classic/fleet_selection.gd").new()
	partial.begin("stress-burn",{"SC-04":true},m.fleet_selection._path)
	if not _check(partial.recall("转移组 A")==2 and partial.members.keys()==["SC-04"],"Unavailable group members were not skipped"):
		return false
	roster.search.clear()
	ui.toggle_list()
	if not await _request(game.load_level("stress-burn"),"restore formations"):
		return false
	m=ui.model
	ui.toggle_list()
	roster.recall_button.pressed.emit()
	if not _check(m.fleet_selection.members.keys()==["SC-03","SC-04","SC-975"] and
			m.review.checked_ids()==m.fleet_selection.members.keys() and m.pilot=="SC-01" and
			host.selected==m.pilot and m.partner=="","Recall lost prediction defaults or changed the pilot or target"):
		return false
	roster.frame_button.pressed.emit()
	if not _check(ui.field.focus=="SC-03" and ui.field.goal>1.e9,"Group view missed the other system"):
		return false
	game.forecast_intervals=8
	game.forecast_seconds=120.
	if not await _request(game.forecast(game.ForecastScope.SELECTED),"selected forecast"):
		return false
	for id in m.fleet_selection.members:
		if not _check(m.feed.tracks.has(id) and m.review.groups.any(func(g):return g.id==id and g.branch=="base"),
				"Missing selected trajectory "+id):
			return false
	ui.select_ships([])
	var field=ui.field
	field.hits={"SC-04":Vector2(30,30),"SC-05":Vector2(50,50),"SC-06":Vector2(200,200),"earth":Vector2(40,40)}
	for pressed in [true,false]:
		var event:=InputEventMouseButton.new()
		event.button_index=MOUSE_BUTTON_LEFT
		event.pressed=pressed
		event.ctrl_pressed=true
		event.position=Vector2(10,10) if pressed else Vector2(90,90)
		field._gui_input(event)
	if not _check(m.fleet_selection.members.keys()==["SC-04","SC-05"] and m.review.checked_ids()==["SC-04","SC-05"],
			"Box selection or its default prediction included an outside ship"):
		return false
	ui.select_ships(m.ship_ids.slice(0,48))
	if not await _request(game.forecast(game.ForecastScope.SELECTED),"batch 48 selected ships"):
		return false
	if not _check(field.near.context_paths.count==46 and m.feed.tracks.has("SC-48"),
			"Selected fleet mesh or reference timeline missing"):
		return false
	roster.delete_button.pressed.emit()
	roster.confirm_change.confirmed.emit()
	roster.confirm_change.hide()
	if not _check(m.fleet_selection.groups.is_empty(),"Formation deletion did not persist"):
		return false
	DirAccess.remove_absolute(ProjectSettings.globalize_path(m.fleet_selection._path))
	return await _request(game.load_level("stress-burn"),"fresh fleet")


func _fleet_steering() -> bool:
	if not await _request(game.load_level("stress","ferry"),"2000 ship launch"):
		return false
	var m=game.ui.model
	m.hold(Basis.IDENTITY)
	if not await _settle("fleet hold"):
		return false
	game._toggle()
	while host.time_s<.1 and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not await _retarget_live():
		return false
	# Hold the Viewer past the next 50 ms publication. The controller
	# release still has to succeed without a rejected command.
	host.snapshot.connect(func():OS.delay_msec(95),CONNECT_ONE_SHOT)
	m.stop_hold()
	if not await _settle("fleet release") or not _check(not host.paused and
			not m.targets.has(m.pilot) and host.status("attitude")[0]==0.,"Fleet release was lost"):
		return false
	game._toggle()
	if not await _settle("fleet pause"):
		return false
	# The one-day Rail must clip a year request before it reaches the solver.
	game.ui.step_unit.select(3)
	game.ui.step_field.text="1"
	game.ui.forward.pressed.emit()
	if not _check(game._cruise_until==86400.,"Year seek was not clipped to the ephemeris"):
		return false
	while host.time_s<1. and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	game._stop_seek()
	if not await _settle("pause fleet seek"):
		return false
	return _check(host.paused and host.time_s>=1. and host.time_s<86400.,"Seek failed to stop between windows")


func _retarget_live() -> bool:
	var ui=game.ui
	var m=ui.model
	ui.set_layer("sky",true)
	var rate:float=host.time_scale
	var delay:=func():OS.delay_msec(95)
	host.snapshot.connect(delay)
	# Block consecutive frames, including any retries. Each click should
	# replace the previous hold while the ship is still turning.
	for offset in [Vector2(.35,.36),Vector2(.59,.58),Vector2(.44,.33)]:
		var pixel:Vector2=ui.field.size*offset
		var direction:Vector3=ui.sky.sky_ray(pixel)
		var before:float=host.time_s
		ui.sky.point(pixel,false)
		if not await _settle("live sky retarget") or not _check(not host.paused and host.time_s>before
				and host.time_scale==rate and host.status("attitude")[0]==1.
				and (-m.basis_for(m.pilot,"goal").z).dot(direction)>.99999,"Lost a live sky retarget"):
			host.snapshot.disconnect(delay)
			return false
	host.snapshot.disconnect(delay)
	# Check both the credit-aware channel and the older pause handshake.
	# Several clicks must keep only the latest direction and respect pause.
	var last:Vector2=ui.field.size*Vector2(.57,.43)
	ui.sky.point(ui.field.size*Vector2(.28,.32),false)
	ui.sky.point(last,false)
	var streaming:bool=host.get("control_stream")==true
	while m.steering.request.is_empty() and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not _check(m.steering.resume_pending!=streaming and m.steering.request!="","Incorrect live control handshake"):
		return false
	game._toggle()
	if not await _settle("pause while retargeting") or not _check(host.paused and
			(-m.basis_for(m.pilot,"goal").z).dot(ui.sky.sky_ray(last))>.99999,
			"Newer pointing or explicit pause was lost"):
		return false
	game._toggle()
	if not await _settle("resume after retarget") or not _check(not host.paused,"Could not resume"):
		return false
	print("ORBIT_RETARGET 2000 ships, repeated live sky clicks, latest goal and manual pause passed")
	return true


func _translation_during_review() -> bool:
	var initial: String = host.locale.current
	var token: String = game.preview.token
	var version: int = game._edit_version
	var values: Array = game.draft.duplicate(true)
	var paths: Dictionary = game.ui.model.review.draft
	var selected: int = game.editor.nodes.selected
	var pilot: String = game.pilot
	var names := {}
	for id in game.ui.model.ship_ids:
		names[id] = game.ui.model.label(id)
	for code in ["en","zh_CN",initial]:
		if not _check(host.locale.select(code,false) and game.tr("手动机动")==("Manual" if code=="en" else "手动机动"),
				"Could not switch the Game translation domain"):
			return false
		if not _check(game.preview.get("token","")==token and game._edit_version==version
				and game.draft==values and is_same(paths,game.ui.model.review.draft) and game.pilot==pilot
				and game.editor.nodes.selected==selected and game.editor.confirm.visible,
				"Changing language altered a draft, forecast or execution review"):
			return false
		for id in names:
			if not _check(names[id]==game.ui.model.label(id),"Translated a ship name"):
				return false
	return true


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
	controls.search.workers.text="3"
	controls.search.contacts.select(1)
	controls.allowed.text="europa, io, callisto"
	controls.beam_width.text="5"
	if not _check(controls.save_route(),"Route save failed"):
		return false
	controls.days.text="1"
	controls.search.workers.text="1"
	controls.search.contacts.select(2)
	controls.allowed.clear()
	controls.beam_width.text="1"
	controls.finite.button_pressed=false
	var loaded: bool=controls.load_route()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(controls._path()))
	if not _check(loaded and controls.days.text.to_float()==3. and controls.finite.button_pressed and
			controls.search.workers.text=="3" and controls.arguments().workers==3 and
			controls.arguments().contact_mode=="all" and
			controls.arguments().beam_width==5 and controls.arguments().assist_bodies.size()==3 and
			game.preview.is_empty(),"Route draft reload did not preserve parameters"):
		return false
	if not await _request(game.preview_plan("journey"),"finite gravity assist"):
		return false
	if not _check(game.preview.contact_mode=="all" and game.preview.encounters.size()>=2 and game.preview.nodes[0].duration_s>0.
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


func _desktop() -> bool:
	var ui=game.ui
	var m=ui.model
	var console=ui.console
	ui.toggle_list()
	ui.action("select","SC-02")
	ui.action("target","SC-02")
	if not _check(ui.roster.visible and m.selected=="SC-02" and m.partner=="SC-02" and
			game.pilot=="SC-01" and host.selected==game.pilot,"Selection changed the pilot"):
		return false
	ui.toggle_list()
	ui.action("select",m.pilot)
	ui.set_layer("performance",true)
	if not _check(ui.feed.frame.pilot_performance.mass_kg==_mass() and
			ui.feed.frame.pilot_performance.inertia_kg_m2==120000. and
			ui.feed.frame.pilot_performance.remaining_delta_v_m_s>0.,"Ship performance unavailable"):
		return false
	ui.action("pilot","SC-02")
	if not _check(game.pilot=="SC-02" and ui.feed.frame.pilot_performance.inertia_kg_m2==192000.
			and ui.feed.frame.pilot_performance.tank_mass_kg.size()==2,"Twin tank performance or takeover failed"):
		return false
	ui.action("pilot","SC-01")
	ui.clear_layers()
	ui.toggle_controls()
	if not _check(ui._layers.visible,"Controller cards not mounted"):
		return false
	ui.toggle_controls()
	game.overview()
	ui.action("reference",m.partner)
	ui.set_layer("axes",true)
	ui.toggle_rotation()
	if not _check(m.plot.valid and m.plot.rotating and m.plot.anchor=="SC-02" and
			m.primary(m.pilot)=="earth" and m.plot.axes.determinant()>.99,"Invalid co-rotating axes"):
		return false
	game.editor.horizon.text="600"
	ui.set_track(m.pilot,true)
	if not await _request(game.forecast(),"simultaneous state samples"):
		return false
	if not _check(m.feed.tracks.has(m.partner) and m.feed.tracks.has("earth") and
			not m.review.groups.is_empty(),"Missing watched or primary samples"):
		return false
	ui.pin(120.)
	ui.toggle_pro()
	if not _check(console.snapshot.get("source")=="preview" and console.snapshot.origin_id==m.partner and
			console.snapshot.bodies[0].has("rtn") and console.snapshot.bodies[0].attitude.is_empty() and
			host.time_s==0.,"Predicted RTN observation mixed live and sampled rows"):
		return false
	ui.toggle_pro()
	ui.current()
	if not await _capture("frame"):
		return false
	ui.toggle_rotation()
	ui.clear_layers()
	ui.action("reference","earth")
	ui.toggle_pro()
	var data:Dictionary=console.snapshot
	if not _check(data.get("source")=="live" and data.primary_id=="earth" and
			data.bodies[0].elements.get("period_s",0.)>5000. and data.bodies[0].energy.specific_orbital_j_kg<0.
			and data.bodies[0].attitude.has("q_xyzw"),"Orbital elements, energy or pose missing"):
		return false
	console._freeze()
	ui.action("reference","SC-02")
	console._request_readout()
	if not _check(console.locked.data.origin_id=="earth" and console.snapshot.origin_id=="SC-02",
			"Fixed frame mutated when changing display origin"):
		return false
	console._freeze()
	ui.action("reference","earth")
	console._request_readout()
	if not await _capture("pro"):
		return false
	ui.toggle_pro()
	ui.toggle_terminal()
	console._submit("observe SC-01 --origin SC-02 --primary earth")
	if not _check(console.display.text.contains("orbit_game.observation.v1"),"Console observation failed"):
		return false
	ui.toggle_terminal()
	ui.set_layer("sky",true)
	ui.toggle_axes()
	ui.toggle_grid()
	ui.toggle_grid()
	if not await _settle("celestial sphere"):
		return false
	var pixel:Vector2=ui.field.size*Vector2(.37,.41)
	var direction:Vector3=ui.sky.sky_ray(pixel)
	if not _check(m.inertial and ui.sky.visible and ui.sky.sky_point(direction).distance_to(pixel)<.01,
			"Sky ray and projection disagree"):
		return false
	if not await _capture("sky"):
		return false
	var moments:Dictionary=host.header.get("inertia_kg_m2",{})
	if not _check(moments.get("SC-01",[])==[120000.,120000.,48000.,0.,0.,0.] and
			moments.get("SC-02",[])==[192000.,192000.,48000.,0.,0.,0.] and
			m.can_aim()==host.commands.has("attitude.hold"),
			"Missing staged rotation state or incorrect pointing capability"):
		return false
	if host.commands.has("attitude.hold"):
		# Return the forecast span to its default after the 600 s plot check.
		game.editor.populate()
		ui.sky.point(pixel,false)
		if not await _settle("ferry hold") or not _check(m.targets.has(m.pilot),"Ferry pointing failed"):
			return false
		if not await _request(game.step_seconds(.2),"ferry turn"):
			return false
		if not _check(m.vec(m.attitude(m.pilot).omega).length()>.000001 and
				game.max_horizon()==game.end_time()-host.time_s and game.editor.horizon.text=="300",
				"Ferry steering changed the available forecast span"):
			return false
		game.editor.horizon.text="65"
		if not await _request(game.forecast(),"controlled forecast beyond one minute") or not _check(
				absf(m.times[-1]-host.time_s-65.)<1.e-8 and host.time_s==.2,"Controlled prediction changed live time or was truncated"):
			return false
		if not await _capture("ferry-turn"):
			return false
		game.show_editor()
		game.editor.kind.select(1)
		game.editor._kind(1)
		game.editor.frame.select(3)
		game.editor._kind(3)
		game.editor.horizon.text="4"
		game.editor.duration.text="2"
		game.editor.vector[0].text="0"
		game.editor.vector[2].text="-120000"
		if not await _request(game.preview_plan(),"body thrust preview"):
			return false
		var fuel_before:=_mass()
		if not _check(game.preview.nodes[0].frame=="body" and fuel_before==12000.,"Body axes changed on preview"):
			return false
		var expected:float=game.preview.mass_after_kg
		if not await _capture("body-thrust") or not await _request(game.confirm_plan(),"confirm body burn"):
			return false
		if not await _request(game.step_seconds(4.),"body burn"):
			return false
		ui.clear_layers()
		ui.set_layer("performance",true)
		if not _check(absf(_mass()-expected)<1.e-7 and host.header.inertia_kg_m2["SC-01"][0]<120000.
				and ui.feed.frame.pilot_performance.angular_acceleration_rad_s2>1./6.,
				"Body thrust failed to update live mass, inertia or steering authority"):
			return false
		if not await _capture("fuel-turn"):
			return false
		if not await _request(game.load_level("tutorial"),"fixed inertia training"):
			return false
		ui.clear_layers()
		ui.set_layer("sky",true)
		if not await _settle("sky control ready"):
			return false
		m=ui.model
		direction=ui.sky.sky_ray(pixel)
		ui.sky.point(pixel,false)
		if not await _settle("hold") or not _check(m.targets.has(m.pilot) and
				(-m.basis_for(m.pilot,"goal").z).dot(direction)>.999,"Direction was not accepted"):
			return false
		if not await _request(game.step_seconds(.2),"attitude response"):
			return false
		if not _check(m.vec(m.attitude(m.pilot).omega).length()>.000001,"No angular response"):
			return false
		if not await _capture("attitude"):
			return false
		m.stop_hold()
		if not await _settle("release hold") or not _check(not m.targets.has(m.pilot),"Hold not released"):
			return false
		# A release arriving before the hold receipt must win over tracking.
		m.hold(Basis.IDENTITY,{"kind":"body","id":"earth"})
		m.stop_hold()
		if not await _settle("release queued hold") or not _check(not m.targets.has(m.pilot) and
				m.tracked.is_empty(),"Pending hold replaced a release"):
			return false
		ui.sky.point(pixel,false)
		if not await _settle("retarget before play"):
			return false
		game._toggle()
		var start:float=host.time_s
		while host.time_s<start+.1 and Time.get_ticks_msec()<deadline:
			await get_tree().process_frame
		m.command_direction(m.feed.relative("moon",m.pilot),false,{"kind":"body","id":"moon"})
		var initial:int=m.point_sequence
		var limit:=Time.get_ticks_msec()+5000
		while m.point_sequence<initial+2 and host.failures==0 and Time.get_ticks_msec()<limit:
			await get_tree().process_frame
		if not _check(m.point_sequence>=initial+2 and m.tracked.has(m.pilot),
				"Live tracking did not refresh after changing direction"):
			return false
		var other:Vector2=ui.field.size*Vector2(.62,.31)
		var ray:Vector3=ui.sky.sky_ray(other)
		ui.sky.point(other,false)
		if not await _settle("interrupt live tracking") or not _check(not host.paused and m.tracked.is_empty()
				and (-m.basis_for(m.pilot,"goal").z).dot(ray)>.99999,"Tracking overwrote a newer click"):
			return false
		m.stop_hold()
		if not await _settle("live interruption") or not _check(not host.paused and
				not m.targets.has(m.pilot) and host.status("attitude")[0]==0.,"Still under attitude control"):
			return false
		game._toggle()
		if not await _settle("pause after release"):
			return false
	ui.clear_layers()
	print("ORBIT_CLASSIC sky, RTN, FP64 observations, fixed frame, controls and time cursor")
	return await _request(game.load_level("ferry"),"reset after controls")


func _ports() -> bool:
	var ui=game.ui
	var m=ui.model
	var p:Dictionary=m.feed.frame.proximity
	if not _check(ui.docking.visible and p.get("compatible",false) and p.gap_m>0.
			and absf(p.closing_m_s-.01)<.0001 and absf(p.roll_deg)>1.,"Lunar port telemetry"):
		return false
	ui.switch_port()
	if not _check(m.port_view and ui.field.camera.is_equal_approx(m.body()),"Port camera not attached"):
		return false
	if not await _capture("port"):
		return false
	ui.switch_port()
	var before:=_mass()
	ui.suggest()
	game.editor._change_unit(1)
	ui.translation()
	if not await _settle("translation") or not _check(game.preview.has("token") and
			absf(game.preview.end_s-15.)<1.e-6 and host.time_s==0. and _mass()==before,"Translation must be preview-only"):
		return false
	game.invalidate()
	game.show_editor()
	return true


func _personal(id:String) -> bool:
	var menu=game.menu
	for i in menu.scenes.size():
		if menu.scenes[i].id=="ferry":
			menu.choose(i)
	for i in menu.ship_picker.item_count:
		if menu.ship_picker.get_item_metadata(i)=="personal:"+id:
			menu.ship_picker.select(i)
	if not _check(menu.ship_picker.selected>0,"Exported ship missing from picker"):
		return false
	menu.start.pressed.emit()
	if not await _settle("shipyard import"):
		return false
	if not _check(host.body(game.pilot).tags.ship_type=="personal:"+id and
			not game.ui.model.hull_for(game.pilot).is_empty(),"Shipyard model or mass profile missing"):
		return false
	game.close_view()
	if not await _capture("personal"):
		return false
	if host.commands.has("attitude.hold"):
		var m=game.ui.model
		m.command_roll(20.)
		if not await _settle("imported ship hold") or not _check(m.targets.has(m.pilot),"Imported ship refused hold"):
			return false
		var delay:float=host.body(game.pilot).tags.delay_s
		if delay<59.:
			if not await _request(game.step_seconds(delay+.2),"imported ship turn"):
				return false
			if not _check(m.vec(m.attitude(m.pilot).omega).length()>0.,"No response from imported ship"):
				return false
	print("ORBIT_PERSONAL "+id+" mass_kg=",_mass())
	menu.ship_picker.select(0)
	return await _request(game.return_menu(),"personal ship exit")


func _coast_prediction() -> bool:
	var m=game.ui.model
	var grid:PackedFloat64Array=m.times
	var path:PackedFloat64Array=m.feed.tracks[m.pilot].a
	game.ui.pin(grid[-1])
	game._toggle()
	while host.time_s==grid[0] and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	if not _check(not host.paused and m.times==grid and not is_finite(m.review.time()),
			"Resume dropped forecast or left a stale cursor"):
		return false
	game.change_rate(2.)
	if not await _settle("change rate"):
		return false
	game._toggle()
	if not await _settle("pause coast") or not await _request(game.step_seconds(.5),"short coast"):
		return false
	if not _check(m.feed.tracks[m.pilot].a==path and absf(game.ui.slider.max_value-(grid[-1]-host.time_s))<1.e-6,
			"Coast changed samples or left the full timeline"):
		return false
	if not await _request(game.preview_plan("manual"),"temporary draft"):
		return false
	if not await _request(game.step_seconds(.1),"leave draft") or not _check(game.preview.is_empty()
			and m.review.draft.is_empty() and m.feed.tracks[m.pilot].a==path,"Stale draft replaced the active forecast"):
		return false
	game.forecast_seconds=180.
	if not await _request(game.forecast(),"longer forecast"):
		return false
	var end:float=m.times[-1]
	game.step_seconds(90.)
	if not await _settle("long coast") or not _check(m.times[-1]==end and host.paused and
			absf(m.horizon-90.)<1.e-8 and m.review.groups.any(func(g):return g.branch=="base" and g.id==m.pilot),
			"Long seek lost the unflown arc"):
		return false
	if host.commands.has("attitude.hold"):
		m.hold(Basis.IDENTITY)
		if not await _settle("control change") or not _check(m.times.is_empty(),"Stale forecast after a new controller command"):
			return false
	return true


func _curves() -> bool:
	var sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")
	# A straight first chord followed by an inflection whose midpoint lies
	# on the chord. Both halves must be refined and remain pickable.
	var track:={"stride":7,"a":PackedFloat64Array([
		0.,0.,0.,0.,1.,0.,0., 1.,1.,0.,0.,1.,0.,0.,
		2.,2.,0.,0.,1.,6.,0., 3.,3.,0.,0.,1.,6.,0.])}
	var group:Dictionary=sampling.segments({"ship":track},"ship","",1.,0.)[0]
	var shift:=PackedFloat64Array([0.,0.,0.])
	for branch in ["base","draft","ideal"]:
		group.branch=branch
		var far:Dictionary=sampling.display_group(group,shift,0.,Vector3.ZERO,1.e6,900.)
		var close:Dictionary=sampling.display_group(group,shift,0.,Vector3.ZERO,4.,900.)
		if not _check(close.times.size()>far.times.size() and close.times.size()==close.display.size()
				and close.times[-2]>2.5 and close.times[1]==1.,"Missing adaptive subdivision of "+branch):
			return false
		var worst:=0.
		for i in range(1,close.times.size()):
			var t:float=(close.times[i]+close.times[i-1])*.5
			var sample:Vector3=sampling._point(group,t,"right")
			worst=maxf(worst,sample.distance_to((close.display[i-1]+close.display[i])*.5)*900./4.)
		if not _check(worst<.45,"Excess chord deviation"):
			return false
		print("ORBIT_CURVE ",branch," knots=",group.times.size()," vertices=",close.times.size()," error_px=",worst)
	sampling.split_impulses(track,[{"kind":"impulse","at_s":2.,"vector":[0.,6.,0.]}],0.)
	var pieces:Array=sampling.segments({"ship":track},"ship","",1.,0.)
	var coarse:={"a":PackedFloat64Array([0.,1.,0.,0.,0.,1.,0.,100.,1.,0.,0.,0.,1.,0.]),"stride":7}
	var ref:={"a":PackedFloat64Array([0.,0.,0.,0.,0.,0.,0.,100.,0.,0.,0.,0.,0.,0.]),"stride":7}
	sampling.mark_sparse_arcs(coarse,ref)
	if not _check(sampling.sample(coarse,50.).is_empty() and not sampling.sample(coarse,100.).is_empty(),
			"Undersampled waiting orbit became a spurious arc"):
		return false
	return _check(pieces.size()==2 and sampling.sample(track,2.,"left")[4]==0. and
		sampling.sample(track,2.,"right")[4]==6.,"Impulse joined opposite tangents")


func _motion_frames() -> bool:
	var motion = preload("res://mods/orbit_game/frontend/classic/motion.gd").new()
	var h := {"slots":{"probe":0}, "orientation_xyzw":[], "centers_m":[], "metadata_revision":1}
	var a := PackedFloat64Array([0.,0.,0.,1.,0.,0.])
	var b := PackedFloat64Array([.05,0.,0.,1.,0.,0.])
	motion.add(0.,a,h,1.,100000)
	motion.add(.05,b,h,1.,150000)
	motion.add(.05,b.duplicate(),h,1.,155000)
	if not _check(motion.samples.size()==2 and motion.advance(180000) and motion.clock>0. and motion.clock<.05,
			"Same-time status reset buffered motion"):
		return false
	h.trajectory_break=true
	motion.add(.1,PackedFloat64Array([.1,0.,0.,101.,0.,0.]),h,1.,200000)
	if not _check(motion.samples.size()==1 and motion.clock==.1,"Blended through impulse"):
		return false
	h.trajectory_break=false
	motion.add(.15,b,h,1.,250000)
	motion.add(.15,a,h,1.,255000)
	return _check(motion.samples.size()==1 and motion.rows==a,"Same-time state change discarded")


func _suite() -> bool:
	if not _motion_frames() or not _curves():
		return false
	if not await _settle("catalog"):
		return false
	if not _check(game.menu.visible and not game.levels.is_empty() and game.ships.size()>=2 and
			host.bodies.is_empty() and host.paused,"Expected populated game menu with no live world"):
		return false
	if not await _capture("menu"):
		return false
	var menu = game.menu
	for i in menu.scenes.size():
		if menu.scenes[i].id=="ferry":
			menu.options[i].pressed.emit()
			break
	if not _check(menu.scenes[menu.index].id=="ferry" and not menu.start.disabled,
			"Ferry mission is unavailable"):
		return false
	menu.start.pressed.emit()
	if not await _settle("launch"):
		return false
	if not _check(not menu.visible and game.level.get("level")=="ferry" and
			host.selected==game.pilot and not game.pilot.is_empty() and host.bodies.size()>=2,
			"Ferry roster or pilot mismatch"):
		return false
	var original := _mass()
	if not _check(absf(original-12000.)<1.e-7,"Unexpected ferry mass"):
		return false
	game.close_view()
	if not await _settle("close camera"):
		return false
	if not _check(game.ui.field.focus==game.pilot and game.ui.field.near.visible,
			"Camera failed to center on current ship"):
		return false
	if not await _capture("flight") or not await _desktop() or not _draft():
		return false
	if not await preload("res://mods/orbit_game/frontend/test_handles.gd").new().run(self):
		return false
	game.overview()
	if not await _request(game.preview_plan("manual"),"isolated proposal"):
		return false
	if not _check(not game.preview.is_empty() and not game.preview.token.is_empty() and
			game.tracks.size()>=2 and game.preview.nodes[0].id==game.draft[0].id and
			_mass()==original and host.time_s==0. and not impulse,"Preview altered the committed flight"):
		return false
	if not _translation_during_review():
		return false
	game.ui.branch.select(game.ui.branch.item_count-1)
	game.ui.pin(game.ui.model.times[-1])
	game.ui.console._request_readout()
	if not _check(game.ui.model.review.branch=="draft" and
			game.ui.console.snapshot.bodies[0].mass.fuel_kg!=null and not game.ui.model.can_aim(),
			"Draft cursor did not isolate fuel and attitude"):
		return false
	game.ui.current()
	var expected := float(game.preview.mass_after_kg)
	if not _check(expected < original and game.editor.confirm.visible and
			not game.editor.confirm.disabled,"Confirmation UI was not armed"):
		return false
	var reviewed:PackedFloat64Array=game.ui.model.review.draft[game.pilot].a
	game.editor.confirm.pressed.emit()
	if not await _settle("explicit confirmation"):
		return false
	if not _check(game.preview.is_empty() and _mass()==original and game.ui.model.review.draft.is_empty()
			and game.ui.feed.tracks[game.pilot].a==reviewed and game.ui.model.review.nodes.size()==1
			and not game.editor.confirm.visible,"Confirmation lost the accepted route or moved the clock"):
		return false
	game.ui.route_button.pressed.emit()
	if not await _settle("read pending plan") or not _check(game._journal.visible and
			not game._plot_plan.disabled and game._history.text.contains(game.tr("待执行")),"Missing planned maneuver"):
		return false
	game._plot_plan.pressed.emit()
	if not await _settle("display route") or not _check(game.ui.model.review.groups.any(
			func(g):return g.id==game.pilot and g.branch=="base"),"Accepted path not drawn"):
		return false
	game.ui.action("pilot","SC-02")
	if not await _settle("other pilot") or not _check(game.ui.model.times.is_empty(),"Unrelated ship inherited the route"):
		return false
	game.ui.action("pilot","SC-01")
	if not await _settle("restore pilot") or not await _request(game.read_history(),"lookup accepted plan"):
		return false
	game._plot_plan.pressed.emit()
	if not await _settle("rebuild accepted route") or not _check(game.ui.model.review.nodes.size()==1
			and game.ui.model.times[-1]==20. and game.preview.is_empty() and host.time_s==0.,
			"Route lookup lost the planned horizon or armed a draft"):
		return false
	if not await _request(game.step_seconds(3.),"committed step"):
		return false
	if not _check(impulse and impulse_cut and absf(_mass()-expected)<1.e-7 and absf(float(host.time_s)-3.)<1.e-8,
			"Live step differed from preview or missed the impulse"):
		return false
	if not await _request(game.read_history(),"mass history") or not _check(
			game._journal.visible and game._history.text.contains(game.tr("已执行")),"Missing executed history"):
		return false
	# A read-only history query sends no KIN1. Observe the next committed frame.
	var jump_frame: int = host.header.frame_sequence
	if not await _request(game.step_seconds(.05),"coast after impulse"):
		return false
	if not _check(host.header.frame_sequence>jump_frame and host.header.get("trajectory_break")==false,
			"Impulse marker leaked into later frame"):
		return false
	game._journal.hide()
	game.ui.set_track(game.pilot,true)
	if not await _request(game.forecast(),"forecast") or not _check(not game.tracks.is_empty(),"Missing forecast"):
		return false
	if not await _coast_prediction():
		return false
	if not await _request(game.return_menu(),"close mission"):
		return false
	if not _check(menu.visible and host.bodies.is_empty(),"Old roster survived return to menu"):
		return false
	var personal:=OS.get_environment("ORBIT_GAME_TEST_SHIP")
	if personal!="" and not await _personal(personal):
		return false
	if not await _docking() or not await _fleet():
		return false
	if not await preload("res://mods/orbit_game/frontend/test_forecast.gd").new().run(self):
		return false
	if not await preload("res://mods/orbit_game/frontend/test_track_visibility.gd").new().run(self):
		return false
	if not await preload("res://mods/orbit_game/frontend/test_formation.gd").new().run(self):
		return false
	if OS.get_environment("ORBIT_GAME_TEST_TOUR")=="1" and not await _tour():
		return false
	if not await _request(game.load_level("tutorial"),"lunar tutorial"):
		return false
	if not await preload("res://mods/orbit_game/frontend/test_handles.gd").new().close_pair(self):
		return false
	if not await _ports():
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
	if not _check(not menu.visible and host.paused and host.time_s==0. and _mass()==original,"Restart did not reset mass"):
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

# This scenario exercises the optional add-on through the same controls as a
# regular flight. The extension tests its own panel via its test-only facade.
func _combat() -> bool:
	print("ORBIT_COMBAT_STAGE menu ms=",Time.get_ticks_msec())
	var chosen:=false
	for i in game.menu.scenes.size():
		if game.menu.scenes[i].id=="stress-burn":
			game.menu.options[i].pressed.emit()
			chosen=true
			break
	if not _check(chosen and game.menu.visible and not game.menu.start.disabled,"normal fleet menu"):
		return false
	if not await _capture("menu"):
		return false
	game.menu.start.pressed.emit()
	if not await _settle("1000 fleet") or not _check(game.level.get("level","")=="stress-burn","wrong flight menu entry"):
		return false
	var ui=game.ui
	if not _check(ui.addon.available and ui.model.ships.size()==1000 and game._fleet.visible,"flight extension missing "+ui.addon.fault):
		return false
	print("ORBIT_COMBAT_STAGE loaded ms=",Time.get_ticks_msec())
	if not await _request(game.preview_plan("fleet"),"1000 preview"):
		return false
	if not await _request(game.confirm_plan(),"1000 commit"):
		return false
	if not await _request(game.step_seconds(3.),"1000 running"):
		return false
	if not _check(game.fleet_active.size()==1000 and game.fleet_consumed>0.,"base fleet not burning"):
		return false
	print("ORBIT_COMBAT_STAGE burning ms=",Time.get_ticks_msec())
	var f=ui.field
	var old:=[f.focus,f.goal,ui.model.pilot,ui.model.reference,host.time_s]
	ui.layers.engage.pressed.emit()
	if not _check(ui.combat_box.visible and ui.addon.available,"flight combat panel did not open"):
		return false
	var pass_a:Dictionary=await ui.addon.exercise("start")
	if not _check(pass_a.ok,"extension "+pass_a.message):
		return false
	if not _check(old==[f.focus,f.goal,ui.model.pilot,ui.model.reference,host.time_s],"entering combat reset existing flight"):
		return false
	ui.toggle_list()
	ui.roster.search.text="SC-0"
	ui.roster.refresh()
	if not _check(ui.roster.entries["SC-01"].get_text(1).contains("100%"),"fleet status missing from Tab"):
		return false
	if not await _capture("roster"):
		return false
	ui.roster.search.text=""
	ui.roster.refresh()
	ui.toggle_list()
	ui.action("select","SC-01")
	ui.action("engage","SC-02")
	var pass_b:Dictionary=await ui.addon.exercise("launch")
	if not _check(pass_b.ok,"loadouts "+pass_b.message):
		return false
	print("ORBIT_COMBAT_STAGE launch ms=",Time.get_ticks_msec())
	if not await _request(game.step_seconds(1.),"flight and combat"):
		return false
	var inspect:Dictionary=await ui.addon.exercise("inspect")
	if not _check(inspect.ok and ui.addon.selected_round()=="M4","select missile "+inspect.message):
		return false
	ui.locate_selection()
	f.span=f.goal
	f.refresh()
	var pixel:Dictionary=await ui.addon.exercise("member_pixel")
	if not _check(pixel.ok,"focus "+pixel.message):
		return false
	# Select a different member of the compact batch from the map.
	for pressed in [true,false]:
		var click:=InputEventMouseButton.new()
		click.position=pixel.pixel
		click.pressed=pressed
		click.button_index=MOUSE_BUTTON_LEFT
		click.double_click=true
		f._gui_input(click)
	if not _check(ui.addon.selected_round()=="M6" and game.pilot=="SC-01","missile chart selection changed pilot"):
		return false
	var before_prediction:=_mass()
	ui.predict.pressed.emit()
	var guided:Dictionary=await ui.addon.exercise("guided_path")
	if not _check(guided.ok and _mass()==before_prediction and host.time_s==4.,"missile prediction "+guided.message):
		return false
	ui.action("select","SC-03")
	var pass_c:Dictionary=await ui.addon.exercise("drones")
	if not _check(pass_c.ok,"drones "+pass_c.message):
		return false
	if not _check(ui.model.ships.size()==1002 and ui.model.ships.has("UAV-1-1") and game.fleet_confirmed and game.fleet_active.size()==1000,"lost flight catalog or ledger"):
		return false
	print("ORBIT_COMBAT_STAGE drones ms=",Time.get_ticks_msec())
	ui.action("select","SC-01")
	if not await _request(game.step_seconds(5.),"fleet exchange"):
		return false
	if not _check(absf(game.fleet_consumed-1000.*12000.*7./(1200.*9.80665))<.0001,"wrong full fleet burn"):
		return false
	var check_fleet:Dictionary=await ui.addon.exercise("fleet")
	if not _check(check_fleet.ok,"1000 combat "+check_fleet.message):
		return false
	var stored_mass:float=_mass()
	print("ORBIT_COMBAT_STAGE exchange ms=",Time.get_ticks_msec())
	game.forecast_seconds=45.
	game.forecast_intervals=48
	var forecast_started:=Time.get_ticks_msec()
	if not await _request(game.forecast(game.ForecastScope.ALL),"combat fleet forecast"):
		return false
	if not _check(ui.model.future.paths.size()>=1002 and absf(ui.model.times[-1]-54.)<.0001 and
		host.time_s==9. and _mass()==stored_mass,"flight forecast coverage or live mutation"):
		return false
	print("ORBIT_COMBAT_FORECAST ships=",ui.model.ships.size()," span_s=45 intervals=48 elapsed_ms=",Time.get_ticks_msec()-forecast_started)
	ui.pin(24.)
	if not _check(not ui.addon.live() and ui.addon.details("SC-01").is_empty(),"live marks leaked into forecast"):
		return false
	ui.current()
	if not _check(ui.addon.live(),"flight did not resume after replay"):
		return false
	if not await _capture("predicted"):
		return false
	game.change_rate(2.)
	if not await _settle("rate"):
		return false
	game._toggle()
	var frame_times:=PackedFloat64Array()
	var stamp:=Time.get_ticks_usec()
	while host.time_s<11. and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
		var now:=Time.get_ticks_usec()
		frame_times.append((now-stamp)*.001)
		stamp=now
		if host.failures>0:
			return _check(false,"live operation failed")
		if frame_times.size()==5:
			var live_order:Dictionary=await ui.addon.exercise("order_live")
			if not _check(live_order.ok,"mid-flight order"):
				return false
	game._toggle()
	if not await _settle("pause after combat") or not _check(host.paused and host.time_s>=11. and not frame_times.is_empty(),"continuous flight"):
		return false
	var sum:=0.
	for dt in frame_times:
		sum+=dt
	frame_times.sort()
	print("ORBIT_COMBAT_FRAME samples=",frame_times.size()," mean_ms=",sum/frame_times.size(),
			" p95_ms=",frame_times[floori((frame_times.size()-1)*.95)]," t=",host.time_s)
	var active_flight:Dictionary=await ui.addon.exercise("live")
	if not _check(active_flight.ok,"live status "+active_flight.message):
		return false
	var previous_time:float=host.time_s
	print("ORBIT_COMBAT_STAGE tracking ms=",Time.get_ticks_msec())
	if not await _request(game.step_seconds(12.),"long combat advance"):
		return false
	if not _check(absf(host.time_s-previous_time-12.)<1.e-8 and host.paused and game.fleet_active.size()==1000,
			"long combat advance lost progress"):
		return false
	if not await _capture("advance"):
		return false
	print("ORBIT_COMBAT_STAGE seek ms=",Time.get_ticks_msec())
	if OS.get_environment("ORBIT_COMBAT_PACING")=="1" and not await _combat_pacing():
		return false
	var counter:Dictionary=await ui.addon.exercise("counter")
	if not _check(counter.ok,"missile defense "+counter.message):
		return false
	if not await _request(game.step_seconds(.25),"counter-launch"):
		return false
	var flying:Dictionary=await ui.addon.exercise("counter_live")
	if not _check(flying.ok,"intercept check "+flying.message):
		return false
	ui.layers.engage.pressed.emit()
	if not _check(not ui.combat_box.visible and ui.model.ships.size()==1002,"closing panel reset fleet"):
		return false
	if not await _request(game.return_menu(),"return"):
		return false
	if not _check(not ui.addon.available and ui.menu.visible,"addon still active in menu"):
		return false
	if not await _request(game.load_level("stress"),"2000 fleet"):
		return false
	if not _check(ui.model.ships.size()==2000 and ui.addon.available,"2000 load failed"):
		return false
	print("ORBIT_COMBAT_STAGE stress ms=",Time.get_ticks_msec())
	ui.action("engage","SC-04")
	var closest:Dictionary=await ui.addon.exercise("nearest")
	if not _check(closest.ok and ui.model.pilot=="SC-01","roster command "+closest.message):
		return false
	ui.select_ships(["SC-01","SC-03"])
	ui.action("engage","SC-02")
	var quick:Dictionary=await ui.addon.exercise("pair")
	if not _check(quick.ok,"2000 duel "+quick.message):
		return false
	ui.field.frame_selection(["SC-01","SC-02"])
	if not await _request(game.step_seconds(1.),"2000 exchange"):
		return false
	var ending:Dictionary=await ui.addon.exercise("finish")
	if not _check(ending.ok and ui.model.ships.size()==2000 and host.time_s==1. and host.header.mass_kg[host.body("SC-01").idx]<12000.,"2000 end "+ending.message):
		return false
	if not await _request(game.step_seconds(1.),"resume regular flight"):
		return false
	if not _check(host.time_s==2. and ui.model.ships.size()==2000,"flight did not resume"):
		return false
	ui.action("select","SC-01")
	ui.action("engage","SC-02")
	var fuze:Dictionary=await ui.addon.exercise("fuze")
	if not _check(fuze.ok,"near burst "+fuze.message):
		return false
	if not await _request(game.step_seconds(.25),"single proximity launch"):
		return false
	var preview_shell:Dictionary=await ui.addon.exercise("shell_path")
	if not _check(preview_shell.ok,"preview "+preview_shell.message):
		return false
	if not await _request(game.step_seconds(.25),"single proximity flight"):
		return false
	var fragments:Dictionary=await ui.addon.exercise("fuze_report")
	if not _check(fragments.ok,"proximity "+fragments.message):
		return false
	if not await _request(game.load_level("tutorial"),"moon level"):
		return false
	ui.layers.engage.pressed.emit()
	var fresh:Dictionary=await ui.addon.exercise("fresh")
	return _check(fresh.ok and host.failures==0,"independent restart "+fresh.message)

# Optional real-time exercise against the same committed fleet as _combat.
# Record renderer frame pacing separately from simulated clock throughput.
func _combat_pacing() -> bool:
	var ui=game.ui
	var f=ui.field
	# Autonomous thrust correctly invalidates the previously displayed
	# paths. Coast the two drones after their current burn and explicitly
	# request a fresh fleet prediction for the sustained rendering test.
	print("ORBIT_PACING_INITIAL time=",host.time_s," paths=",ui.model.future.paths.size()," scale=",host.time_scale)
	if host.time_s<24. and not await _request(game.step_seconds(24.-host.time_s),"finish drone burn"):
		return false
	var prepared:Dictionary=await ui.addon.exercise("pacing_ready")
	if not _check(prepared.ok,"pacing setup "+prepared.message):
		return false
	game.forecast_seconds=45.
	game.forecast_intervals=48
	if not await _request(game.forecast(game.ForecastScope.ALL),"sustained flight prediction"):
		return false
	var start:float=host.time_s
	if not _check(host.paused and absf(host.time_scale-2.)<.001 and game.fleet_active.size()==1000 and
			ui.model.ships.size()==1002 and ui.model.future.paths.size()>=1002,"invalid pacing workload"):
		return false
	game._toggle()
	while host.paused and Time.get_ticks_msec()<deadline:
		await get_tree().process_frame
	for stage in ["flight","roster","targets","zoom"]:
		var frames:=PackedFloat64Array()
		var stamp:=Time.get_ticks_usec()
		var since:=stamp
		var base:float=host.time_s
		var actions:=0
		var above50:=0
		var above100:=0
		if stage=="roster":
			ui.toggle_list()
			if not _check(ui.roster.visible,"roster not visible"):
				return false
		if stage=="zoom":
			ui.toggle_list()
		while host.time_s-base<6. and Time.get_ticks_msec()<deadline:
			if stage=="targets" and host.time_s-base>=actions*.75 and actions<8:
				var changed:Dictionary=await ui.addon.exercise("cycle_target")
				if not _check(changed.ok,"target cycling"):
					return false
				actions+=1
			if stage=="zoom" and host.time_s-base>=actions*1.5 and actions<4:
				var camera:Dictionary=await ui.addon.exercise("switch_view")
				if not _check(camera.ok,"tracking change"):
					return false
				actions+=1
			await get_tree().process_frame
			var now:=Time.get_ticks_usec()
			var dt:float=(now-stamp)*.001
			frames.append(dt)
			above50+=int(dt>50.)
			above100+=int(dt>100.)
			stamp=now
			if host.failures>0 or host.paused:
				return _check(false,"clock stopped during pacing")
		if not _check(not frames.is_empty() and host.time_s-base>=6.,"incomplete pacing"):
			return false
		frames.sort()
		var elapsed:float=(stamp-since)*.001
		var row:={"stage":stage,"frames":frames.size(),"mean_ms":elapsed/frames.size(),
			"p50_ms":frames[floori((frames.size()-1)*.5)],"p95_ms":frames[floori((frames.size()-1)*.95)],
			"p99_ms":frames[floori((frames.size()-1)*.99)],"max_ms":frames[-1],"over_50ms":above50,
			"over_100ms":above100,"t_s":host.time_s,"elapsed_ms":elapsed,"sim_rate":(host.time_s-base)*1000./elapsed,
			"actions":actions,"ships":ui.model.ships.size(),"burning":game.fleet_active.size(),"paths":ui.model.future.paths.size()}
		print("ORBIT_PACING ",JSON.stringify(row))
		if not _check(ui.model.future.paths.size()>=1002 and ui.model.times[-1]-start>=44.9999,"forecast expired during "+stage):
			return false
	game._toggle()
	if not await _settle("pacing finish"):
		return false
	var done:Dictionary=await ui.addon.exercise("pacing_done")
	return _check(done.ok and host.paused and host.time_s-start>=24. and game.fleet_active.size()==1000 and
		ui.model.ships.size()==1002 and f.span>0.,"pacing incomplete")
