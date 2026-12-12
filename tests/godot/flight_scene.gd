extends SceneTree
var win
var failed := false
var count := 0


func _initialize():
	call_deferred("test")


func check(value, why: String):
	if not value:
		failed = true
		push_error(why)


func until(condition: Callable, reason: String) -> bool:
	var start := Time.get_ticks_msec()
	while not condition.call():
		if Time.get_ticks_msec()-start>14000 or win.menu.visible:
			push_error(reason+" "+win.menu.result.text+" "+win.toast.text+" "+win.planner.status.text)
			quit(1)
			return false
		await process_frame
	return true


func mouse(p: Vector2, pressed: bool, right := false):
	var e := InputEventMouseButton.new()
	e.position = p
	e.global_position = p
	e.pressed = pressed
	e.button_index = MOUSE_BUTTON_RIGHT if right else MOUSE_BUTTON_LEFT
	win.field._gui_input(e)


func test():
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	var m = win.model
	var f = m.feed
	var seen := {}
	for i in 10:
		win.enter("solar")
		if not await until(func(): return f.ready,"new world"):
			return
		check(not seen.has(m.instance) and m.paused() and f.clock==0.,"stale session")
		check(m.pilot=="" and m.partner=="" and m.selected=="" and win.field.focus=="earth","implicit roles")
		seen[m.instance] = true
		if i!=9:
			win.return_menu()
			check(not f.ready and f.tracks.is_empty() and not f.socket,"cross-session state")
			await process_frame
	win.toggle_list()
	check(win.roster.entries.size()==110,"incomplete roster %d/%d"%[win.roster.entries.size(),f.order.size()])
	win.roster.search.text = "SC-37"
	win.roster.refresh()
	check(win.roster.entries.keys()==["SC-37"],"stable roster search")
	win.action("select","SC-37")
	win.action("focus","SC-37")
	win.action("reference","SC-64")
	win.action("pilot","SC-37")
	win.action("target","SC-24")
	win.action("track","SC-24")
	win.action("track","SC-58")
	win.action("select","SC-58")
	check(m.burn_reference=="earth" and m.pilot=="SC-37" and m.partner=="SC-24" and win.field.focus=="SC-37","independent roles")
	win.roster.hide()
	if not await until(func(): return f.tracks.size()==110 and f.frame.pilot=="SC-37","full FT2"):
		return
	check(f.frame.has("inertial_origin") and f.frame.has("origin_revision") and f.pair_state.size()==6,"local KIN1 origin or differential state missing")
	check(f.tracks["SC-01"].has("pair") and f.tracks["SC-02"].has("pair"),"missing differential FT2 track")
	var old_sequence: int = f.sequence
	win.timeline.pin(90.,"left","base")
	check(m.review.sample_scene(m,"base",90.).size()==110,"incomplete simultaneous sampling")
	check(not m.review.relative(m,"SC-58","SC-24","base").is_empty(),"missing comparison")
	check(f.sequence==old_sequence and f.clock==0.,"read-only cursor sent command")
	win.timeline.current()
	win.open_plan("")
	win.planner.request_preview()
	if not await until(func(): return not win.planner.pending,"preview timeout"):
		return
	check(win.planner.token!="" and m.review.draft.has("SC-37") and m.review.nodes.size()==1,"preview "+win.planner.status.text)
	if not m.review.nodes.is_empty():
		win.timeline.pin(m.review.nodes[0].time_s,"left","draft")
		var left = m.review.relative(m,"SC-37","SC-64","draft")
		win.timeline.pin(m.review.nodes[0].time_s,"right","draft")
		var right = m.review.relative(m,"SC-37","SC-64","draft")
		check(left.has("v") and right.has("v") and left.v.distance_to(right.v)>.99,"impulse edges")
	win.timeline.current()
	win.planner.hide()
	win.set_mode(1)
	await process_frame
	var mid: Vector2 = win.field.size*.5
	var pose: Basis = m.body()
	old_sequence = f.sequence
	mouse(mid,true)
	mouse(mid+Vector2(6,0),false)
	check(f.sequence==old_sequence,"drag submitted direction")
	mouse(mid+Vector2(51,9),true)
	mouse(mid+Vector2(51,9),false)
	check(f.sequence==old_sequence+1,"click count")
	if not await until(func(): return m.pending_point=="" and not m.event_log.is_empty(),"point ack"):
		return
	check(pose.is_equal_approx(m.body()),"paused rotation")
	win.pause_flight()
	if not await until(func(): return f.clock>.12,"clock"):
		return
	check(not m.body().is_equal_approx(pose),"no rotation")
	win.pause_flight()
	if not await until(func(): return m.paused(),"pause"):
		return
	win.set_mode(0)
	win.action("pilot","SC-01")
	win.action("target","SC-02")
	win.set_mode(2)
	if not await until(func(): return f.frame.proximity.get("compatible",false),"A1 ports"):
		return
	win.timeline.update_dock()
	var chart = win.field.near
	var nose: Vector3 = chart.own.to_global(Vector3.FORWARD*5.5)
	var other: Vector3 = chart.target.to_global(Vector3.FORWARD*5.5)
	check(abs(nose.distance_to(other)/chart.unit_scale-.4)<.001,"displayed interface gap")
	check(win.timeline.compatible and win.timeline.corrections.size()==3,"docking tools")
	win.return_menu()
	await process_frame
	win.enter("neptune")
	if not await until(func(): return f.ready and f.tracks.size()==110,"Neptune initial tracks"):
		return
	var primary := "neptune_barycenter"
	check(f.info.inertial_origin.body_id==primary and f.info.inertial_origin.position_ssb_m[0]>4e12,"wrong origin in catalogue")
	check(f.relative(primary,"").is_zero_approx() and f.relative(primary,"",true).is_zero_approx(),"wrong initial origin in KIN1")
	check(f.tracks[primary].a[1]==0. and f.tracks[primary].a[4]==0.,"wrong initial origin in FT2")
	win.action("pilot","SC-01")
	win.action("target","SC-02")
	win.set_mode(2)
	if not await until(func(): return f.frame.proximity.get("compatible",false),"Neptune ports"):
		return
	win.field.home()
	check(chart.origin_id=="SC-01" and chart.own.visible and chart.target.visible,"Neptune local pair frame")
	nose = chart.own.to_global(Vector3.FORWARD*5.5)
	other = chart.target.to_global(Vector3.FORWARD*5.5)
	var p: Dictionary = f.frame.proximity
	var d := sqrt(p.gap_m*p.gap_m+p.offset_m[0]*p.offset_m[0]+p.offset_m[1]*p.offset_m[1])
	check(absf(nose.distance_to(other)/chart.unit_scale-d)<.00002,"Neptune port geometry")
	win.pause_flight()
	if not await until(func(): return f.clock>.25,"Neptune moving"):
		return
	check(f.display_clock<=f.clock and f.display_clock>0. and f.motion.samples.size()>0,"local motion queue")
	win.pause_flight()
	if not await until(func(): return m.paused(),"Neptune pause"):
		return
	check(f.display_clock==f.clock and f.motion.samples.is_empty(),"paused local frame")
	win.return_menu()
	await process_frame
	win.enter("practice2")
	check(not m.live and not win.menu.visible and m.offset==1620.,"custom tutorial routing")
	win.return_menu()
	win.menu.choose(win.menu.scenes.size()-3)
	win.menu.trial.pressed.emit()
	if not await until(func(): return win.benchmark.state=="confirm","personal benchmark"):
		return
	check(m.pilot=="LAB-01" and m.partner=="LAB-02" and f.info.scene.id=="local","JSON roles")
	check(win.benchmark.details.text.contains("LAB-01") and m.paused() and f.clock==0.,"fresh confirmation")
	win.benchmark.dialog.canceled.emit()
	check(win.menu.visible and not f.ready,"cancel custom trial")
	await process_frame
	print("SCENE_CHECK ",not failed)
	quit(1 if failed else 0)
