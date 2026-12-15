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


func mouse(p: Vector2, pressed: bool, alt := false, shift := false):
	var e := InputEventMouseButton.new()
	e.position = p
	e.global_position = win.field.global_position+p
	e.pressed = pressed
	e.button_index = MOUSE_BUTTON_LEFT
	e.alt_pressed = alt
	e.shift_pressed = shift
	win.field._gui_input(e)


func map_motion(p: Vector2, alt: bool, drag := Vector2.ZERO, shift := false) -> void:
	var e := InputEventMouseMotion.new()
	e.position = p
	e.global_position = win.field.global_position+p
	e.alt_pressed = alt
	e.shift_pressed = shift
	e.relative = drag
	if not drag.is_zero_approx():
		e.button_mask = MOUSE_BUTTON_MASK_LEFT
	win.field._gui_input(e)


func set_alt(pressed: bool, shift := false) -> void:
	var e := InputEventKey.new()
	e.keycode = KEY_ALT
	e.pressed = pressed
	e.alt_pressed = pressed
	e.shift_pressed = shift
	win._input(e)


func map_click(p: Vector2, alt := false, shift := false) -> void:
	mouse(p,true,alt,shift)
	mouse(p,false,alt,shift)


func check_personal_model():
	var path := OS.get_environment("TEST_TRIAL_SHIP")
	var m = win.model
	var art = m.appearance
	var menu = win.menu
	var i: int = menu.ship_choices.find("personal:ferry")
	check(i>=0,"personal ship discovery")
	if i<0:
		return false
	menu.ship_picker.select(i+1)
	menu.ship_picker.item_selected.emit(i+1)
	win.enter("ferry")
	if not await until(func(): return m.feed.ready and m.hull_models["SC-01"].mesh is ArrayMesh and m.hull_models["SC-02"].mesh is ArrayMesh,"personal model loading"):
		return false
	# Mesh loading can finish before the server acknowledges the pilot role.
	if not await until(func(): return m.feed.frame.get("pilot")=="SC-01" and m.feed.frame.has("pilot_performance"),"personal pilot performance frame"):
		return false
	var pilot := "SC-01"
	var first = m.hull_models[pilot].mesh
	var twin = m.hull_models["SC-02"].mesh
	var template: Dictionary = m.feed.frame.pilot_performance.duplicate(true)
	check(template.ship_type=="personal:ferry" and first!=twin,"trial selected incorrect ship")
	var config := path.path_join("ship.json")
	var doc: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(config))
	var file := FileAccess.open(path.path_join("model.glb"),FileAccess.WRITE)
	file.store_buffer("glTF".to_ascii_buffer())
	file.close()
	if not await until(func(): return art.errors.has("ship/personal:ferry"),"incomplete GLB accepted"):
		return false
	check(m.hull_models[pilot].mesh==first and win.field.miniature.aft_mesh.mesh==first,"lost last good mesh")
	check(art.warning.is_empty(),"transient save should not raise a warning")
	if not await until(func(): return not art.warning.is_empty(),"no persistent model error"):
		return false
	file = FileAccess.open(path.path_join("model.glb"),FileAccess.WRITE)
	file.store_buffer(FileAccess.get_file_as_bytes(path.path_join("替换 模型.glb")))
	file.close()
	if not await until(func(): return m.hull_models[pilot].mesh==twin and win.field.miniature.aft_mesh.mesh==twin,"same-path GLB swap or deduplication"):
		return false
	check(art.warning.is_empty(),"stale model warning after recovery")
	doc.visual = {"model_path":"替换 模型.glb","scale":0.8,"offset_m":[1,0,0],"rotation_xyzw":[0,1,0,0]}
	doc.systems.drive.thrust_n = 10
	file = FileAccess.open(config,FileAccess.WRITE)
	file.store_string(JSON.stringify(doc))
	file.close()
	if not await until(func(): return m.hull_models[pilot].offset.x==1.,"visual section reload"):
		return false
	var near = win.field.near
	check(m.hull_models[pilot].basis.z.is_equal_approx(Vector3.FORWARD*.8),"visual rotation/scale")
	check(near.typed_count>0 and near.typed_pool[0].mesh==twin and win.field.miniature.aft_mesh.position.length()>0.,"paused view refresh")
	check(m.feed.info.ship_types["personal:ferry"].thrust_n==120000 and m.feed.frame.pilot_performance==template,"hot reload changed hardware")
	check(art.current.has("body/phobos") and art.current["body/phobos"].surface is TriangleMesh,"body triangle mesh")
	var rock = art.current["body/phobos"]
	# This Rail has no Phobos. Exercise a mesh and restore the sphere with
	# the very same body ID, including picks outside the mesh silhouette.
	var old = art.current["body/moon"]
	var radius: float = m.radius("moon")
	art.current["body/moon"] = rock
	near.present(m,Basis.IDENTITY,3.4*radius,Vector2.ZERO,"moon",1.)
	check(near.shapes.moon.mesh==rock.mesh and near.surface_at(near.size*.5)=="moon","irregular mesh not picked")
	check(near.surface_at(near.size*.5+Vector2.UP*near.size.y*.32)!="moon","mesh proxy blocked clear sky")
	art.current["body/moon"] = old
	near.present(m,Basis.IDENTITY,3.4*radius,Vector2.ZERO,"moon",1.)
	check(near.shapes.moon.mesh is SphereMesh and near.shapes.moon.material_override.get_shader_parameter("albedo_map")==old.albedo,"globe not restored")
	near.present(m,Basis.IDENTITY,radius,Vector2.ZERO,"moon",1.)
	check(near.shapes.moon.mesh is QuadMesh and near.shapes.moon.material_override.get_shader_parameter("mapped"),"near globe lost texture")
	check(art.rescan(),"appearance refresh unavailable")
	win.return_menu()
	menu.ship_picker.select(0)
	menu.ship_picker.item_selected.emit(0)
	await process_frame
	return true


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


func check_lane_drag() -> void:
	var p = win.planner
	var commands: int = win.feed.sequence
	win.set_layer("engage",true)
	await process_frame
	await process_frame
	var nodes: Array = win.lanes.items.filter(func(item): return item.editable)
	check(nodes.size()==1,"no editable timeline node")
	if not nodes.is_empty():
		var down := InputEventMouseButton.new()
		down.position = nodes[0].at
		down.pressed = true
		down.button_index = MOUSE_BUTTON_LEFT
		var initial: float = p.handles.value(3)
		win.lanes._gui_input(down)
		var motion := InputEventMouseMotion.new()
		motion.button_mask = MOUSE_BUTTON_MASK_LEFT
		motion.position = down.position+Vector2(12.,0.)
		win.lanes._gui_input(motion)
		check(p.handles.value(3)>initial,"timeline drag missed current draft")
		down.button_index = MOUSE_BUTTON_RIGHT
		win.lanes._gui_input(down)
		check(p.handles.value(3)==initial and p.handles.active_axis<0,"timeline cancel did not restore node")
	win.set_layer("engage",false)
	check(win.feed.sequence==commands and win.model.event_log.is_empty(),"timeline drag wrote live state")


