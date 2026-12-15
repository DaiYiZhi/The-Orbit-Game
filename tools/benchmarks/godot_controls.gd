extends SceneTree
## Rendered checks in a disposable solar session. Never confirm a maneuver.
var win
var chart
var planner
var output: String
var result := {"case":"controls","ok":false,"earth":[],"captures":[]}


func _initialize() -> void:
	call_deferred("run")


func fail(reason: String) -> bool:
	result.error = reason
	result.diagnostics = [win.menu.result.text,win.toast.text,planner.status.text]
	print("CASE ",JSON.stringify(result))
	push_error(reason+" "+str(result.diagnostics))
	quit(1)
	return false


func wait_for(test: Callable, reason: String, timeout_ms := 30000) -> bool:
	var deadline := Time.get_ticks_msec()+timeout_ms
	while not test.call():
		if win.menu.visible or Time.get_ticks_msec()>=deadline:
			return fail(reason)
		await process_frame
	return true


func capture(name: String) -> bool:
	await process_frame
	await RenderingServer.frame_post_draw
	var frame := root.get_texture().get_image()
	if frame==null or frame.is_empty() or frame.save_png(output.path_join(name+".png"))!=OK:
		return fail("Failed to capture "+name)
	result.captures.append(name+".png")
	return true


func strip(mesh: ImmediateMesh, side: float, depth: float) -> void:
	# Same stroke material and projected width on both sides of the centre.
	var factor: float = depth/chart.pixels
	for point in [Vector2(.03,-4.),Vector2(.03,4.),Vector2(.16,-4.),
			Vector2(.16,-4.),Vector2(.03,4.),Vector2(.16,4.)]:
		mesh.surface_set_color(Color.MAGENTA)
		mesh.surface_add_vertex(chart.view*Vector3(point.x*side*chart.size.y*factor,point.y*factor,-depth))


func earth(scale: float, name: String) -> bool:
	win.field.fly(scale*win.model.radius("earth"),"earth")
	if not await capture(name):
		return false
	var frame: Image = chart.viewport.get_texture().get_image()
	if frame==null or frame.is_empty():
		return fail("No rendered SubViewport at "+name)
	var mid := frame.get_size()/2
	var filled := 0
	var background := Color("#090c0e")
	for x in range(-4,5):
		for y in range(-4,5):
			var p := mid+Vector2i(Vector2(x,y)*frame.get_height()*.02)
			var color := frame.get_pixelv(p)
			if color.a>.95 and color.get_luminance()>background.get_luminance()+.01:
				filled += 1
	var sample := {"scale":scale,"center":frame.get_pixelv(mid).to_html(),"surface_samples":filled}
	result.earth.append(sample)
	if filled<75 or chart.surface_at(chart.size*.5)!="earth":
		return fail("Earth did not cover the central patch at "+name)
	# Sparse sampling can miss single transparent pixels where the depth
	# prepass and color pass disagree on a large analytic disk.
	var holes := 0
	var half := mini(128,frame.get_height()/8)
	for y in range(-half,half):
		for x in range(-half,half):
			if frame.get_pixelv(mid+Vector2i(x,y)).a<.95:
				holes += 1
	sample.transparent_pixels = holes
	if holes:
		return fail("Transparent pixels on the globe at "+name)
	# Leave the saved view pristine. Probe the actual depth buffer on the next frame.
	var distance: float = chart.eye.length()
	var radius: float = win.model.radius("earth")*chart.unit_scale
	var probe := MeshInstance3D.new()
	var mesh := ImmediateMesh.new()
	mesh.surface_begin(Mesh.PRIMITIVE_TRIANGLES,chart.stroke)
	strip(mesh,-1.,(distance-radius)*.7)
	strip(mesh,1.,distance+radius+10.)
	mesh.surface_end()
	probe.mesh = mesh
	chart.viewport.add_child(probe)
	chart.viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	await process_frame
	await RenderingServer.frame_post_draw
	frame = chart.viewport.get_texture().get_image()
	probe.queue_free()
	var counts := [0,0]
	for x in range(-frame.get_height()/5,frame.get_height()/5):
		var c := frame.get_pixelv(mid+Vector2i(x,0))
		if c.r>.8 and c.b>.8 and c.g<.2:
			counts[0 if x<0 else 1] += 1
	sample.front_pixels = counts[0]
	sample.rear_pixels = counts[1]
	if counts[0]<frame.get_height()*.1 or counts[1]!=0:
		return fail("Incorrect foreground or far-side depth at "+name)
	return true


