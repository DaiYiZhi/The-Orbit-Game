extends SceneTree

var win


func _initialize() -> void:
	call_deferred("run")


func until(predicate: Callable, stage: String) -> bool:
	var started := Time.get_ticks_msec()
	while not predicate.call():
		if Time.get_ticks_msec()-started>190000 or win.menu.visible:
			push_error(stage+" / "+win.menu.result.text+" / "+win.planner.status.text)
			quit(1)
			return false
		await process_frame
	return true


func check_tour(key: String) -> bool:
	win.enter(key)
	var p = win.planner
	var feed = win.model.feed
	if not await until(func(): return feed.ready and feed.frame.get("pilot")=="SC-01" and win.model.paused(),"launch"):
		return false
	win.open_quick()
	var panel = p.tour
	if key=="journey":
		panel.display()
	if not panel.is_visible_in_tree() or panel.stages.size()!=1 or not panel.automatic.button_pressed:
		push_error("Auto planning must start from just a destination")
		return false
	var destination := "moon" if key=="journey" else ("europa" if key=="jovian" else "mars")
	var end_stage: Dictionary = panel.stages[0]
	end_stage.dest.select(panel.targets.find(destination))
	end_stage.alt.text = "100" if key!="expedition" else "500"
	if key=="journey":
		end_stage.days.text = "4"
		end_stage.boost.text = "50"
		end_stage.angle.text = "30"
	else:
		p.fields.tour_min_count.text = "3" if key=="jovian" else "2"
		p.fields.tour_count.text = "3"
		p.fields.tour_earliest.text = "0.5" if key=="jovian" else "150"
		p.fields.tour_latest.text = "25" if key=="jovian" else "1200"
	panel.changed()
	if key=="expedition":
		panel.request(true)
		if not await until(func(): return p.window_id=="","search"):
			return false
		if panel.alternatives.get_child_count()<1:
			push_error("Missing alternatives "+p.status.text)
			return false
		panel.alternatives.get_child(0).pressed.emit()
		if panel.stages.size()<3 or panel.automatic.button_pressed:
			push_error("Automatic route could not be edited")
			return false
		panel.automatic.button_pressed = true
	panel.request(false)
	if not await until(func(): return p.window_id=="","solve"):
		return false
	if not p.draft.visible or p.nodes.size()<2 or not p.token.is_empty():
		push_error("Missing draft "+p.status.text)
		return false
	p.request_preview()
	if not await until(func(): return not p.pending,"review"):
		return false
	if p.token.is_empty():
		push_error("No token "+p.status.text+" / "+str(p.last_review))
		return false
	var predictions: Array = p.last_review.encounters.duplicate(true)
	if key=="journey" and absf(predictions[0].boost_m_s-50.)>.01:
		push_error("unaccounted lunar boost")
		return false
	if predictions.back().id!=destination or predictions.size()<int(p.fields.tour_min_count.text)+1:
		push_error("destination or minimum flyby count lost")
		return false
	if key=="jovian" and not predictions.any(func(e): return e.has("resonance") and absf(e.ship_turns-e.resonance[1])<.08):
		push_error("missed resonance")
		return false
	p.ask_confirm()
	if not p.dialog.visible or not p.confirmation.text.contains("B·T"):
		push_error("Missing flyby details")
		return false
	p.dialog.hide()
	p.confirm()
	if not await until(func(): return p.commit_id.is_empty() and not p.library.active().is_empty(),"commit"):
		return false
	win.open_quick()
	if panel.active_events.size()<1:
		push_error("Missing journey step controls")
		return false
	print("TOUR_CHECK ",key," ",panel.active_events.size())
	if key in ["expedition","jovian"]:
		var end: float = panel.active_events.back().time_s
		p.step_requested.emit((end-feed.clock)/86400.)
		win.steps.choose_stop.button_pressed = false
		win.steps.begin()
		if not await until(func(): return win.steps.state=="play" or absf(feed.clock-end)<.001,"live tour"):
			return false
		win.steps.stop()
		if absf(feed.clock-end)>.001:
			push_error("missed final stop")
			return false
		var stop: Dictionary = panel.active_events.back()
		var relative := PackedFloat64Array()
		for axis in 3:
			relative.append(feed.rows[feed.slots["SC-01"]*6+axis]-feed.rows[feed.slots[stop.id]*6+axis])
		var actual := sqrt(relative[0]**2+relative[1]**2+relative[2]**2)-float(feed.bodies[stop.id].r)
		if absf(actual-stop.altitude_m)>5000.:
			push_error("live miss "+key+" "+str(actual))
			return false
		print("TOUR_LIVE ",key," ",actual," m")
	win.return_menu()
	await process_frame
	return true


func run() -> void:
	var loading = preload("res://flight/session.gd").new()
	loading.scene_id = "expedition"
	loading.source = loading.Source.LOCAL
	loading.deadline = 1
	loading.feed.control({"type":"flight.preparing","scene":"other","elapsed_s":18})
	assert(loading.deadline==1)
	loading.feed.control({"type":"flight.preparing","scene":"expedition","elapsed_s":19})
	assert(loading.deadline>Time.get_ticks_msec() and loading.preparing_s==19 and not loading.feed.ready)
	loading.close()
	assert(loading.deadline==0 and loading.preparing_s==-1)
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	for key in OS.get_environment("TEST_TOURS").split(","):
		if not await check_tour(key):
			quit(1)
			return
	print("TOURS_PASSED")
	quit()