func check_layers() -> void:
	var m = win.model
	var f = win.field
	var p = win.planner
	# Finish any prior animated focus before checking for camera discontinuities.
	f.span = f.goal
	f.refresh()
	var start := [f.focus,f.camera,f.span,f.goal,f.pan,m.pilot,m.partner,m.reference]
	var draft := [p.token,p.nodes.duplicate(true),m.review.nodes.duplicate(true)]
	var commands: int = win.feed.sequence
	for key in ["dock","sky","engage"]:
		win.layers[key].pressed.emit()
	await process_frame
	await process_frame
	check(p.visible and f.near.visible and win.lanes.visible and win.sky.is_visible_in_tree() and m.docking,"lost a panel")
	var panels := [win.header.get_parent(),win.footer.get_parent(),win.nav,win.side,p,win.roster,win.console.pro,win.console.terminal]
	var origin: Vector2 = f.near.screen_point(-f.camera.z)
	for reduced in [true,false]:
		win.reduced_transparency = reduced
		for panel in panels:
			check((panel.material==null)==reduced,"inconsistent panel transparency")
			if not reduced:
				check(panel.material.get_shader_parameter("chart")==f.near.viewport.get_texture(),
					"HUD must sample the map viewport directly")
				check(not panel.material.shader.code.contains("hint_screen_texture"),"flight HUD reads its own canvas")
				check(panel.get_theme_stylebox("panel").bg_color.a==1.,"translucent HUD base")
		check(f.panel_marks.visible!=reduced,"chart marker pass does not match the panel mode")
		var area := Rect2(Vector2.ZERO,f.size) if reduced else Rect2(-f.global_position,win.get_viewport_rect().size)
		check(f.near.render_rect.is_equal_approx(area),"map did not cover the correct area")
		check(f.near.screen_point(-f.camera.z).is_equal_approx(origin),"panel mode shifted the chart")
		check(f.near.project(-f.camera.z*f.near.DIST).distance_to(origin)<1.,"camera and marker disagree under panels")
	check(m.plot.anchor==m.reference and not m.plot.rotating and m.plot.primary=="earth","layer changed ordinary reference")
	win.action("reference","SC-99")
	check(p.token==draft[0] and p.nodes==draft[1] and m.plot.anchor=="SC-99","display reference discarded plan")
	win.action("reference",start[-1])
	await process_frame
	await process_frame
	var closest: Dictionary = f.near.geometry.profile.closest.duplicate()
	check(closest.get("branch")=="draft","no simultaneous approach on the active preview")
	var estimate = f.near.geometry.estimate
	check(f.near.geometry.envelope and estimate.corrected and estimate.burn_s>0.,"missing finite burn estimate "+estimate.caption)
	if f.near.geometry.envelope:
		win.engagement.jump_reach(30.)
		check(estimate.elapsed==30. and estimate.radius>0. and m.review.branch=="base","potential must use original baseline")
		var duration: float = estimate.duration
		var radius: float = estimate.radius
		var accel: float = estimate.accel
		var dv: float = estimate.remaining_dv
		p.hide()
		f.span = 120.
		f.refresh()
		check(estimate.radius==radius and estimate.duration==duration and estimate.accel==accel and estimate.remaining_dv==dv,"zoom or closing planner changed capability")
		p.show()
		f.span = start[2]
		win.timeline.current()
	if not closest.is_empty():
		win.engagement.nearest.pressed.emit()
		check(m.review.pinned==closest.time and m.review.branch=="draft","recentre failed to pin the closest draft time")
		win.timeline.current()
		var hits: Array = win.lanes.items.filter(func(item): return item.has("forecast") and item.forecast.has("distance"))
		check(not hits.is_empty(),"no approach on the timeline")
		if not hits.is_empty():
			var click := InputEventMouseButton.new()
			click.position = hits[0].at
			click.button_index = MOUSE_BUTTON_LEFT
			click.pressed = true
			win.lanes._gui_input(click)
			check(m.review.pinned==closest.time and m.review.branch=="draft","timeline did not pin the preview")
			win.timeline.current()
	win.engagement.set_plane(100.)
	win.engagement.switches.drops.pressed.emit()
	check(not m.plot.drops and f.near.geometry.drop_count==0 and m.plot.grid,"drop switch changed the plane")
	win.engagement.switches.drops.pressed.emit()
	check(m.plot.plane_offset==100. and m.plot.anchor==m.reference,"plane offset changed the reference object")
	var shifted: Dictionary = f.near.geometry.profile.closest
	check(shifted.get("time")==closest.get("time") and shifted.get("distance")==closest.get("distance"),
			"moving only the plane changed closest approach")
	win.engagement.toggle_geometry("proximity")
	check(not m.plot.proximity and m.plot.crossings,"distance colours and plane markers are coupled")
	win.engagement.toggle_geometry("crossings")
	check(not m.plot.crossings and m.plot.grid,"crossing toggle removed the reference grid")
	win.engagement.toggle_geometry("proximity")
	win.engagement.toggle_geometry("crossings")
	win.engagement.set_plane(0.)
	check(start==[f.focus,f.camera,f.span,f.goal,f.pan,m.pilot,m.partner,m.reference],"enabling layers moved the observer")
	win.engagement.toggle_axes()
	win.engagement.orient(0)
	f.instant = true
	f.span = f.goal
	f.refresh()
	var size_before: float = f.span
	win.engagement.orient(1)
	check(f.camera.x.is_equal_approx(m.plot.axes.y) and f.camera.z.is_equal_approx(m.plot.axes.z),"RTN top projection")
	win.engagement.orient(2)
	check(f.span==size_before and f.camera.z.is_equal_approx(m.plot.axes.x),"RTN side projection changed scale")
	win.engagement.toggle_axes()
	check(not m.plot.rotating and m.plot.anchor==m.reference,"fixed axes lost origin")
	win.engagement.toggle_axes()
	win.timeline.pin(90.,"left","draft")
	check(m.review.time()==90. and not m.review.sample_scene(m,"draft",90.).is_empty(),"draft time not shared")
	map_click(Vector2(36,158),true)
	check(m.review.pinned==90. and win.feed.sequence==commands,"sky edited a pinned preview")
	check(not win.lanes.items.is_empty() and m.event_log.is_empty(),"prediction changed live log")
	check(win.engagement.switches.sphere.disabled,"invented range without game data")
	win.timeline.current()
	win.feed.frame.engagement = {"body_id":m.pilot,"target_id":m.partner,"range_m":22.,"status":"ceasefire"}
	f.refresh()
	win.engagement.update()
	check(f.near.geometry.radius==22. and win.engagement.status.text.contains("停火"),"matching status or supplied sphere missing")
	win.engagement.toggle_geometry("sphere")
	check(not m.plot.sphere and m.plot.cone,"range toggle changed cone")
	win.feed.frame.erase("engagement")
	win.timeline.pin(90.,"left","draft")
	var event := {"time_s":.123,"kind":"hit","body_id":m.pilot,"bodies":[m.pilot],"hit_face":"port",
		"attitudes":{m.pilot:[0.,0.,0.,1.]},"positions_m":{m.pilot:[100.001,0.,0.],m.partner:[100.,0.,0.]}}
	for kind in ["shot","ceasefire","hit"]:
		var packet: Dictionary = event.duplicate(true)
		packet.kind = kind
		m.on_message({"type":"flight.event","event":packet})
	win.lanes.queue_redraw()
	await process_frame
	await process_frame
	var records: Array = win.lanes.items.filter(func(item): return not item.event.is_empty())
	check(records.size()==3,"authoritative event lanes")
	if not records.is_empty():
		var click := InputEventMouseButton.new()
		click.position = records[0].at
		click.button_index = MOUSE_BUTTON_LEFT
		click.pressed = true
		win.lanes._gui_input(click)
	check(m.review.event_frame.get("kind")=="hit" and not is_finite(m.review.time()),"event click did not replace preview")
	check(absf(m.review.event_position(m.pilot,m.partner).x-.001)<1.e-8 and m.attitude(m.pilot).has("q"),"event replay missing")
	check(not m.review.event_position("SC-99",m.partner).is_finite(),"filled missing event position")
	map_click(Vector2(36,158),true)
	check(not m.review.event_frame.is_empty() and win.feed.sequence==commands,"sky edited an event replay")
	win.timeline.current()
	m.event_log.clear()
	win.engagement.restore_view()
	win.clear_layers()
	check(start==[f.focus,f.camera,f.span,f.goal,f.pan,m.pilot,m.partner,m.reference],"restore after comparison changed roles or camera")
	check(p.visible and draft==[p.token,p.nodes,m.review.nodes] and not p.token.is_empty(),"lost current preview")
	check(win.feed.sequence==commands and m.review.event_frame.is_empty(),"layer operations sent commands")
	f.instant = false