func pick(id: String, target: bool, name: String) -> bool:
	var ships = planner.ships
	if not ships.is_visible_in_tree() or planner.choosing_target!=target:
		return fail("Missing picker "+name)
	ships.search.text = id
	ships.search.text_changed.emit(id)
	if not await capture(name):
		return false
	if ships.filtered.size()!=1 or ships.filtered[0].id!=id or not ships.rows[0].visible:
		return fail("Incorrect search result for "+id)
	ships.rows[0].pressed.emit()
	return true


func completed_window() -> bool:
	return planner.next_scan==0 and planner.window_id=="" and not planner.plot.cells.is_empty() and (
		planner.plot.cells.size()==planner.plot.y_values.size() and planner.window_basis==win.feed.request_basis())


func press(panel: Control, prefix: String) -> bool:
	for button in panel.find_children("*","Button",true,false):
		if button.is_visible_in_tree() and button.text.begins_with(prefix) and not button.disabled:
			button.pressed.emit()
			return true
	return fail("Missing active button "+prefix)


func integrated_views() -> bool:
	var m = win.model
	var f = win.field
	var feed = win.feed
	var old := [f.focus,f.camera,f.span,f.goal,f.pan]
	win.toast.hide()
	win.set_layer("engage",true)
	if not win.model.plot.valid or win.model.pilot!="" or win.model.partner!="" or win.model.plot.anchor!=win.model.reference:
		return fail("Empty view assigned implicit roles")
	if not await capture("engagement-empty"):
		return false
	win.action("select","SC-37")
	await process_frame
	var estimate = chart.geometry.estimate
	if not chart.geometry.envelope or estimate.ship_id!="SC-37" or win.planner.visible:
		return fail("Single-ship potential missing: "+estimate.caption)
	if not await capture("engagement-single"):
		return false
	win.engagement.frame_section()
	if not await capture("reach-single"):
		return false
	win.engagement.restore_view()
	win.set_layer("engage",false)
	win.action("reference","SC-64")
	if m.engagement or win.side.visible or old!=[f.focus,f.camera,f.span,f.goal,f.pan]:
		return fail("Reference hijacked the main camera")
	if not await capture("reference-ship"):
		return false
	win.action("reference","earth")
	if not win.period_button.is_visible_in_tree():
		return fail("Missing flight period entry")
	win.period_button.pressed.emit()
	await process_frame
	win.parts.forecast_mode.select(1)
	win.parts.forecast_mode.item_selected.emit(1)
	win.parts.forecast_turns.value = 2
	if not await capture("orbit-duration"):
		return false
	var old_revision: int = feed.forecast_revision
	win.timeline.apply_button.pressed.emit()
	if not await wait_for(func(): return feed.forecast_revision>old_revision and m.orbit_window.completed>1.9999,"No two-turn forecast",60000):
		return false
	var paths: Array = chart.pick_paths.filter(func(p): return p.id=="SC-37")
	if paths.is_empty() or absf(paths.back().times[-1]-m.orbit_window.end)>.01 or chart.guides.visible_count or not chart.context_paths.visible:
		return fail("Displayed integration and time picking disagree")
	result.orbits = {"seconds":m.orbit_window.end,"turns":m.orbit_window.completed,"requested":m.horizon,
			"context":chart.context_paths.count,"samples":paths.back().times.size()}
	if not await capture("orbit-integrated"):
		return false
	f.integrated_switch.pressed.emit()
	if not await capture("orbit-selected"):
		return false
	f.integrated_switch.pressed.emit()
	old_revision = feed.forecast_revision
	win.timeline.apply_forecast("",0,7200.)
	if not await wait_for(func(): return feed.forecast_revision>old_revision,"Missing restored forecasts"):
		return false
	win.action("track","SC-37")
	win.action("select","")
	win.show_points("earth/moon")
	f.frame_system()
	win.toast.hide()
	if not await capture("lagrange-earth-moon"):
		return false
	var ids: Array = feed.lagrange.visible_ids()
	if ids.size()!=5 or not ids.all(func(id): return chart.labels.has(id) and f.objects_at(chart.labels[id].pos).has(id)):
		return fail("Missing Lagrange label or click target")
	win.action("reference",ids[0])
	win.action("select",ids[0])
	win.action("focus",ids[0])
	if not await capture("lagrange-l1"):
		return false
	if chart.labels[ids[0]].pos.distance_to(f.size*.5)>1. or m.engagement:
		return fail("L1 is not the main-view centre")
	win.toggle_list()
	if not await capture("lagrange-list"):
		return false
	win.toggle_list()
	win.action("reference","earth")
	win.action("select","")
	win.show_points("sun/earth")
	f.frame_system()
	win.toast.hide()
	if not await capture("lagrange-sun-earth"):
		return false
	f.previous_view()
	win.show_points("")
	f.previous_view()
	f.previous_view()
	return true


