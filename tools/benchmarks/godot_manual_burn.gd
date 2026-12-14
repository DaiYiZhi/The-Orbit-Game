extends SceneTree
## Exercise a manual handle and its confirmation dialog in a fresh local world.
const SHIP := "SC-02"
var win
var report := {"case":"manual_burn","ok":false,"preview_ms":[],"release_ms":[]}


func _initialize() -> void:
	call_deferred("run")


func fail(reason: String) -> bool:
	report.error = reason
	report.status = win.planner.status.text
	print("CASE ",JSON.stringify(report))
	quit(1)
	return false


func wait_for(test: Callable, reason: String) -> bool:
	var deadline := Time.get_ticks_msec()+30000
	while not test.call():
		if win.menu.visible or Time.get_ticks_msec()>deadline:
			return fail(reason)
		await process_frame
	return true


func stats(values: Array) -> Dictionary:
	values.sort()
	return {"n":values.size(),"p50":values[ceili(.5*values.size())-1],
		"p95":values[ceili(.95*values.size())-1],"max":values.back(),
		"over_33ms":values.filter(func(ms): return ms>1000./30.).size()}


func run() -> void:
	root.gui_embed_subwindows = true
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	report.gpu = RenderingServer.get_video_adapter_name()
	report.window = str(root.size)
	var feed = win.feed
	var planner = win.planner
	win.enter("solar")
	if not await wait_for(func(): return feed.ready and feed.tracks.size()==110,"No solar forecast"):
		return
	win.action("pilot",SHIP)
	win.action("select",SHIP)
	if not await wait_for(func(): return feed.frame.pilot==SHIP,"Missing pilot"):
		return
	win.open_plan()
	await RenderingServer.frame_post_draw
	var initial: float = feed.frame.fuel[SHIP]
	for dv in [100.,200.,300.,400.]:
		var automatic: bool = dv>=300.
		planner.handles.automatic.button_pressed = automatic
		if not planner.handles.begin_drag(1):
			fail("Cannot edit tangential handle")
			return
		planner.handles.set_value(dv)
		var started := Time.get_ticks_usec()
		planner.handles.finish_drag()
		if not automatic:
			planner.request_preview()
		while planner.pending or not planner.handles.debounce.is_stopped():
			await RenderingServer.frame_post_draw
			if win.menu.visible or Time.get_ticks_usec()-started>30000000:
				fail("Preview timed out")
				return
		var elapsed := (Time.get_ticks_usec()-started)*.001
		if automatic:
			report.release_ms.append(elapsed)
		else:
			report.preview_ms.append(elapsed)
		if (planner.token.is_empty() or planner.burn_fit.get("mode")!="auto"
				or not planner.draft_tracks.has(SHIP) or not planner.ideal_tracks.has(SHIP)
				or absf(planner.burn_fit.target_delta_v_m_s-dv)>1.e-6
				or feed.clock!=0. or feed.frame.fuel[SHIP]!=initial):
			fail("Missing reviewed burn or preview changed live flight")
			return
	var segment: Dictionary = planner.burn_fit.plan.segments[0]
	report.ignition_s = segment.start_s
	report.cutoff_s = segment.start_s+segment.duration_s
	report.expected_kg = planner.last_review.fuel_kg
	planner.ask_confirm()
	await RenderingServer.frame_post_draw
	if not planner.dialog.visible:
		fail("Missing confirmation dialog")
		return
	planner.dialog.confirmed.emit()
	var accepted := func(): return planner.commit_id=="" and not planner.library.active().is_empty()
	if not await wait_for(func(): return accepted.call() and feed.tracks.size()==110,"No confirmed plan and forecast"):
		return
	for choice in win.footer.get_children():
		if choice is OptionButton:
			for i in choice.item_count:
				if choice.get_item_text(i)=="10×":
					choice.select(i)
					choice.item_selected.emit(i)
	if not await wait_for(func(): return feed.timing.get("time_scale")==10,"Missing speed change"):
		return
	win.pause_flight()
	var start := Time.get_ticks_usec()
	var last := start
	var clock := 0.
	var frames := []
	var steps := []
	var during := []
	var slow := []
	while feed.clock<report.cutoff_s+10.:
		await RenderingServer.frame_post_draw
		var now := Time.get_ticks_usec()
		var ms := (now-last)*.001
		frames.append(ms)
		if feed.clock>=report.ignition_s and clock<=report.cutoff_s:
			during.append(ms)
		if ms>1000./30.:
			slow.append([feed.clock,ms,feed.forecast_revision])
		if feed.clock>clock:
			steps.append(feed.frame.step_ms)
			clock = feed.clock
		last = now
		if win.menu.visible or now-start>30000000:
			fail("Flight stalled")
			return
	report.actual_kg = initial-feed.frame.fuel[SHIP]
	if (during.is_empty() or absf(report.actual_kg-report.expected_kg)>1.e-6
			or not planner.library.active().is_empty()):
		fail("Burn did not finish with reviewed fuel consumption")
		return
	report.actual_rate = clock*1.e6/(last-start)
	report.render_ms = stats(frames)
	report.burn_render_ms = stats(during)
	report.step_ms = stats(steps)
	report.slow_frames = slow
	report.ok = true
	print("CASE ",JSON.stringify(report))
	win.return_menu()
	quit()