func check_fleet_models() -> bool:
	var field = win.field
	var chart = field.near
	var m = win.model
	win.enter("stress")
	win.set_layer("engage",true)
	if not await until(func(): return m.feed.ready and m.feed.frame.get("pilot")=="SC-01","fleet free flight"):
		return false
	await process_frame
	var instant: bool = field.instant
	field.instant = true
	field.camera = Basis.IDENTITY
	field.fly(100.,"SC-01")
	var scale: float = chart.own.basis.z.length()
	check(chart.own.visible and m.ship_ids.size()==2000 and m.plot.valid,"missing initial fleet hull")
	for id in ["SC-37","SC-2000"]:
		field.fly(100.,id)
		check(chart.used>0 and chart.pool[0].visible and is_equal_approx(chart.pool[0].basis.z.length(),scale),"ship type changed size "+id)
		check(chart.local_extent(id)==chart.local_extent("SC-01"),"same ship type framed differently "+id)
	field.fly(100.,"SC-01")
	win.set_layer("engage",false)
	win.timeline.pin(m.feed.clock,"left","base")
	win.set_layer("engage",true)
	check(chart.own.visible and field.miniature.visible and is_finite(m.review.pinned),"pin at current epoch hid hulls")
	win.timeline.pin(m.feed.clock+120.,"left","base")
	check(not chart.own.visible and not field.miniature.visible and not chart.labels.has("SC-01"),"future pin leaked live pose")
	win.timeline.current()
	check(chart.own.visible and field.miniature.visible,"live hull not restored")
	field.camera = preload("res://flight/geometry.gd").look(Vector3(.5,1.,0.),Vector3.BACK,Vector3.RIGHT)
	field.fly(10.9,"SC-02")
	check(chart.target.position.length()>m.hull_radii["SC-02"]*chart.unit_scale,"camera inside focused hull")
	check(chart.own.visible and chart.labels.has("SC-01"),"nearby ship culled despite large angular size")
	field.instant = instant
	win.return_menu()
	await process_frame
	return true


func check_roll() -> bool:
	var m = win.model
	var field = win.field
	var ring = win.sky.roll
	var before: Basis = m.basis_for(m.pilot,"goal")
	var camera: Basis = field.camera
	var sequence: int = m.feed.sequence
	var pose: Basis = m.body()
	field.camera = before
	field.refresh()
	await process_frame
	await process_frame
	var center: Vector2 = ring.center
	check(center.is_equal_approx(field.size*.5) and not ring.hit(center),"roll dial displaced or blocked centre")
	var start: Vector2 = center+Vector2.RIGHT*ring.RADIUS
	var end: Vector2 = center+Vector2.DOWN*ring.RADIUS
	map_click(start)
	await process_frame
	mouse(start,true)
	map_motion(end,false,end-start)
	check(field.grabbed=="roll" and is_equal_approx(ring.delta,PI*.5) and m.feed.sequence==sequence,"roll did not preview locally")
	var escape := InputEventKey.new()
	escape.keycode = KEY_ESCAPE
	escape.pressed = true
	win._input(escape)
	mouse(end,false)
	check(m.sky_open and ring.drag.is_empty() and m.feed.sequence==sequence,"Esc committed a roll or closed sky")
	await process_frame
	mouse(start,true)
	root.focus_exited.emit()
	mouse(end,false)
	check(ring.drag.is_empty() and m.feed.sequence==sequence,"focus loss committed roll")
	await process_frame
	mouse(start,true)
	map_motion(end,false,end-start)
	mouse(end,false)
	check(m.feed.sequence==sequence+1 and field.camera==before,"roll drag moved camera or sent extra commands")
	if not await until(func(): return m.pending_point=="" and m.attitude(m.pilot).get("sequence")==m.point_sequence,"roll ack"):
		return false
	var goal: Basis = m.basis_for(m.pilot,"goal")
	check(goal.z.is_equal_approx(before.z) and goal.y.is_equal_approx(before.x),"roll changed target direction or had wrong sign")
	check(m.body().is_equal_approx(pose) and m.attitude(m.pilot).get("tracking",{}).get("id")=="SC-64","roll moved paused hull or ended tracking")
	field.camera = before*Basis(Vector3.UP,PI)
	field.refresh()
	await process_frame
	await process_frame
	check(Rect2(Vector2.ZERO,field.size).grow(-ring.RADIUS).has_point(ring.center),"offscreen target has no reachable roll dial")
	start = ring.center+Vector2.RIGHT*ring.RADIUS
	end = ring.center+Vector2.UP*ring.RADIUS
	mouse(start,true)
	map_motion(end,false,end-start)
	check(field.grabbed=="roll" and is_equal_approx(ring.delta,-PI*.5),"offscreen target could not roll")
	var cancel := InputEventMouseButton.new()
	cancel.button_index = MOUSE_BUTTON_RIGHT
	cancel.pressed = true
	field._gui_input(cancel)
	mouse(end,false)
	check(ring.drag.is_empty() and m.feed.sequence==sequence+1,"right click sent a roll")
	await process_frame
	win.timeline.pin(m.feed.clock+30.,"left","base")
	check(not ring.begin(m,ring.center+Vector2.RIGHT*ring.RADIUS),"preview accepted roll")
	win.timeline.current()
	field.camera = camera
	field.refresh()
	return true