func preview_sky() -> bool:
	var f = win.field
	var before := [f.camera,f.focus,f.span,f.goal,f.pan,f.size]
	var commands: int = win.feed.sequence
	win.set_layer("sky",true)
	await process_frame
	await process_frame
	if win.side.visible or win.sky.size!=f.size or before!=[f.camera,f.focus,f.span,f.goal,f.pan,f.size]:
		return fail("Sky opened a drawer or moved the external view")
	if not await capture("sky-overlay"):
		return false
	var target := ""
	for id in f.near.labels:
		var p: Vector2 = f.near.labels[id].pos
		if win.model.is_ship(id) and id!=win.model.pilot and p.y>130. and p.x>f.size.x*.52 and p.x<f.size.x-190.:
			target = id
			break
	if target=="":
		return fail("Missing snap candidate")
	var moved := InputEventMouseMotion.new()
	moved.position = f.near.labels[target].pos+Vector2(2.,0.)
	moved.alt_pressed = true
	# Exercise a stationary held modifier. Ignore motion from the real
	# desktop pointer during the synthetic screenshot.
	root.gui_disable_input = true
	f._gui_input(moved)
	await process_frame
	if not await capture("sky-alt"):
		return false
	if win.sky.snapped.get("kind")!="body" or not win.sky.readout.text.contains("已吸附"):
		return fail("Alt did not preview a ship: "+win.sky.readout.text)
	f.sky_modifier(false)
	root.gui_disable_input = false
	if not win.sky.snapped.is_empty() or commands!=win.feed.sequence:
		return fail("Alt hover sent a command or the preview persisted")
	win.toggle_list()
	if not await capture("sky-roster"):
		return false
	var deployment: Vector2i = root.size
	root.size = Vector2i(3840,2160)
	await create_timer(.3).timeout
	if not await capture("sky-roster-4k"):
		return false
	if f.near.viewport.size.x!=root.size.x or win.sky.size!=f.size or f.camera!=before[0]:
		return fail("Floating roster changed the 4K map or sky")
	root.size = deployment
	await create_timer(.25).timeout
	win.toggle_list()
	win.set_layer("sky",false)
	return true


