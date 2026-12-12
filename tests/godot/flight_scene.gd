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


func check_surfaces(m):
	var chart = win.field.near
	var radius: float = m.radius("earth")
	var mid: Vector2 = chart.size*.5
	var axes := Basis.IDENTITY
	# The centre is off screen but the near edge of the disk remains visible.
	chart.present(m,axes,1.8*radius,Vector2(mid.x+24.,0.),"earth",1.)
	check(not chart.labels.has("earth") and chart.surface_at(Vector2(mid.x*2.-4.,mid.y))=="earth","off-centre disk pick")
	check(chart.surface_at(Vector2(4.,mid.y))!="earth","picked empty space outside the limb")
	for height in [.85*radius,radius/chart.DIST*chart.UNIT,.4*radius,5.]:
		chart.present(m,axes,height,Vector2.ZERO,"earth",1.)
		check(chart.surface_at(mid)=="earth","missing surface at zoom %s"%height)
		if not chart.spheres.has("earth"):
			continue
		var distance: float = chart.spheres.earth.hit(Vector3.FORWARD)
		check(distance>chart.camera.near and is_finite(distance),"near plane cut the globe")
		check(chart.visible_point(Vector3.FORWARD*(distance+chart.camera.near)*.5),"lost foreground")
		check(not chart.visible_point(Vector3.FORWARD*(distance+1.)),"marker visible through surface")
		check(chart.shapes.earth.visible and chart.shapes.earth.mesh is QuadMesh,"missing analytic near surface")
	var radial: Vector3 = m.feed.display_relative("SC-01","earth").normalized()
	var face = preload("res://flight/geometry.gd").look(radial,Vector3.BACK,Vector3.UP)
	chart.present(m,face,30.,Vector2.ZERO,"SC-01",1.)
	check(chart.labels.has("SC-01") and chart.surface_at(mid)=="earth","foreground ship against Earth")
	var away = preload("res://flight/geometry.gd").look(-radial,Vector3.BACK,Vector3.UP)
	chart.present(m,away,radius,Vector2.ZERO,"SC-01",1.)
	check(chart.surface_at(mid)=="earth" and not chart.labels.has("SC-01"),"ship focus crossed Earth")
	check(not chart.guides.circle.surface_get_material(0).no_depth_test and not chart.stroke.no_depth_test,"paths bypassed depth test")
	win.field.refresh()


func check_gizmo():
	var field = win.field
	var planner = win.planner
	var handles = planner.handles
	var feed = win.feed
	var gizmo = field.gizmo
	# The display origin follows SC-64, while the node itself uses Earth RTN.
	var sample := preload("res://flight/sampling.gd").relative(feed.tracks,planner.pilot,win.model.reference,
		feed.clock+handles.value(3),"left",feed.scale,feed.inertial_shift)
	if sample.size()!=6:
		check(false,"no FT2 state for the first impulse")
		return
	var pos := preload("res://flight/sampling.gd").translated(sample,[],1.,feed.displacement(win.model.reference,"earth",false,true))
	var old := [field.camera,field.focus,field.span,field.goal,field.pan,field.instant]
	field.instant = true
	field.camera = preload("res://flight/geometry.gd").look(pos,Vector3.BACK,Vector3.UP)
	field.fly(win.model.radius("earth")*3.4,"earth")
	gizmo.layout(field,planner)
	check(gizmo.hits.size()==7,"missing map handles")
	var sequence: int = feed.sequence
	for hit in gizmo.hits:
		var start: float = handles.value(hit.axis)
		check(gizmo.start(hit.point) and handles.active_axis==hit.axis,"wrong hit axis")
		var step: Vector2 = hit.direction*hit.get("side",1.)*8.
		gizmo.move_by(step,false)
		var change: float = handles.value(hit.axis)-start
		check(change*hit.get("side",1.)>0.,"wrong drag sign")
		gizmo.move_by(step,true)
		check(absf(handles.value(hit.axis)-start-change*1.05)<.0001,"map fine drag")
		gizmo.finish(true)
		check(handles.active_axis==-1 and handles.value(hit.axis)==start,"map drag undo")
	if not gizmo.hits.is_empty():
		check(gizmo.start(gizmo.hits[0].point),"start node time drag")
		planner._append_node()
		var next_time: float = planner.handles.value(3)
		gizmo.move_by(Vector2(15.,15.),false)
		gizmo.finish()
		gizmo.layout(field,planner)
		check(gizmo.hits.is_empty() and planner.handles.value(3)==next_time,"drag crossed into a different node")
		planner._remove_node()
	check(feed.sequence==sequence,"a canceled drag sent a command")
	field.camera = old[0]
	field.focus = old[1]
	field.span = old[2]
	field.goal = old[3]
	field.pan = old[4]
	field.instant = old[5]
	field.refresh()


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
	check_surfaces(m)
	win.field.instant = true
	win.action("track","moon")
	check(win.field.focus=="earth" and win.field.goal>9e8 and m.reference=="earth","lunar orbit framing")
	win.action("track","moon")
	win.field.previous_view()
	win.field.instant = false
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
	check_gizmo()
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
	win.open_quick("SC-64")
	win.planner.request_window()
	if not await until(func(): return win.planner.window_id.is_empty() and not win.planner.plot.best(false).is_empty(),"quick scan"):
		return
	win.planner._choose(win.planner.plot.best(false))
	win.planner.preview_candidate.pressed.emit()
	if not await until(func(): return not win.planner.pending,"quick preview"):
		return
	check(win.planner.token!="" and win.planner.nodes.size()==2 and m.partner=="SC-24" and f.clock==0.,"quick preview "+win.planner.status.text)
	win.planner._restore()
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
	var initial: float = f.clock
	var step = win.steps
	step.choose(1,2)
	check(not step.validate(),"accepted a whole day past the end")
	step.to_end()
	check(step.duration()==86400.-initial and step.validate(),"remaining ephemeris")
	step.choose(1,1)
	check(step.duration()==3600.,"hour conversion")
	step.choose(1,0)
	step.begin()
	if not await until(func(): return step.state=="play","no step playback"):
		return
	check(step.samples.size()==121 and f.clock==initial+60. and m.paused(),"missing replay samples")
	step.toggle_playback()
	var sequence_after: int = f.sequence
	step.seek.value = 30.
	check(not step.running and absf(f.display_clock-initial-30.)<.001 and f.clock==initial+60.,"replay cursor affected simulation")
	step.show_time(30.25)
	check(f.display_relative("SC-01","SC-02").is_finite() and f.display_rows!=f.rows,"missing Hermite replay")
	step.stop()
	check(f.display_clock==f.clock and f.sequence==sequence_after and f.replay.is_empty() and step.samples.is_empty(),"skip changed clock or retained samples")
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