func check_sky() -> bool:
	var m = win.model
	var field = win.field
	var sky = win.sky
	var f = win.feed
	var chart = field.near
	await process_frame
	await process_frame
	var before := [field.size,field.focus,field.camera,field.span,field.goal,field.pan]
	win.set_layer("sky",true)
	await process_frame
	await process_frame
	check(sky.get_parent()==field and sky.mouse_filter==Control.MOUSE_FILTER_IGNORE and sky.size==field.size,"sky is not a transparent map overlay")
	check(not win.side.visible and before==[field.size,field.focus,field.camera,field.span,field.goal,field.pan],"sky moved or resized the map")
	field.instant = true
	field.fly(m.radius("earth")*3.4,"earth")
	field.pan = Vector2(60.,0.)
	field.snap(Vector3.BACK)
	await process_frame
	check(sky.snap_at(field.size*.5).get("kind")=="axis","missing orbit normal direction")
	var blank := Vector2(75,113)
	var commands: int = f.sequence
	var angle: Basis = field.camera
	var delta := Vector2(21.,9.)
	set_alt(true)
	mouse(blank,true,true)
	map_motion(blank+delta,true,delta)
	mouse(blank+delta,false,true)
	set_alt(false)
	check(angle!=field.camera and f.sequence==commands,"Alt drag did not rotate the map or sent a direction")
	var ray: Vector3 = sky.sky_ray(blank)
	check(chart.screen_point(ray).distance_to(blank)<.001 and sky.sky_point(ray).distance_to(blank)<.001,"sky and main lens disagree")
	check(sky.snap_at(blank).is_empty(),"blank sky snapped to a distant target")
	set_alt(true)
	map_click(blank,true)
	map_click(blank,true,true)
	set_alt(false)
	check(f.sequence==commands,"Alt click without a snap sent a command")
	var pose: Basis = m.body()
	map_click(blank)
	check(f.sequence==commands+1 and m.pending_direction.is_equal_approx(ray),"free click did not use the displayed ray")
	if not await until(func(): return m.pending_point=="" and not m.event_log.is_empty(),"point ack"):
		return false
	check(pose.is_equal_approx(m.body()),"paused rotation")

	# Centre a real, isolated ship, then pan. The clicked map label and the
	# direction from the pilot to that ship are generally different rays.
	var target := "SC-64"
	var radial: Vector3 = f.display_relative(target,"earth").normalized()
	field.camera = preload("res://flight/geometry.gd").look(radial,Vector3.BACK,Vector3.UP)
	field.focus_on(target)
	field.pan = Vector2(60.,25.)
	field.refresh()
	await process_frame
	await process_frame
	if not chart.labels.has(target):
		check(false,"missing sky snap test ship")
		return true
	var pixel: Vector2 = chart.labels[target].pos
	var near_target := pixel+Vector2(4.,2.)
	var expected: Vector3 = f.display_relative(target,m.pilot).normalized()
	commands = f.sequence
	map_click(pixel)
	check(m.selected==target and f.sequence==commands,"ordinary click on a ship sent a direction")
	win.action("select","SC-58")
	map_motion(near_target,false)
	set_alt(true)
	check(sky.snapped.get("id")==target,"Alt press needed extra mouse motion")
	mouse(near_target,true,true)
	root.focus_exited.emit()
	mouse(near_target,false,true)
	check(sky.snapped.is_empty() and f.sequence==commands,"lost focus retained a snap or sent a command")
	map_motion(near_target,true)
	var snap: Dictionary = sky.snapped
	check(snap.get("kind")=="body" and snap.get("id")==target and snap.direction.is_equal_approx(expected),"Alt hover missed the visible ship")
	set_alt(false)
	check(sky.snapped.is_empty() and f.sequence==commands,"Alt release retained a snap or sent a command")
	set_alt(true,true)
	check(sky.continuous and sky.snapped.get("id")==target,"Shift then Alt did not preview tracking")
	map_click(near_target,true,true)
	set_alt(false)
	check(f.sequence==commands+1 and not is_finite(m.review.time()),"tracking click opened time preview or sent multiple commands")
	if not await until(func(): return m.pending_point=="" and m.attitude(m.pilot).has("tracking"),"tracking ack"):
		return false
	check(m.attitude(m.pilot).tracking=={"kind":"body","id":target} and sky.tracking_name()==m.label(target),"tracking lost the clicked ship on key release")
	check(m.body().is_equal_approx(pose) and m.selected=="SC-58","tracking changed paused pose or selection")
	win.set_layer("sky",false)
	check(sky.tracking_name()==m.label(target) and f.sequence==commands+1,"closing sky canceled tracking")
	win.set_layer("sky",true)
	if not await check_roll():
		return false
	commands = f.sequence
	map_motion(near_target,true)
	var shift := InputEventKey.new()
	shift.keycode = KEY_SHIFT
	shift.alt_pressed = true
	shift.pressed = true
	win._input(shift)
	check(sky.continuous and not is_finite(m.review.time()),"Alt then Shift did not preview tracking")
	shift.pressed = false
	win._input(shift)
	check(sky.alt and not sky.continuous and f.sequence==commands,"Shift release sent a command")
	commands = f.sequence
	set_alt(true)
	map_click(near_target,true)
	set_alt(false)
	check(f.sequence==commands+1 and m.selected=="SC-58" and m.pending_direction.is_equal_approx(expected),"Alt click selected a ship or aimed along the camera ray")
	field.camera = before[2]
	field.pan = before[5]
	field.refresh()
	return await until(func(): return m.pending_point=="" and sky.tracking_name()=="","Alt did not replace tracking")