func layer_views() -> bool:
	var f = win.field
	var initial := [f.focus,f.camera,f.span,f.goal]
	var deployment: Vector2i = root.size
	var ref: String = win.model.reference
	win.set_layer("dock",true)
	win.set_layer("sky",true)
	win.set_layer("engage",true)
	if not planner.visible or not win.sky.visible or initial!=[f.focus,f.camera,f.span,f.goal]:
		return fail("Tool visibility interrupted editing or camera")
	if win.model.plot.anchor!=ref or win.model.plot.rotating:
		return fail("Opening the layer implicitly changed axes or origin")
	win.action("reference",win.model.partner)
	win.engagement.toggle_axes()
	win.engagement.frame_reference()
	win.engagement.orient(0)
	result.layouts = []
	for dims in [Vector2i(960,540),Vector2i(1280,760),Vector2i(1920,1080),Vector2i(2560,1440),Vector2i(3440,1440),Vector2i(3840,2160)]:
		root.size = dims
		await create_timer(.22).timeout
		if not await capture("layers-%d"%dims.x):
			return false
		var screen := Rect2(Vector2.ZERO,win.size).grow(2.)
		var texture_size: Vector2i = f.near.viewport.size
		if texture_size!=root.size or win.sky.size!=f.size:
			return fail("Map texture and window pixels disagree: "+str(texture_size)+" vs "+str(root.size))
		var axis: Vector2 = chart.project(-chart.view.z*chart.DIST)
		if axis.distance_to(f.size*.5)>1.:
			return fail("Projected map centre moved under a panel: "+str(axis)+" vs "+str(f.size*.5))
		result.layouts.append({"physical":str(root.size),"logical":str(win.size),"field":str(f.size),
			"map_pixels":str(texture_size),"stacked":win.rail.vertical})
		for c in [win.header,win.footer,win.side,planner,f,win.lanes]:
			if not screen.encloses(c.get_global_rect()):
				return fail("Outside "+str(dims)+": "+str(c.get_global_rect())+" vs "+str(screen))
		if f.size.x<520. or f.size.y<400. or not f.near.visible or win.side.get_global_rect().intersects(planner.get_global_rect()):
			return fail("Unusable map or overlapping drawers")
	root.size = deployment
	await create_timer(.2).timeout
	win.set_layer("sky",false)
	win.set_layer("dock",false)
	planner.hide()
	if not await capture("layers-three-dimensional"):
		return false
	var panel = win.engagement
	var profile = chart.geometry.profile
	panel.set_plane(100.)
	if not profile.varied() or profile.closest.is_empty():
		return fail("Missing orbital distance range")
	result.approach = {"distance_m":profile.closest.distance,"time_s":profile.closest.time,
		"farthest_m":profile.farthest,"crossings":profile.crossings.size()}
	root.size = Vector2i(2560,1440)
	await create_timer(.2).timeout
	var span: float = f.span
	# Fit the complete relative pass in this diagnostic view. The camera
	# in the game still changes only on explicit framing input.
	f.span = profile.farthest*2.35
	f.goal = f.span
	f.refresh()
	if not await capture("approach-100m"):
		return false
	result.approach.drops = chart.geometry.drop_count
	if chart.geometry.drop_count<=0:
		return fail("Missing orbit-to-plane guides")
	panel.switches.drops.pressed.emit()
	if chart.geometry.drop_count or not await capture("approach-no-drops"):
		return fail("Orbit-to-plane guides did not hide")
	panel.switches.drops.pressed.emit()
	if not profile.crossings.is_empty():
		panel.crossing.pressed.emit()
		if win.model.review.pinned!=profile.crossings.front().time:
			return fail("Plane crossing did not pin the forecast")
		if not await capture("approach-crossing"):
			return false
	panel.nearest.pressed.emit()
	if win.model.review.pinned!=profile.closest.time or not await capture("approach-nearest"):
		return fail("Closest approach did not pin the forecast")
	win.timeline.current()
	panel.set_plane(0.)
	f.span = span
	f.goal = span
	planner.show()
	f.refresh()
	panel.update()
	var estimate = chart.geometry.estimate
	if not chart.geometry.envelope or not estimate.corrected:
		return fail("Missing potential maneuver capacity: "+estimate.caption)
	result.reach = {"ship":estimate.ship_id,"acceleration":estimate.accel,"budget":estimate.remaining_dv,
			"burn_s":estimate.burn_s,"elapsed_s":estimate.elapsed,"radius_m":estimate.radius}
	if not await capture("reach-before"):
		return false
	var before: float = planner.handles.value(1)
	if not planner.handles.begin_drag(1):
		return fail("Missing along-track handle")
	planner.handles.set_value(180.)
	planner.handles.finish_drag()
	planner.request_preview()
	if not await wait_for(func(): return not planner.pending,"No burn preview"):
		return false
	if not chart.geometry.envelope or estimate.radius!=result.reach.radius_m or profile.closest.is_empty():
		return fail("Draft displaced the potential envelope: "+estimate.caption)
	result.reach.edited_m = estimate.radius
	if not await capture("reach-after"):
		return false
	panel.jump_reach(60.)
	if estimate.elapsed!=60. or win.model.review.branch!="base" or estimate.radius>=result.reach.radius_m:
		return fail("No intermediate capability section")
	result.reach.intermediate_m = estimate.radius
	panel.frame_section()
	if not await capture("approach-section"):
		return false
	if chart.anchor(estimate.center).distance_to(f.size*.5)>1.:
		return fail("Section framing moved the estimate")
	f.previous_view()
	win.timeline.current()
	if not planner.handles.begin_drag(1):
		return fail("Cannot restore the temporary burn")
	planner.handles.set_value(before)
	planner.handles.finish_drag()
	root.size = deployment
	await create_timer(.2).timeout
	win.engagement.orient(1)
	if not await capture("layers-orbit"):
		return false
	win.engagement.orient(2)
	if not await capture("layers-side"):
		return false
	win.engagement.restore_view()
	win.clear_layers()
	win.action("reference",ref)
	return initial==[f.focus,f.camera,f.span,f.goal] or fail("Failed to restore map")


