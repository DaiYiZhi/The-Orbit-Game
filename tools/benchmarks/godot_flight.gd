extends SceneTree
var win
var output: String
var seconds: float
var model
var field
var selection_ms := 0.
var selection_samples := []
var preview_ms := 0.


func _initialize():
	call_deferred("run")


func capture(name: String):
	await process_frame
	await RenderingServer.frame_post_draw
	var frame := root.get_texture().get_image()
	if frame.save_png(output.path_join(name+".png"))!=OK:
		push_error("Screenshot failed")


func wait_for(test: Callable) -> bool:
	var start := Time.get_ticks_msec()
	while not test.call():
		if Time.get_ticks_msec()-start>25000 or win.menu.visible:
			push_error("Session did not become ready "+win.menu.result.text+" "+win.planner.status.text)
			quit(1)
			return false
		await process_frame
	return true


func measure(mode: String):
	await capture(mode)
	var samples := []
	var physics := []
	var last_frame := -1
	var start := Time.get_ticks_usec()
	var last := start
	var initial: float = model.feed.clock
	var next := 0.
	while true:
		var now := Time.get_ticks_usec()
		var t := (now-start)*1e-6
		if t>=seconds:
			break
		match mode:
			"orbit": field.turn(Vector2(.13,.03))
			"scales":
				field.goal = exp(lerpf(log(120.),log(1.6e13),.5-.5*cos(t*.7)))
				field.turn(Vector2(.2,0))
			"compare": field.turn(Vector2(.12,.13))
			"scrub":
				win.timeline.pin(model.feed.clock+65.+1500.*(.5+.5*sin(t*.32)),"left","draft")
			"window":
				if t>=next:
					win.planner.fields.dep0.text = str(60.+t)
					win.planner.request_window()
					next = t+5.
			"sky":
				if t>=next:
					model.command_direction(win.sky.sky_ray(win.sky.size*.5+Vector2(90.*sin(t),80.*cos(t))))
					next = t+2.
				field.turn(Vector2(.11,-.04))
			"terminal":
				if t>=next:
					win.console._submit("state SC-37 --ref earth")
					next = t+2.
			"replay","dock": field.turn(Vector2(.15,.04))
		await process_frame
		var finish := Time.get_ticks_usec()
		samples.append((finish-last)*.001)
		last = finish
		if model.feed.frame.has("frame_sequence") and last_frame!=int(model.feed.frame.frame_sequence):
			last_frame = int(model.feed.frame.frame_sequence)
			if model.feed.frame.step_ms>0 and not model.paused():
				physics.append(model.feed.frame.step_ms)
	samples.sort()
	physics.sort()
	print("CASE ",JSON.stringify({"case":mode,"adapter":RenderingServer.get_video_adapter_name(),
		"display":DisplayServer.get_name(),"size":str(root.size),"seconds":(last-start)*1e-6,
		"sim_s":model.feed.clock-initial,"n":samples.size(),"p50_ms":samples[samples.size()/2],
		"p95_ms":samples[floori(samples.size()*.95)],"max_ms":samples.back(),
		"physics_p95_ms":physics[floori(physics.size()*.95)] if physics else null,
		"godot_static_mib":OS.get_static_memory_usage()/1048576.,"selection_ms":selection_ms,
		"selection_samples":selection_samples,"preview_ms":preview_ms}))


func run():
	var args := OS.get_cmdline_user_args()
	output = args[0]
	seconds = float(args[1])
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	model = win.model
	field = win.field
	await process_frame
	await capture("menu")
	win.enter("solar")
	if not await wait_for(func(): return model.feed.ready and model.feed.tracks.size()==110):
		return
	for dims in [Vector2i(1060,650),Vector2i(1920,1080),Vector2i(1280,760)]:
		root.size = dims
		await create_timer(.25).timeout
		win.toggle_list()
		await capture("list-%d"%dims.x)
		win.toggle_list()
	var start := Time.get_ticks_usec()
	for i in 12:
		await process_frame
		start = Time.get_ticks_usec()
		win.action("select","SC-37" if i%2 else "SC-64")
		await RenderingServer.frame_post_draw
		selection_samples.append((Time.get_ticks_usec()-start)*.001)
	selection_ms = selection_samples.max()
	win.action("pilot","SC-37")
	win.action("target","SC-64")
	win.action("track","SC-64")
	if not await wait_for(func(): return model.feed.frame.pilot=="SC-37"):
		return
	win.pause_flight()
	if not await wait_for(func(): return model.feed.clock>.15):
		return
	await measure("orbit")
	field.focus_on("SC-37")
	await measure("scales")
	field.instant = true
	field.go_to("all")
	await capture("solar")
	field.instant = false
	win.pause_flight()
	if not await wait_for(func(): return model.paused()):
		return
	field.home()
	win.open_plan()
	start = Time.get_ticks_usec()
	win.planner.request_preview()
	if not await wait_for(func(): return not win.planner.pending):
		return
	if win.planner.token=="":
		push_error("Real preview failed "+win.planner.status.text)
	preview_ms = (Time.get_ticks_usec()-start)*.001
	await capture("nodes")
	win.planner.hide()
	await measure("compare")
	win.timeline.pin(model.feed.clock+180.,"left","draft")
	await measure("scrub")
	win.timeline.current()
	win.open_quick("SC-64")
	win.planner.request_window()
	if not await wait_for(func(): return win.planner.window_id==""):
		return
	await measure("window")
	win.planner.close()
	win.set_layer("sky",true)
	await process_frame
	model.command_direction(win.sky.sky_ray(win.sky.size*.5+Vector2(70,-80)))
	win.pause_flight()
	if not await wait_for(func(): return not model.paused()):
		return
	await measure("sky")
	win.pause_flight()
	if not await wait_for(func(): return model.paused()):
		return
	var event: Dictionary = model.event_log.front()
	model.review.event_frame = event.duplicate(true)
	model.review.event_frame.attitudes = {event.bodies[0]:event}
	win.clear_layers()
	field.instant = true
	field.focus_on("SC-37")
	await measure("replay")
	win.timeline.current()
	field.instant = false
	win.set_layer("sky",true)
	await process_frame
	win.toggle_pro()
	win.toggle_terminal()
	win.console._submit("state SC-37 --ref earth")
	await create_timer(.75).timeout
	await measure("terminal")
	win.console.reset()
	win.return_menu()
	win.enter("solar")
	if not await wait_for(func(): return model.feed.ready):
		return
	win.action("pilot","SC-01")
	win.action("target","SC-02")
	win.set_layer("dock",true)
	win.field.go_to("pair")
	if not await wait_for(func(): return model.feed.frame.proximity.get("compatible",false)):
		return
	await create_timer(.4).timeout
	await measure("dock")
	win.return_menu()
	quit()