func check_view_and_hover() -> void:
	var m = win.model
	var field = win.field
	var f = m.feed
	var original := [field.focus,field.camera,field.pan,field.span,field.goal]
	var seq: int = f.sequence
	win.set_layer("engage",true)
	check(m.plot.valid and not m.plot.rotating and m.plot.anchor==m.reference and m.reference=="earth","empty engagement hijacked reference")
	check(m.analysis_ship()=="" and not field.near.geometry.envelope and win.engagement.views[0].disabled==false,"empty view required a ship")
	win.action("select","SC-37")
	await process_frame
	await process_frame
	var estimate = field.near.geometry.estimate
	check(m.pilot=="" and m.partner=="" and field.near.geometry.envelope and estimate.ship_id=="SC-37","single ship needs no pilot, pair or plan: "+estimate.caption)
	check(estimate.accel>0. and estimate.remaining_dv>0. and estimate.radius>0. and estimate.elapsed==120.,"missing hardware limits")
	var before: float = estimate.radius
	win.engagement.set_horizon(60.)
	check(estimate.radius>0. and estimate.radius<before*.3,"acceleration ignored elapsed time")
	win.engagement.set_horizon(120.)
	var at := Vector2.INF
	for part in field.near.pick_paths:
		if part.id!="SC-37":
			continue
		for pos in part.display:
			var p: Vector2 = field.near.track_anchor(pos)
			if field.get_rect_local().grow(-30.).has_point(p) and field.objects_at(p).is_empty():
				at = p
				break
	if at.is_finite():
		map_motion(at,false)
		check(not is_finite(m.review.hover),"ordinary hover entered preview")
		mouse(at,true)
		check(field.grabbed!="time","ordinary click intercepted by a path")
		field.cancel_pointer()
		map_motion(at,false)
		field.preview_modifier(true)
		check(is_finite(m.review.hover),"stationary Shift missed a path")
		var up := InputEventKey.new()
		up.keycode = KEY_SHIFT
		win._input(up)
		check(not is_finite(m.review.time()),"Shift release retained temporary preview")
		var motion := InputEventMouseMotion.new()
		motion.position = at
		motion.shift_pressed = true
		field._gui_input(motion)
		check(is_finite(m.review.hover),"Shift hover did not sample the path")
		for down in [true,false]:
			var click := InputEventMouseButton.new()
			click.position = at
			click.button_index = MOUSE_BUTTON_LEFT
			click.pressed = down
			click.shift_pressed = true
			field._gui_input(click)
		var pinned: float = m.review.pinned
		win._input(up)
		check(is_finite(pinned) and m.review.time()==pinned,"Shift release lost a pinned preview")
		win.timeline.pin(30.,"right","base")
		field._gui_input(motion)
		win._input(up)
		check(m.review.pinned==30. and m.review.time()==30. and m.review.side=="right","hover failed to restore the previous pin")
		win.timeline.current()
	else:
		check(false,"missing visible forecast for modifier test")
	win.action("reference","")
	check(m.plot.active() and m.plot.valid and m.plot.anchor=="" and field.near.pick_paths.size()>0,"inertial reference lost the map")
	win.action("reference","L1/earth/moon")
	check(m.plot.valid and m.plot.anchor==m.reference and field.near.pick_paths.size()>0,"virtual reference lost the map")
	win.action("reference","SC-37")
	check(m.plot.valid and field.near.geometry.envelope and estimate.center.is_equal_approx(field.near.plot_origin),"self-reference lost potential "+estimate.caption)
	win.action("reference","SC-64")
	check(m.plot.anchor=="SC-64" and not m.plot.rotating and m.selected=="SC-37","reference setter changed selection or axes")
	check(original==[field.focus,field.camera,field.pan,field.span,field.goal],"reference changed camera")
	win.engagement.frame_section()
	var offset: Vector3 = field.near.focus_offset
	win.action("reference","earth")
	check(field.near.focus_offset==offset and field.focus==original[0],"changing reference shifted a framed section")
	win.action("reference","SC-64")
	win.engagement.restore_view()
	win.engagement.orient(2)
	win.action("focus","SC-58")
	win.action("select","")
	var manual := [field.focus,field.camera,field.pan,field.span,field.goal]
	check(m.analysis_ship()=="SC-58" and estimate.ship_id=="SC-58","focus-only ship missing")
	win.engagement.frame_section()
	check(m.analysis_ship()=="SC-58" and estimate.ship_id=="SC-58" and field.near.geometry.envelope,"framing a focused ship switched subjects")
	field.previous_view()
	win.set_layer("engage",false)
	check(m.reference=="SC-64" and manual==[field.focus,field.camera,field.pan,field.span,field.goal],"closing layer restored stale focus")
	check(seq==f.sequence and m.pilot=="" and m.partner=="","view actions sent commands")
	win.action("reference","earth")
	field.home()


func check_display_origins() -> void:
	var m = win.model
	var feed = win.feed
	var f = win.field
	var old := [f.focus,f.camera,f.pan,f.span,f.goal]
	var seq: int = feed.sequence
	win.action("basis","SC-64")
	check(m.reference=="SC-64" and not m.engagement and not m.plot.active() and not win.side.visible,"reference enabled engagement")
	check(not win.roster.verbs("SC-64").any(func(v): return v[1]=="basis"),"hidden combat menu still takes the camera")
	check(old==[f.focus,f.camera,f.pan,f.span,f.goal],"reference reframed the map")
	check(feed.lagrange.systems.has("earth/moon") and feed.lagrange.systems.has("sun/earth"),"missing physical system")
	check(win.period_button.is_visible_in_tree(),"no in-flight period control")
	win.period_button.pressed.emit()
	check(is_instance_valid(win.timeline.forecast_panel),"period button failed")
	win.timeline.dismiss_forecast()
	await process_frame
	win.reduced_transparency = true
	win.reduced_transparency = false
	win.show_points("earth/moon")
	var ids: Array = feed.lagrange.visible_ids()
	check(ids.size()==5 and not feed.slots.has("L1/earth/moon"),"L points polluted physical state")
	if ids.size()!=5:
		return
	f.frame_system()
	await process_frame
	await process_frame
	var r: Vector3 = feed.relative("moon","earth")
	for i in 5:
		var p: Vector3 = feed.relative(ids[i],"earth")
		check(f.near.labels.has(ids[i]) and f.near.labels[ids[i]].get("lagrange")==i+1,"missing L marker "+ids[i])
		if f.near.labels.has(ids[i]):
			check(f.objects_at(f.near.labels[ids[i]].pos).has(ids[i]),"L point not pickable")
		if i>=3:
			check(absf(p.length()-r.length())<200. and absf(p.distance_to(r)-r.length())<200.,"triangular point is not equilateral")
		else:
			var x := p.dot(r)/r.length_squared()
			check((i==0 and x>.8 and x<1.) or (i==1 and x>1.) or (i==2 and x<0.),"wrong collinear point order")
	var id: String = ids[0]
	win.action("select",id)
	win.action("focus",id)
	win.action("reference",id)
	await process_frame
	check(f.near.labels.has(id) and f.near.labels[id].pos.distance_to(f.size*.5)<1.,"L1 focus not centred")
	check(m.reference==id and not m.engagement and m.pilot=="" and feed.sequence==seq,"virtual reference issued a physical command")
	check(win.roster.verbs(id).size()==2 and feed.relative(id,id)==Vector3.ZERO,"unexpected L point controls or position")
	win.action("select","SC-37")
	f.refresh()
	if feed.tracks.has("moon"):
		check(f.near.pick_paths.any(func(p): return p.id=="SC-37"),"no integrated ship path about L1")
		win.timeline.pin(100.,"left","base")
		var scene: Dictionary = m.review.sample_scene(m,"base",100.)
		check(scene.has("moon") and scene.has("earth") and scene.moon.p.length()<r.length()*.21,"virtual reference did not move with time")
		win.timeline.current()
	win.action("select","")
	win.action("reference","earth")
	win.show_points("")
	f.previous_view()
	f.previous_view()