func check_hud_frames() -> bool:
	# Follow bright text strokes at fixed positions while the map beneath
	# the panels moves. Test each area independently so one cannot hide a loss.
	var controls := [win.header.get_child(0),planner.heading,win.timeline.pause]
	var masks := [[],[],[]]
	var dimmest := [1.,1.,1.]
	var start: Vector2 = win.field.pan
	var scale := Vector2(root.size)/Vector2(win.size)
	const FRAMES := 90
	for i in FRAMES:
		win.field.pan = start+Vector2(110.,50.)*sin(TAU*i/FRAMES)
		win.field.refresh()
		await RenderingServer.frame_post_draw
		var image := root.get_texture().get_image()
		for j in controls.size():
			if i==0:
				var rect: Rect2 = controls[j].get_global_rect()
				var pixels := Rect2i(Vector2i(rect.position*scale),Vector2i(rect.size*scale))
				pixels = pixels.intersection(Rect2i(Vector2i.ZERO,image.get_size()))
				for y in range(pixels.position.y,pixels.end.y):
					for x in range(pixels.position.x,pixels.end.x):
						if image.get_pixel(x,y).g>.7:
							masks[j].append(Vector2i(x,y))
				if masks[j].size()<12:
					return fail("Missing HUD text at sample %d"%j)
			var visible_strokes := 0
			for pixel in masks[j]:
				if image.get_pixelv(pixel).g>.55:
					visible_strokes += 1
			var ratio: float = float(visible_strokes)/masks[j].size()
			dimmest[j] = minf(dimmest[j],ratio)
			if ratio<.9:
				image.save_png(output.path_join("hud-failure.png"))
				return fail("HUD text lost at frame %d, sample %d"%[i,j])
	win.field.pan = start
	win.field.refresh()
	result.hud = {"frames":FRAMES,"minimum_visible_fraction":dimmest}
	return true


func panel_views() -> bool:
	# Frame the selected ship on the near side, then pan it behind the
	# planner. Capture both finishes without moving the camera between them.
	var f = win.field
	var view: Basis = f.camera
	var pan: Vector2 = f.pan
	var previous: String = win.model.selected
	var ship: String = win.model.partner
	win.action("select",ship)
	var radial: Vector3 = win.feed.display_relative(ship,"earth").normalized()
	var along: Vector3 = win.feed.display_relative(ship,win.model.pilot)
	f.camera = preload("res://flight/geometry.gd").look(radial,radial.cross(along).normalized(),Vector3.UP)
	f.refresh()
	if not chart.labels.has(ship):
		return fail("Missing foreground ship for the panel check")
	var at: Vector3 = chart.camera_position(chart.other_point)
	var destination := Vector2(f.size.x+105.,f.size.y*.85)
	f.pan += (destination-chart.screen_point(at))*(-at.dot(chart.view.z)/chart.DIST)
	f.refresh()
	if not await capture("glass-flight"):
		return false
	if not chart.labels.has(ship) or not planner.get_global_rect().has_point(f.global_position+chart.labels[ship].pos):
		return fail("Ship cropped at the panel edge")
	if f.hits.has(ship) or not f.objects_at(chart.labels[ship].pos).is_empty():
		return fail("A ship behind the planner was interactive")
	var pixel: Vector2 = (f.global_position+chart.labels[ship].pos)*Vector2(root.size)/win.size
	var glass := root.get_texture().get_image().get_region(Rect2i(Vector2i(pixel)-Vector2i(12,12),Vector2i(25,25)))
	var clear_center: Vector2 = chart.project(-chart.view.z*chart.DIST)
	win.reduced_transparency = true
	if not await capture("solid-flight"):
		return false
	if chart.render_rect!=Rect2(Vector2.ZERO,f.size) or clear_center.distance_to(chart.project(-chart.view.z*chart.DIST))>1.:
		return fail("Solid panels changed the map projection")
	var solid := root.get_texture().get_image()
	var blue := 0
	for x in 25:
		for y in 25:
			var change := glass.get_pixel(x,y)-solid.get_pixelv(Vector2i(pixel)+Vector2i(x-12,y-12))
			if change.b-change.r>.04:
				blue += 1
	if blue<20:
		return fail("Selected ship not visible through the planner")
	result.glass = {"target":ship,"pixel":str(pixel),"tinted_pixels":blue}
	f.camera = view
	f.pan = pan
	win.action("select",previous)
	win.reduced_transparency = false
	await process_frame
	return await check_hud_frames()