func check_menu() -> void:
	var menu = win.menu
	var items: Dictionary = menu.config.items
	check(items.Brand.text=="轨道实验室" and items.Card.get_index()==0 and not items.Card.material,"personal menu layout")
	check(menu.scenes.front().id=="practice2" and menu.options.front().text.contains("月球 · 自定义"),"personal scene labels and order")
	check(menu.lookup("many").id=="many" and not menu.scenes.any(func(s): return s.id=="many"),"menu changed the session catalogue")
	if not items.has("Jump"):
		check(false,"missing custom action")
		return
	items.Jump.pressed.emit()
	check(menu.scenes[menu.index].id=="solar" and not win.feed.socket,"selection launched a session")
	var key := InputEventKey.new()
	key.keycode = KEY_SPACE
	key.pressed = true
	win._input(key)
	check(menu.index==2 and not win.feed.socket,"custom key was ignored")
	var old = menu.config
	for bad in ["{", "[]", '{"schema":"wrong"}', {"nodes":{"Missing":{"type":"script"}}},
			{"nodes":{"Body":{"parent":"Browser"}}}, {"background":{"orbits":9999}},
			{"palette":{"sky":"bad"}}, {"keys":{"Enter":"bad_action"}},
			{"nodes":{"Quit":{"action":"bad"}}}, {"nodes":{"Heading":{"size":-1}}},
			{"background":{"image":"../outside.png"}}, {"nodes":{"Logo":{"image":"missing.png"}}}]:
		var raw: String = bad if bad is String else JSON.stringify(bad.merged({"schema":"the_orbit_game.flight-menu.v1"}))
		check(menu.apply_json(raw)!="" and menu.config==old,"bad config replaced menu")
	items.Customize.pressed.emit()
	var editor = menu.editor
	check(editor.visible and not editor.save.disabled,"editor unavailable")
	editor.expand_document()
	check(editor.source.text.contains("SceneItem") and editor.source.text.contains("Jump"),"lost controls in export")
	editor.fields.Brand.text = "任务选择"
	editor.fields.Brand.text_changed.emit("任务选择")
	editor.preview()
	check(not editor.visible and menu.config.items.Brand.text=="任务选择","preview failed "+editor.message.text)
	menu.reload_menu()
	check(menu.config.items.Brand.text=="轨道实验室","preview changed the disk file")
	menu.customize()
	editor.example()
	editor.load_text(editor.source.text.replace("the_orbit_game.flight-menu.v1","cde2.flight-menu.v1"))
	editor.fields.swap.button_pressed = false
	editor.fields.swap.button_pressed = true
	editor.store_config()
	check(not editor.visible and menu.config.items.has("Guide"),"save failed "+editor.message.text)
	menu.reload_menu()
	check(menu.config.items.has("Guide") and menu.config.items.Card.get_index()==0,"saved config did not reload")
	check(JSON.parse_string(menu.Config.read(menu.custom_path)).schema=="the_orbit_game.flight-menu.v1","old menu schema on save")
	var icon := Image.create(10,10,false,Image.FORMAT_RGBA8)
	icon.fill(Color.CYAN)
	check(icon.save_png(menu.custom_path.get_base_dir().path_join("徽标 01.png"))==OK,"personal image setup")
	var custom := {"schema":"the_orbit_game.flight-menu.v1","background":{"image":"徽标 01.png"},
		"nodes":{"Logo":{"image":"徽标 01.png"},"Live":{"parent":"Footer"},"Heading":{"visible":false},
			"Floating":{"parent":"Canvas","type":"button","action":"help","text":"帮助","rect":[.7,.8,.95,.9]},
			"Canvas":{"type":"canvas","parent":"Layout"}}}
	check(menu.apply_json(JSON.stringify(custom)).is_empty() and menu.art.backdrop_image!=null,"personal artwork")
	check(menu.config.items.Floating.get_anchor(SIDE_RIGHT)>.94,"free layout anchors lost")
	check(not menu.config.items.Heading.visible and menu.config.items.Live.get_parent()==menu.config.items.Footer,"layout overrides")
	var disk := FileAccess.open(menu.custom_path,FileAccess.WRITE)
	disk.store_string("{")
	disk.close()
	menu.reload_menu()
	check(menu.art.backdrop_image!=null and menu.result.text.contains("未应用"),"broken reload replaced valid config")
	menu.customize()
	editor.load_text(menu.builtin())
	editor.store_config()
	menu.reload_menu()
	menu.customize()
	editor.fields.Heading.text = "重开测试"
	editor.fields.Heading.text_changed.emit("重开测试")
	disk = FileAccess.open(menu.custom_path,FileAccess.WRITE)
	disk.store_string(menu.builtin()+"\n")
	disk.close()
	editor.store_config()
	check(editor.visible and editor.message.text.contains("变动"),"external menu changes overwritten")
	editor.hide()
	key.keycode = KEY_F5
	win._input(key)
	await process_frame
	await process_frame
	check(win.get_window().title=="The Orbit Game","wrong flight window title")
	check(menu.config.items.Brand.text=="The Orbit Game","wrong default game title")
	check(menu.config.items.Brand.size.x>=menu.config.items.Brand.get_minimum_size().x,"game title clipped")
	check(menu.scenes.size()==menu.catalog.size() and menu.config.items.Browser.get_index()==0,"default menu restore")
	check(menu.config.bindings.get(KEY_KP_ENTER)=="start" and menu.config.bindings.get(KEY_DOWN)=="next","lost default controls")
	menu.choose(0)
	check(menu.start.visible and not menu.trial.visible,"wrong actions on standard scenario")
	menu.activate("launch:practice2")
	check(not menu.visible and not win.model.live and not win.feed.socket,"tutorial shortcut misrouted")
	win.return_menu()


func test():
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	await check_menu()
	var m = win.model
	var f = m.feed
	var seen := {}
	win.enter("ferry")
	if not await until(func(): return f.ready and f.frame.has("pilot_performance"),"ship type performance frame"):
		return
	var reader = preload("res://flight/ship_feedback.gd").new(f)
	var replies := []
	reader.received.connect(func(state, changes): replies.append([state,changes]))
	check(not reader.request("SC-02").is_empty(),"optional feedback command unavailable")
	if not await until(func(): return replies.size()==1,"component snapshot"):
		return
	var parts: Dictionary = replies[0][0].parts
	check(parts["tank.aft"].status=="unknown" and parts["tank.aft"].integrity==null,"missing component state was invented")
	reader.request("SC-02")
	if not await until(func(): return replies.size()==2,"component delta"):
		return
	check(replies[1][0].mode=="delta" and replies[1][1].is_empty(),"unchanged feedback should be empty")
	reader.request("SC-01")
	if not await until(func(): return replies.size()==3,"switch component reader"):
		return
	check(replies[2][0].parts.has("tank.main") and not replies[2][0].parts.has("tank.aft"),"component states crossed ships")
	# A test-only producer exercises nonempty events and atomic gap handling.
	var baseline: Dictionary = replies[2][0]
	var event := {"sequence":1,"frame":baseline,"condition":{"part_id":"hull","status":"damaged","integrity":0.6}}
	var patch: Dictionary = baseline.merged({"mode":"delta","after":0,"sequence":1,"changes":[event]},true)
	patch.erase("parts")
	var gap: Dictionary = patch.merged({"sequence":3,"changes":[event,event.merged({"sequence":3},true)]},true)
	check(not reader._apply(gap) and reader._baseline.sequence==0,"partial component changes escaped")
	check(reader._apply(patch) and reader._baseline.parts.hull.integrity==0.6,"component change not applied")
	check(not reader._apply(patch) and baseline.parts.hull.status=="unknown","duplicate component event or mutated snapshot")
	reader.clear()
	win.set_layer("performance",true)
	await process_frame
	var perf = win.performance_box
	check(perf.visible and perf.rows.turn.text=="6.14 s" and perf.rows.tanks.text.contains("主舱"),"single tank readout")
	if not await until(func(): return m.hull_models.size()==2 and m.hull_models["SC-01"].mesh is ArrayMesh and m.hull_models["SC-02"].mesh is ArrayMesh,"installed ship GLBs"):
		return
	check(m.hull_models["SC-01"].mesh.get_surface_count()>=2,"missing GLB materials")
	check(win.field.miniature.aft_mesh and win.field.miniature.aft_mesh.mesh==m.hull_models["SC-01"].mesh,"tail view mesh")
	var near = win.field.near
	near.place_model("SC-01",Vector3.ZERO)
	var ship = near.typed_pool[near.typed_count-1]
	check(ship.mesh==m.hull_models["SC-01"].mesh and absf(ship.position.length()-near.unit_scale)<.0001,"mesh COM offset")
	win.action("pilot","SC-02")
	if not await until(func(): return perf.rows.turn.text=="7.77 s","twin tank readout"):
		return
	check(perf.rows.tanks.text.contains("前舱") and perf.rows.tanks.text.contains("后舱"),"tank balances")
	var delta_frame: Dictionary = f._merge_metadata({"com_updates":[{"com_body_m":[0.,0.,2.],"slots":[f.slots["SC-02"]]}]})
	check(delta_frame.centers["SC-02"][2]==2. and f.frame.attitudes["SC-02"].com_body_m[2]==1.,"sparse COM sample changed history")
	win.return_menu()
	await process_frame
	win.enter("laser")
	if not await until(func(): return f.ready and f.frame.get("pilot")=="SC-01" and m.hull_models.size()==2,"laser range"):
		return
	var aim: Dictionary = f.info.scene.combat.ships["SC-01"].default_target
	check(aim.body_id=="SC-02" and aim.part_id=="hull" and m.partner=="","attack and flight targets mixed")
	check(m.hull_models["SC-01"].mesh is PrismMesh and m.hull_models["SC-02"].mesh is BoxMesh,"laser range models")
	var target_type: String = f.bodies[aim.body_id].tags.ship_type
	var stats: Dictionary = f.info.ship_types[target_type].combat
	var emitter: Dictionary = f.info.ship_types[target_type].extensions["orbit.turret_lasers"]
	check(stats.parts[aim.part_id].max_hp==120 and not stats.has("laser"),"missing ship combat stats")
	check(emitter.version==1 and emitter.half_distance_m==1000 and emitter.turrets["part.turret"].enabled
			and emitter.turrets["part.turret"].strength==16,"missing turret binding")
	replies.clear()
	reader.request(aim.body_id)
	if not await until(func(): return replies.size()==1,"initial range health"):
		return
	check(replies[0][0].parts[aim.part_id].integrity==1.,"target did not start at full HP")
	check(replies[0][0].parts["part.turret"].integrity==1.,"turret did not start at full HP")
	win.return_menu()
	await process_frame
	if not await check_personal_model():
		return
	if not await check_fleet_models():
		return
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
	if not await until(func(): return f.tracks.size()==110,"integrated tracks"):
		return
	await check_display_origins()
	await check_view_and_hover()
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
	check(m.primary(m.pilot)=="earth" and m.pilot=="SC-37" and m.partner=="SC-24" and win.field.focus=="SC-37","independent roles")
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
	win.open_plan()
	check_gizmo()
	await check_lane_drag()
	win.planner.request_preview()
	if not await until(func(): return not win.planner.pending,"preview timeout"):
		return
	check(win.planner.token!="" and m.review.draft.has("SC-37") and m.review.nodes.size()==1,"preview "+win.planner.status.text)
	if not m.review.nodes.is_empty():
		check(win.planner.nodes[0].kind=="impulse" and m.review.nodes[0].kind=="burn","impulsive handle must schedule a burn")
		check(win.planner.burn_mode=="auto" and m.review.ideal.has("SC-37"),"missing ideal trajectory")
		check(win.planner.handle_branch()=="ideal","handle left the ideal trajectory")
		check(m.review.groups.any(func(g): return g.branch=="ideal"),"missing ideal overlay")
		var ref_time: float = win.planner.node_times[win.planner.nodes[0].id]
		win.timeline.pin(ref_time,"left","ideal")
		var before_ideal = m.review.relative(m,"SC-37","SC-64","ideal")
		win.timeline.pin(ref_time,"right","ideal")
		var after_ideal = m.review.relative(m,"SC-37","SC-64","ideal")
		check(before_ideal.has("v") and after_ideal.has("v") and before_ideal.v.distance_to(after_ideal.v)>.99,"ideal impulse edges")
		win.timeline.pin(m.review.nodes[0].time_s,"left","draft")
		var left = m.review.relative(m,"SC-37","SC-64","draft")
		win.timeline.pin(m.review.nodes[0].time_s,"right","draft")
		var right = m.review.relative(m,"SC-37","SC-64","draft")
		check(left.has("v") and right.has("v") and left.v.distance_to(right.v)<.00001,"powered trajectory jumped")
		win.planner.ask_confirm()
		check(win.planner.confirmation.text.contains("自动拟合") and win.planner.confirmation.text.contains(String.num(120000.)+" N"),"burn details "+win.planner.confirmation.text)
		win.planner.dialog.hide()
	win.timeline.current()
	await check_layers()
	win.open_quick("SC-64")
	win.planner.request_window()
	if not await until(func(): return win.planner.window_id.is_empty() and not win.planner.plot.best(false).is_empty(),"quick scan"):
		return
	var advice: Dictionary = win.planner.plot.recommendation
	check(not advice.is_empty() and advice==win.planner.selected_cell and not win.planner.route_button.disabled,
		"no recommendation for a completed transfer window")
	check(win.planner.route_summary.text.contains("预计剩余") and not win.planner.pending and win.planner.token=="",
		"recommendation issued an unrequested preview")
	win.planner._choose(win.planner.plot.best(false))
	check(not win.planner.selected_cell.constraint.has("reserve_kg"),"manual window cell inherited recommended reserve")
	win.planner.preview_candidate.pressed.emit()
	if not await until(func(): return not win.planner.pending,"quick preview"):
		return
	check(win.planner.token!="" and win.planner.nodes.size()==2 and m.partner=="SC-24" and f.clock==0.,"quick preview "+win.planner.status.text)
	check(win.planner.last_review.get("periapsis_altitude_m",-1.)>0. and win.planner.status.text.contains("近心点高度"),"missing reviewed altitude")
	if not win.planner.burn_fit.is_empty():
		win.planner.node_selector.item_selected.emit(1)
		check(win.planner.status.text.contains("N02") and win.planner.handle_branch()=="ideal","second burn timing")
	win.planner._restore()
	win.planner.hide()
	win.open_quick("SC-58")
	win.planner.request_window()
	if not await until(func(): return win.planner.window_id.is_empty() and not win.planner.plot.best(false).is_empty(),"ground clearance scan"):
		return
	var unsafe: Dictionary = win.planner.plot.cells[0][0]
	win.planner._choose(unsafe)
	check(unsafe.status=="surface" and win.planner.preview_candidate.disabled and win.planner.adopt_button.disabled,"subsurface transfer selectable")
	for earliest in [true,false]:
		var safe: Dictionary = win.planner.plot.best(earliest)
		check(safe.periapsis_altitude_m>5. and safe!=unsafe,"unsafe transfer ranked first")
	var first: Dictionary = win.planner.plot.best(true)
	win.planner._choose(first)
	win.planner.preview_candidate.pressed.emit()
	if not await until(func(): return not win.planner.pending,"low powered transfer"):
		return
	check(win.planner.token=="" and win.planner.last_review.get("surface_clearance_m",INF)<0.,"unsafe powered orbit reached confirmation")
	win.planner._reopen_window()
	check(first.status=="surface_review" and win.planner.selected_cell.is_empty() and win.planner.plot.best(true)!=first,"unsafe powered orbit reselected")
	win.planner._restore()
	win.planner.hide()
	var pose: Basis = m.body()
	if not await check_sky():
		return
	win.pause_flight()
	if not await until(func(): return f.clock>.12,"clock"):
		return
	check(not m.body().is_equal_approx(pose),"no rotation")
	win.pause_flight()
	if not await until(func(): return m.paused(),"pause"):
		return
	win.clear_layers()
	win.action("pilot","SC-01")
	win.action("target","SC-02")
	win.set_layer("dock",true)
	win.field.instant = true
	win.field.go_to("pair")
	if not await until(func(): return f.frame.proximity.get("compatible",false),"A1 ports"):
		return
	win.timeline.update_dock()
	var chart = win.field.near
	var nose: Vector3 = chart.own.to_global(Vector3.FORWARD*5.5)
	var other: Vector3 = chart.target.to_global(Vector3.FORWARD*5.5)
	check(abs(nose.distance_to(other)/chart.unit_scale-.4)<.001,"displayed interface gap")
	check(win.timeline.compatible and win.timeline.corrections.size()==3,"docking tools")
	win.set_layer("sky",true)
	var axis: Array = f.frame.proximity.align_direction
	var align := Vector3(axis[0],axis[1],axis[2]).normalized()
	win.field.camera = preload("res://flight/geometry.gd").look(-align,Vector3.UP,Vector3.RIGHT)
	win.field.pan = Vector2(80.,0.)
	win.field.refresh()
	await process_frame
	var center: Vector2 = win.field.size*.5
	check(win.sky.snap_at(center).get("kind")=="align","compatible port direction did not snap")
	old_sequence = f.sequence
	map_click(center,true)
	check(f.sequence==old_sequence+1 and m.pending_direction.is_equal_approx(align),"docking alignment click missed")
	if not await until(func(): return m.pending_point=="","port alignment ack"):
		return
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
	win.set_layer("dock",true)
	win.field.instant = true
	win.field.go_to("pair")
	if not await until(func(): return f.frame.proximity.get("compatible",false),"Neptune ports"):
		return
	win.field.go_to("pair")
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
	check(step.choose_stop.button_pressed,"default step must allow selecting a stop time")
	step.begin()
	if not await until(func(): return step.state=="play","no isolated step preview"):
		return
	check(step.samples.size()==121 and f.clock==initial and m.paused() and step.picking and not step.running,"preview changed live clock")
	step.seek.value = 25.
	step.nudge(1.)
	check(absf(f.display_clock-initial-26.)<.001,"preview nudge failed")
	step.stop()
	check(f.clock==initial and f.replay.is_empty() and not step.visible,"preview cancellation moved live state")
	step.begin()
	if not await until(func(): return step.state=="play","second step preview"):
		return
	step.target_time.text = "1e99"
	step.target_time.text_changed.emit(step.target_time.text)
	check(step.apply_stop.disabled and not step.inspect_target(),"invalid step time accepted")
	step.target_time.text = String.num(initial+23.125,9)
	step.target_time.text_changed.emit(step.target_time.text)
	step.target_time.text_submitted.emit(step.target_time.text)
	check(absf(f.display_clock-initial-23.125)<.0001 and f.clock==initial,"preview input changed live clock")
	step.apply_stop.pressed.emit()
	if not await until(func(): return not step.visible,"did not stop at chosen time"):
		return
	check(absf(f.clock-initial-23.125)<.0001 and f.clock==f.display_clock and m.paused(),"wrong authoritative stop time")
	initial = f.clock
	step.choose_stop.button_pressed = false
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
	m.command_direction(m.practice_direction("@target"),false,{"kind":"body","id":"@target"})
	win.set_layer("sky",true)
	await process_frame
	await process_frame
	var ring = win.sky.roll
	var start: Vector2 = ring.center+Vector2.RIGHT*ring.RADIUS
	var end: Vector2 = ring.center+Vector2.UP*ring.RADIUS
	var initial_pose: Basis = m.body()
	mouse(start,true)
	map_motion(end,false,end-start,true)
	mouse(end,false,false,true)
	check(m.practice_tracking.get("id")=="@target" and m.body().z.is_equal_approx(initial_pose.z),"tutorial roll lost heading")
	check(absf(rad_to_deg(initial_pose.y.signed_angle_to(m.body().y,-initial_pose.z))+9.)<.001,"fine roll did not apply a tenth of the drag")
	m.center.x += 2.
	check((-m.body().z).angle_to(m.practice_direction("@target"))<.00001,"tutorial lost moving target")
	m.command_direction(Vector3.UP)
	m.center.y += 1.
	check(m.practice_tracking.is_empty() and (-m.body().z).angle_to(Vector3.UP)<.00001,"tutorial kept tracking after free aim")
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
	win.menu.choose(win.menu.scenes.size()-4)
	check(win.menu.trial.text.contains("全队点火"),"fleet preview button")
	win.menu.trial.pressed.emit()
	if not await until(func(): return win.benchmark.state=="confirm","fleet burn preview"):
		return
	check(m.ship_ids.size()==1000 and win.benchmark.details.text.contains(String.num(300.)+" s") and m.paused(),"burn confirmation "+win.benchmark.details.text)
	win.benchmark.dialog.confirmed.emit()
	win.benchmark.dialog.hide()
	if not await until(func(): return f.frame.get("fleet_burn",{}).get("active_ships")==1000 and f.clock>2.1,"all ships burning"):
		return
	check(f.frame.fuel["SC-1000"]<8000. and f.craft_status["SC-1000"].segment_id=="sustain","fuel and status")
	win.return_menu()
	await process_frame
	print("SCENE_CHECK ",not failed)
	quit(1 if failed else 0)