func preview() -> bool:
	win.open_quick()
	if not await pick("SC-37",false,"05-select-ship"):
		return false
	if not await pick("SC-64",true,"06-select-target"):
		return false
	if not await wait_for(completed_window,"No read-only estimate"):
		return false
	if (planner.plot.recommendation.is_empty() or planner.selected_cell!=planner.plot.recommendation
			or not planner.preview_candidate.disabled or planner.pending or not planner.token.is_empty()):
		return fail("Missing read-only route recommendation before taking control")
	if not await capture("07-estimates"):
		return false
	if planner.pilot!="SC-37" or planner.target!="SC-64" or win.model.pilot!="" or planner.control_button.disabled:
		return fail("Read-only choices changed control or selected the wrong ships")
	planner._set_pair("SC-37","SC-58")
	if not await wait_for(completed_window,"No ground clearance estimate"):
		return false
	var buried: Dictionary = planner.plot.cells[0][0]
	planner._choose(buried)
	if buried.status!="surface" or not planner.selected_cell.is_empty() or not planner.preview_candidate.disabled:
		return fail("A transfer below the surface remained selectable")
	if not await capture("07a-ground-clearance"):
		return false
	planner._set_pair("SC-37","SC-64")
	if not await wait_for(completed_window,"No fresh reference transfer"):
		return false
	planner.control_button.pressed.emit()
	if not await wait_for(func(): return win.feed.frame.get("pilot")=="SC-37" and not planner.waiting_for_pilot and completed_window(),"No fresh estimate after taking control"):
		return false
	var best: Dictionary = planner.plot.best(false)
	if best.is_empty():
		return fail("No estimated candidate")
	if not press(planner.plate,"最低"):
		return false
	if planner.preview_candidate.disabled or planner.selected_cell!=best:
		return fail("Cannot select minimum delta-v")
	if not await capture("08-lowest-delta-v"):
		return false
	var start := Time.get_ticks_msec()
	planner.preview_candidate.pressed.emit()
	if not await wait_for(func(): return not planner.pending,"No preview response",50000):
		return false
	result.preview = {"ms":Time.get_ticks_msec()-start,"estimate_m_s":best.delta_v_m_s,
		"report":planner.last_review,"can_confirm":planner.token!="","status":planner.status.text}
	if not await capture("09-full-preview"):
		return false
	if planner.last_review.is_empty() or not planner.draft_tracks.has("SC-37") or planner.commit_id!="":
		return fail("Missing isolated preview or unexpected commit")
	if planner.token=="" or planner.burn_fit.get("mode")!="auto" or not planner.ideal_tracks.has("SC-37"):
		return fail("Missing powered transfer or impulse overlay")
	planner.ask_confirm()
	if not await capture("09a-powered-confirmation"):
		return false
	planner.dialog.hide()
	# Drop the uncommitted candidate so opening the manual editor starts fresh.
	if not planner.saved.is_empty() and not press(planner.draft,"取消候选"):
		return false
	if planner.visible:
		planner.close()
	await process_frame
	await process_frame
	win.field.home()
	if not await preview_sky():
		return false
	win.open_plan()
	if not planner.visible or planner.quick or not planner.draft.visible:
		return fail("Missing manual node editor")
	win.action("target","SC-64")
	if not await layer_views():
		return false
	if not await capture("10-manual-nodes"):
		return false
	if not await panel_views():
		return false
	if not press(planner.draft,"定位节点"):
		return false
	await process_frame
	await RenderingServer.frame_post_draw
	if not await wait_for(func(): return win.field.gizmo.hits.size()==7,"No node handles"):
		return false
	var gizmo = win.field.gizmo
	var hit: Dictionary = gizmo.hits[2]
	if not gizmo.start(hit.point):
		return fail("Cannot grab radial handle")
	gizmo.move_by(hit.direction*18.,true)
	if planner.handles.value(0)<=0. or planner.token!="":
		return fail("Handle failed to change the draft or clear authorization")
	if not await capture("10a-drag-node"):
		return false
	gizmo.finish(true)
	if planner.handles.value(0)!=0.:
		return fail("Cannot revert node edit")
	planner.close()
	win.field.home()
	return true


func playback(fleet := false) -> bool:
	var requested := false
	for choice in win.footer.get_children():
		if not choice is OptionButton:
			continue
		for i in choice.item_count:
			if choice.get_item_text(i)=="10×":
				choice.select(i)
				choice.item_selected.emit(i)
				requested = true
	if not requested:
		return fail("Missing 10x speed")
	if not await wait_for(func(): return win.feed.timing.get("time_scale")==10,"Speed change not acknowledged"):
		return false
	if win.model.paused():
		win.timeline.pause.pressed.emit()
	if not await wait_for(func(): return not win.model.paused() and win.feed.clock>0.,"Clock did not start"):
		return false
	var start := Time.get_ticks_usec()
	var initial: float = win.feed.clock
	var paused := false
	while Time.get_ticks_usec()-start<8000000:
		await process_frame
		paused = paused or win.model.paused()
	var elapsed := (Time.get_ticks_usec()-start)*1e-6
	var advance: float = win.feed.clock-initial
	result["fleet" if fleet else "playback"] = {"wall_s":elapsed,"sim_s":advance,"actual_rate":advance/elapsed,"unexpected_pause":paused,
		"final_time_scale":win.feed.timing.get("time_scale"),"effective_time_scale":win.feed.timing.get("effective_time_scale"),
		"throttled":win.feed.timing.get("throttled")}
	if not await capture("16-fleet-10x" if fleet else "11-playback-10x"):
		return false
	if paused or advance<=0. or win.feed.timing.get("time_scale")!=10:
		return fail("Playback stopped or changed speed")
	return true


func step_playback() -> bool:
	var ui = win.steps
	ui.open()
	if not await wait_for(func(): return ui.dialog.visible and ui.validate(),"Pause for step"):
		return false
	ui.choose(1,1)
	ui.choose_stop.button_pressed = true
	win.update_values()
	if not await capture("12-step-hour"):
		return false
	var initial: float = win.feed.clock
	ui.begin_button.pressed.emit()
	if not await wait_for(func(): return ui.state=="compute","Step was not admitted"):
		return false
	if not await wait_for(func(): return ui.samples.size()>10,"No replay samples"):
		return false
	if not await capture("13-computing"):
		return false
	if not await wait_for(func(): return ui.state=="play","Replay did not start",60000):
		return false
	if win.feed.clock!=initial or ui.running or not ui.picking:
		return fail("Preview advanced the live simulation")
	ui.seek.value = 1320.125
	if not await capture("step-pick"):
		return false
	ui.apply_stop.pressed.emit()
	if not await wait_for(func(): return not ui.visible,"Authoritative stop did not finish",60000):
		return false
	result.stop = {"initial":initial,"chosen":initial+1320.125,"actual":win.feed.clock}
	if absf(win.feed.clock-result.stop.chosen)>.000001 or not win.model.paused() or not win.feed.replay.is_empty():
		return fail("Did not stop at the selected time")
	if not await capture("step-paused"):
		return false
	ui.choose_stop.button_pressed = false
	initial = win.feed.clock
	var started := Time.get_ticks_msec()
	ui.begin()
	if not await wait_for(func(): return ui.state=="play","Direct step replay missing",60000):
		return false
	result.step = {"start_s":initial,"elapsed_ms":Time.get_ticks_msec()-started,
		"end_s":win.feed.clock,"samples":ui.samples.size()}
	if absf(win.feed.clock-initial-3600.)>.000001 or not win.model.paused():
		return fail("Incorrect step result")
	if not await wait_for(func(): return ui.cursor>300.,"Replay did not move"):
		return false
	ui.play.pressed.emit()
	ui.seek.value = 1800.
	if not await capture("14-replay-half"):
		return false
	if ui.running or absf(win.feed.display_clock-initial-1800.)>.0001:
		return fail("Cannot scrub replay")
	ui.play.pressed.emit()
	ui.rate.select(4)
	if not await wait_for(func(): return not ui.visible,"Replay did not finish"):
		return false
	if not win.model.paused() or win.feed.clock!=win.feed.display_clock or win.feed.clock!=result.step.end_s:
		return fail("Replay changed authoritative result")
	return await capture("15-step-complete")


func run() -> void:
	output = OS.get_cmdline_user_args()[0]
	root.gui_embed_subwindows = true
	win = load("res://flight/main.tscn").instantiate()
	if not win.get("field"):
		quit(1)
		return
	root.add_child(win)
	chart = win.field.near
	planner = win.planner
	await process_frame
	result.gpu = RenderingServer.get_video_adapter_name()
	result.window = str(root.size)
	if not await capture("00-menu"):
		return
	win.menu.customize()
	var editor = win.menu.editor
	editor.example()
	await process_frame
	if editor.save.disabled:
		fail("No personal menu path for the disposable controls session")
		return
	if not await capture("menu-editor"):
		return
	editor.preview()
	if not win.menu.config.items.has("Guide") or win.menu.config.items.Card.get_index()!=0:
		fail("Custom menu preview failed: "+editor.message.text)
		return
	if not await capture("menu-custom"):
		return
	win.menu.customize()
	editor.undo_changes()
	editor.hide()
	win.menu.choose(win.menu.scenes.size()-1)
	await process_frame
	if not await capture("menu-benchmark"):
		return
	win.menu.choose(0)
	var initial_size: Vector2i = root.size
	for dims in [Vector2i(960,540),Vector2i(3840,2160)]:
		root.size = dims
		await create_timer(.25).timeout
		if not await capture("menu-%d"%dims.x):
			return
		if not Rect2(Vector2.ZERO,win.size).grow(1.).encloses(win.menu.start.get_global_rect()):
			fail("Start action outside viewport")
			return
	root.size = initial_size
	await create_timer(.2).timeout
	win.enter("tutorial")
	win.field.instant = true
	win.set_layer("dock",true)
	win.field.go_to("pair")
	win.set_layer("sky",true)
	await process_frame
	if not await capture("00-tutorial"):
		return
	win.enter("solar")
	if not await wait_for(func(): return win.feed.ready and win.feed.tracks.size()==110,"No solar forecasts"):
		return
	win.field.instant = true
	for view in [[3.4,"01-earth-3.4r"],[1.8,"02-earth-1.8r"],[.85,"03-earth-0.85r"]]:
		if not await earth(view[0],view[1]):
			return
	win.action("track","moon")
	if not await wait_for(func(): return chart.pick_paths.any(func(p): return p.id=="moon"),"No lunar track"):
		return
	if not await capture("04-moon-orbit"):
		return
	result.moon_span_m = win.field.span
	win.field.home()
	if not await integrated_views():
		return
	win.field.home()
	if not await preview():
		return
	if not await playback():
		return
	if not await step_playback():
		return
	win.return_menu()
	await process_frame
	win.enter("stress")
	if not await wait_for(func(): return win.feed.ready and win.feed.frame.get("pilot")=="SC-01" and win.model.ship_ids.size()==2000,"Missing fleet initial frame"):
		return
	if not await playback(true):
		return
	win.pause_flight()
	win.steps.choose(1,0)
	if not await wait_for(func(): return win.steps.validate(),"Fleet pause"):
		return
	var start_s: float = win.feed.clock
	win.steps.begin()
	if not await wait_for(func(): return win.steps.state=="play","Missing fleet replay"):
		return
	win.steps.seek.value = 30.
	if not await capture("17-fleet-replay"):
		return
	result.fleet.step_samples = win.steps.samples.size()
	if absf(win.feed.display_clock-start_s-30.)>.00001 or absf(win.feed.clock-start_s-60.)>.00001:
		return fail("Incorrect fleet preview time")
	win.steps.stop()
	result.ok = true
	print("CASE ",JSON.stringify(result))
	win.return_menu()
	quit()
