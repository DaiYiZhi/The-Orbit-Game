extends Control
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
const Geo = preload("res://mods/orbit_game/frontend/classic/geometry.gd")
const Cube = preload("res://mods/orbit_game/frontend/classic/cube.gd")
const Near = preload("res://mods/orbit_game/frontend/classic/proximity.gd")
const CYAN := Color("#edf0ed")
const AMBER := Color("#ff995b")
const DIM := Color("#bcc6d0")
const DEG := PI/180
signal edited
signal picked(id: String)
signal fleet_picked(ids:Array,toggle:bool)
signal actions(ids: Array, at: Vector2, right: bool)
signal cursor_changed
var origin := Vector2.ZERO
var button_down := 0
var double_press := false
var moved := false
var history := []
var boxes_for_hits := {}
var density := false
var sensitivity := 1.
var instant := false
var hovered := ""
var preview_cursor := Vector2.INF
var preview_hits := {}
var node_hits := []
const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Solar = preload("res://mods/orbit_game/frontend/classic/solar.gd")
var model
var planner
var cube = Cube.new()
var near = preload("res://mods/orbit_game/frontend/classic/chart.gd").new()
var panel_marks := Node2D.new()
var sky = preload("res://mods/orbit_game/frontend/classic/sky.gd").new()
var overlay := Control.new()
var node_layer := Control.new()
var guide_switch := Button.new()
var integrated_switch := Button.new()
var show_guide_switch := true
var camera := Basis.IDENTITY
var zoom := 1.0
var pan := Vector2.ZERO
var span := 0.0
var goal := 0.0
var exterior_view := Basis.IDENTITY
var focus := ""
var hits := {}
var grabbed := ""
var track_pair := false
var follow_axes := Basis.IDENTITY
var follow_origin := ""
var sample_focus := Callable()
var pick_extension := Callable()
var refresh_pending:=false
var miniature = Near.new()
var last_hull := {}
var last_pose := Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO)
var pair_zoom := 1.
var pick_cells := {}
var large_disks := []
const MAX_NAMES := 48
const MAX_COUNTS := 32


func localize() -> void:
	for id in model.world_ids+model.feed.lagrange.visible_ids():
		if near.worlds.has(id):
			near.worlds[id].label = model.label(id)
		if near.labels.has(id):
			near.labels[id].name = model.label(id)
	overlay.queue_redraw()
	panel_marks.queue_redraw()
	sky.queue_redraw()
	node_layer.queue_redraw()


func _ready() -> void:
	# The map extends under the HUD. Its interactive rectangle stays local.
	z_index = -1
	mouse_exited.connect(func(): preview_cursor = Vector2.INF; release_hover())
	mouse_exited.connect(sky.clear_pointer)
	get_window().focus_exited.connect(cancel_pointer)
	mouse_default_cursor_shape = Control.CURSOR_DRAG
	resized.connect(func(): refresh.call_deferred())
	add_child(near)
	near.viewport.add_child(panel_marks)
	panel_marks.draw.connect(draw_panel_marks)
	near.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(sky)
	sky.setup(self)
	add_child(miniature)
	miniature.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	miniature.offset_left = -188
	miniature.offset_right = -12
	miniature.offset_top = -186
	miniature.offset_bottom = -68
	miniature.show_attitude(Basis.IDENTITY,Basis.IDENTITY)
	add_child(overlay)
	overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.draw.connect(draw_overlay)
	add_child(node_layer)
	node_layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	node_layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(cube)
	cube.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	cube.offset_left = -156
	cube.offset_right = -8
	cube.offset_top = 2
	cube.offset_bottom = 150
	cube.snapped.connect(snap)
	cube.dragged.connect(turn)
	cube.turned.connect(func(i,angle): external(); camera = Basis(camera[1-i],angle)*camera; refresh())
	guide_switch.focus_mode = Control.FOCUS_NONE
	set_guides(1)
	guide_switch.tooltip_text = "飞船的瞬时二体椭圆仅用于对照。星体轨迹直接取自星历。"
	guide_switch.pressed.connect(cycle_guides)
	guide_switch.hide()
	integrated_switch.focus_mode = Control.FOCUS_NONE
	integrated_switch.tooltip_text = "切换全部、关注、关闭。关闭只隐藏未来轨迹，保留预测和机动。Tab 名册「线」列可逐艘开关。"
	integrated_switch.pressed.connect(func():
		if not model.review.show_future:
			set_context(true)
		elif near.context_paths.enabled:
			set_context(false)
		else:
			set_paths_visible(false)
		model.refresh_track()
		edited.emit()
		refresh())
	set_context(true)
	integrated_switch.hide()


func set_context(enabled: bool) -> void:
	near.context_paths.enabled = enabled
	if model:
		model.review.show_sky=enabled
	set_paths_visible(true)


func set_paths_visible(on:bool) -> void:
	if model:
		if model.review.show_future!=on:
			model.review.line_revision+=1
		model.review.show_future=on
		model.review.leave()
	node_hits.clear()
	preview_hits.clear()
	_path_label(on)


func _path_label(on: bool) -> void:
	integrated_switch.text = Catalog.t("未来轨迹 · ")+((Catalog.t("全部") if near.context_paths.enabled else Catalog.t("关注")) if on else Catalog.t("关"))


func set_guides(index: int) -> void:
	near.guides.display = index
	guide_switch.text = Catalog.t("船轨估计 · ")+[Catalog.t("全部"),Catalog.t("关注"),Catalog.t("关")][index]


func cycle_guides() -> void:
	set_guides((near.guides.display+1)%3)
	refresh()


func home(initial_pair_zoom := 1., redraw := true) -> void:
	near.focus_offset = Vector3.ZERO
	zoom = 1.0
	pan = Vector2.ZERO
	focus = ""
	follow_origin = ""
	near.model = model
	near.frame_pair = track_pair and model.pair_ready()
	pair_zoom = initial_pair_zoom
	if near.frame_pair:
		camera = Geo.look(Vector3(1,.38,.39),Vector3.UP,Vector3.BACK)
		span = near.pair_extent()*pair_zoom
	else:
		camera = Geo.look(Vector3(.68,-.5,.94),Vector3.BACK,Vector3.UP)
		span = near.full_extent() if model.feed.ready else 0.0
		if model.feed.ready:
			focus = model.feed.info.get("scene",{}).get("focus",model.reference)
			if focus!="":
				span = near.local_extent(focus)
	goal = span
	if redraw:
		refresh()


func fly(height: float, key := "") -> void:
	external()
	near.focus_offset = Vector3.ZERO
	follow_origin = ""
	focus = key
	pan = Vector2.ZERO
	goal = maxf(height,minimum())
	if span<=0.0 or instant:
		span = goal
	refresh()


func minimum() -> float:
	if model.feed.metric:
		return .025
	return maxf(1e-25,near.full_extent()*1e-10)


func remember_view() -> void:
	history.append([focus,camera,pan,span,goal,near.frame_pair,follow_origin,follow_axes,near.focus_offset])
	if history.size()>16:
		history.pop_front()


func previous_view() -> void:
	if history.is_empty():
		return
	var old: Array = history.pop_back()
	if old[0]!="" and not model.known(old[0]):
		model.notice.emit(Catalog.t("原对象已离开本局"))
		return
	focus = old[0]
	camera = old[1]
	pan = old[2]
	span = old[3]
	goal = old[4]
	near.frame_pair = old[5]
	follow_origin = old[6]
	follow_axes = old[7]
	near.focus_offset = old[8]
	if not model.plot.rotating or model.plot.anchor!=follow_origin:
		follow_origin = ""
	refresh()


func focus_on(id: String) -> void:
	release_hover()
	remember_view()
	near.frame_pair = false
	fly(near.local_extent(id) if id!="" else near.full_extent(),id)


func frame_selection(ids:Array) -> void:
	if ids.is_empty():
		return
	if ids.size()==1:
		focus_on(ids[0])
		return
	# Subtract the first ship in FP64 before computing the local bounding box.
	var anchor:String=ids[0]
	var bounds:=AABB()
	var radius:=0.
	for id in ids:
		var p:Vector3=model.feed.display_relative(id,anchor)
		if not p.is_finite():
			return
		bounds=bounds.expand(p)
		radius=maxf(radius,model.hull_radii.get(id,0.))
	remember_view()
	near.frame_pair=false
	fly((bounds.size.length()+2.*radius)*1.6*maxf(1.,size.y/maxf(1.,size.x)),anchor)
	near.focus_offset=bounds.get_center()
	refresh()


func frame_orbit(id: String) -> void:
	var parent: String = near.orbit_parent(id)
	if parent=="":
		return
	var radius: float = model.feed.display_relative(id,parent).length()
	if radius<=0.:
		return
	var height := radius*2.9
	if focus!=parent or span<height*.8 or span>height*2.5 or not pan.is_zero_approx():
		remember_view()
		near.frame_pair = false
		fly(height,parent)
	var hint: String = model.label(id)+Catalog.t("的预测轨迹，显示至同刻样本末端")
	if model.reference==id:
		hint += Catalog.t(" · 当前参考系与对象相同，按 R 切到其他参考体后可查看预测")
	model.notice.emit(hint)


func frame_system() -> void:
	var f = model.feed
	var points: Array = f.lagrange.visible_ids()
	if points.is_empty() or not f.ready:
		return
	var spec: Dictionary = f.lagrange.points[points[0]]
	var r: Vector3 = f.display_relative(spec.b,spec.a)
	var v: Vector3 = f.display_relative(spec.b,spec.a,true)
	if r.is_zero_approx() or r.cross(v).is_zero_approx():
		model.notice.emit(Catalog.t("缺少有效的相对轨道平面"))
		return
	remember_view()
	near.frame_pair = false
	camera = Geo.rtn(r,v)
	fly(r.length()*maxf(2.55,3.15*size.y/maxf(size.x,1.)),spec.a)
	cursor_changed.emit()


func go_to(place: String) -> void:
	near.model = model
	if place=="pair" and not model.pair_ready():
		model.notice.emit(Catalog.t("请先选择本船和比较船"))
		return
	if place in ["all","pair"]:
		remember_view()
	near.frame_pair = place=="pair"
	match place:
		"all":
			fly(near.full_extent(),"sun" if model.feed.slots.has("sun") else "")
		"earth": fly(1.15e9)
		"orbit": fly(near.local_extent(model.selected))
		"pair":
			fly(near.pair_extent())


func _process(dt: float) -> void:
	if not is_visible_in_tree() or model == null or span<=0 or goal<=0 or span==goal:
		return
	var remaining := log(goal/span)
	var step := minf(absf(remaining),minf(14.0,absf(remaining)*12.0)*dt)
	if absf(remaining)<.002:
		span = goal
	else:
		span *= exp(signf(remaining)*step)
	request_refresh()


func locate() -> void:
	if model.feed.ready and model.selected!="":
		focus_on(model.selected)
	refresh()


func external() -> void:
	if model.port_view:
		model.port_view = false
		camera = exterior_view
		zoom = 1
		edited.emit()


func snap(dir: Vector3) -> void:
	external()
	var frame: Basis = model.plot.axes if model.plot.valid else model.axes()
	var up := frame.y*signf(dir.z) if absf(dir.z)>.999 else frame.z
	camera = Geo.look(frame*dir,up,frame.x)
	refresh()


func turn(delta: Vector2) -> void:
	external()
	delta *= sensitivity
	camera = (camera*Basis(Vector3.UP,-delta.x*.008)*Basis(Vector3.RIGHT,-delta.y*.008)).orthonormalized()
	refresh()


func magnify(factor: float) -> void:
	if model.port_view:
		zoom = clampf(zoom*factor,.45,7)
	elif track_pair and near.frame_pair and model.pair_ready():
		pair_zoom = clampf(pair_zoom/factor,.05,50.)
		goal = near.pair_extent()*pair_zoom
		if instant:
			span = goal
	elif goal>0:
		var step := 3.2 if goal>1000 else 1.4
		if Input.is_key_pressed(KEY_SHIFT):
			step *= 2.5
		var low := minimum()
		if focus!="" and near.worlds.has(focus):
			low = maxf(low,near.worlds[focus].r*.85)
		goal = clampf(goal/pow(factor,step),low,near.full_extent()*6.0)
		if instant:
			span = goal
	refresh()


func request_refresh() -> void:
	# Live snapshots, motion interpolation and zoom can all change in the
	# same render frame. Interactive operations retain immediate refresh().
	if model==null or not model.fleet:
		refresh()
	elif not refresh_pending:
		refresh_pending=true
		_flush_refresh.call_deferred()


func _flush_refresh() -> void:
	if refresh_pending:
		refresh()


func refresh() -> void:
	refresh_pending=false
	if not is_node_ready() or model == null or not is_visible_in_tree():
		return
	var ready: bool = model.feed.ready
	guide_switch.visible = ready and show_guide_switch and model.local() and not model.plot.rotating
	integrated_switch.visible = ready and show_guide_switch and model.local()
	var port: bool = model.port_view and model.pair_ready()
	near.model = model
	near.visible = ready
	if near.visible:
		if model.plot.active() and model.plot.focus_ship!=focus:
			var prior: String = model.analysis_ship()
			model.plot.focus_ship = focus
			if prior!=model.analysis_ship():
				model.refresh_track()
		model.plot.sync(model)
		if follow_origin!="":
			if model.plot.valid and model.plot.rotating and follow_origin==model.plot.anchor:
				var rotation: Basis = model.plot.axes*follow_axes.transposed()
				camera = (rotation*camera).orthonormalized()
				if focus==follow_origin:
					near.focus_offset = rotation*near.focus_offset
				follow_axes = model.plot.axes
			else:
				follow_origin = ""
		if track_pair and near.frame_pair and model.pair_ready():
			goal = near.pair_extent()*pair_zoom
			if span<=0. or instant:
				span = goal
		if span<=0.0:
			focus = model.feed.info.get("scene",{}).get("focus",model.reference)
			span = near.local_extent(focus) if focus!="" else near.full_extent()
			goal = span
		if port:
			camera = model.body()
		else:
			exterior_view = camera
		near.pair_only = track_pair and near.frame_pair
		if sample_focus.is_valid():
			sample_focus.call()
		near.context_paths.zoom_goal=goal
		near.present(model,camera,span,pan,focus,zoom)
		panel_marks.visible = near.under_panels
		if near.under_panels and near.render_rect.has_area():
			panel_marks.scale = Vector2(near.viewport.size)/near.render_rect.size
			panel_marks.position = -near.render_rect.position*panel_marks.scale
			panel_marks.queue_redraw()
	if sky.visible:
		sky.refresh()
	miniature.visible = ready and not port and (not model.plot.active() or model.review.shows_live_time(model.feed)) and (not model.attitude(model.subject()).is_empty())
	if miniature.visible:
		var pose: Basis = model.body()
		var hull: Dictionary = model.hull_for(model.subject())
		if pose != last_pose or hull!=last_hull:
			last_pose = pose
			last_hull = hull
			miniature.show_attitude(pose,pose,hull)
	cube.axes = model.plot.axes if model.plot.valid else model.axes()
	cube.camera = camera
	cube.orbital = model.plot.rotating if model.plot.valid else (not model.port_view and not model.inertial and model.node_frame().determinant()>.5)
	cube.queue_redraw()
	node_layer.queue_redraw()
	queue_redraw()
	overlay.queue_redraw()


func caption(p: Vector2, s: String, color := DIM, font_size := 13, centered := false, layer: Control = null) -> void:
	var out: Control = layer if layer else self
	var shift := Vector2(150,0) if centered else Vector2.ZERO
	var align := HORIZONTAL_ALIGNMENT_CENTER if centered else HORIZONTAL_ALIGNMENT_LEFT
	out.draw_string_outline(get_theme_default_font(),p-shift,s,align,300,font_size,3,Color("#080e17"))
	out.draw_string(get_theme_default_font(),p-shift,s,align,300,font_size,color)


func get_rect_local() -> Rect2:
	return Rect2(Vector2.ZERO,size)


func set_under_panels(enabled: bool) -> void:
	near.under_panels = enabled
	clip_contents = not enabled
	refresh()


func _draw() -> void:
	hits.clear()
	if not model or size.x<2:
		return
	draw_rect(near.render_bounds(),Color("#05070a"))
	if not model.feed.ready:
		caption(size*.5,Catalog.t("正在连接会话…"),DIM,17,true)


func draw_overlay() -> void:
	if not model:
		return
	if miniature.visible:
		var center: Vector2 = miniature.position+miniature.size*.5
		caption(center+Vector2(0,75),Catalog.t("尾视   ↑ 舰背    右舷 →"),CYAN,13,true,overlay)
		var event: Dictionary = model.review.event_frame
		if model.pair_ready() and event.is_empty() and not is_finite(model.review.time()):
			var local: Vector3 = model.body().transposed()*model.feed.display_relative(model.partner,model.subject()).normalized()
			var p := center+Vector2(local.x,-local.y)*42.
			overlay.draw_arc(p,6,0,TAU,5,AMBER,1.8,true)
	if not near.visible:
		return
	if not model.port_view:
		draw_scene()
	if grabbed=="fleet":
		var rect:=Rect2(origin,preview_cursor-origin).abs()
		overlay.draw_rect(rect,Color("#62e8d924"))
		overlay.draw_rect(rect,Color("#62e8d9"),false,1.5)


func mark(q: Vector2, title: String, col: Color, d: Vector2) -> void:
	overlay.draw_circle(q,7,Color("#101b27"))
	overlay.draw_arc(q,8,0,TAU,28,col,1.7,true)
	overlay.draw_circle(q,3,col)
	overlay.draw_line(q+d.normalized()*9,q+d,col,1,true)
	caption(q+d+Vector2(4,4),title,col,13,false,overlay)


func draw_panel_marks() -> void:
	# Markers outside the picking area belong to the chart texture. Keep
	# text and controls on the window canvas, out of the frosted background.
	if not near.is_visible_in_tree() or (not model.feed.ready):
		return
	var area := get_rect_local()
	var important := [model.pilot,model.partner,model.selected,hovered,focus]
	var dots := PackedVector2Array()
	for key in near.labels:
		var item: Dictionary = near.labels[key]
		if area.has_point(item.pos) or item.has("lagrange"):
			continue
		draw_marker(panel_marks,key,item,key in important,dots)
	draw_fleet_dots(panel_marks,dots)


func draw_marker(layer: CanvasItem, key: String, item: Dictionary, priority: bool, dots: PackedVector2Array) -> Color:
	var p: Vector2 = item.pos
	var col := AMBER if key==model.pilot else (Color("#8ad6ff") if key==model.partner else CYAN if priority else DIM)
	var marker := 2.6 if priority else 1.9
	if not model.local():
		col = model.visual_color(key,"geometry_color",col)
		var meta: Dictionary = model.feed.bodies.get(key,{}).get("visual",{})
		marker = clampf(meta.get("icon_size_px",marker*2.),3.,96.)*.5
	if item.radius<2 or priority:
		if model.fleet and item.ship and not priority:
			dots.append(p-Vector2(1.5,0.))
			dots.append(p+Vector2(1.5,0.))
		elif is_finite(model.review.time()):
			layer.draw_rect(Rect2(p-Vector2.ONE*2,Vector2.ONE*4),Color(col,.48))
		else:
			layer.draw_circle(p,marker,col,true,-1,true)
	if priority and item.radius<15:
		layer.draw_arc(p,9,0,TAU,5,col,1.6,true)
	if item.ship and (priority or item.radius>2.) and not model.docking and model.attitude(key).has("q"):
		var pose: Basis = model.basis_for(key)
		var heading: Vector3 = camera.transposed()*-pose.z
		var end := p+Vector2(heading.x,-heading.y)*maxf(18,item.radius*1.25)
		layer.draw_line(p,end,col,1.8,true)
		layer.draw_circle(end,2,col)
		if priority:
			var v: Vector3 = camera.transposed()*model.feed.display_relative(key,model.reference,true).normalized() if model.review.event_frame.is_empty() else Vector3.ZERO
			if v.is_finite():
				layer.draw_dashed_line(p,p+Vector2(v.x,-v.y)*maxf(40,item.radius*1.5),DIM,1.2,5,true)
	return col


func draw_fleet_dots(layer: CanvasItem, dots: PackedVector2Array) -> void:
	if not dots.is_empty():
		layer.draw_multiline(dots,Color(DIM,.48) if is_finite(model.review.time()) else DIM,2.)


func draw_scene() -> void:
	boxes_for_hits.clear()
	node_hits.clear()
	preview_hits.clear()
	hits.clear()
	pick_cells.clear()
	large_disks.clear()
	var used := {}
	var dots := PackedVector2Array()
	var shift: PackedFloat64Array = model.plot.zero_shift if model.plot.active() and model.plot.rotating else near.reference_shift
	var review = model.review
	var important := [model.pilot,model.partner,model.selected,hovered,focus]
	var interactive := get_rect_local()
	var ring: Rect2 = sky.roll.bounds() if sky.visible else Rect2()
	var bar := pow(10,floor(log(maxf(1e-24,span*136/size.y))/log(10)))
	var base := Vector2(24,size.y-27)
	overlay.draw_line(base,base+Vector2(bar*size.y/span,0),DIM,2)
	caption(base-Vector2(0,9),Solar.distance(bar,model.feed.metric),DIM,13,false,overlay)
	if model.plot.valid:
		near.geometry.annotate(self)
	elif model.orbit_window.turns and model.feed.replay.is_empty():
		caption(Vector2(24,size.y-63),model.orbit_window.caption(),DIM,13,false,overlay)
	for key in near.labels:
		var item: Dictionary = near.labels[key]
		var p: Vector2 = item.pos
		var priority: bool = key in important
		if not interactive.has_point(p):
			continue
		hits[key] = p
		if model.fleet_selection.members.has(key):
			overlay.draw_arc(p,7.,0.,TAU,12,Color("#62e8d9"),1.5,true)
		if item.radius>30.:
			large_disks.append(key)
		if item.ship and not priority and item.radius<2:
			var cell := Vector2i(p/12.)
			if used.has(cell):
				used[cell].append(key)
				continue
			used[cell] = [key]
		if item.has("lagrange"):
			var ink := Color("#95f2d4") if key!=model.reference else Color("#ffd78c")
			var center := p
			if item.crowded and key!=focus:
				center += Vector2(-32,-36) if item.lagrange==1 else Vector2(32,36)
				overlay.draw_line(p,center,Color(ink,.65),1.,true)
				boxes_for_hits[key] = Rect2(center-Vector2(13,21),Vector2(54,36))
			for j in 4:
				var dir := Vector2.RIGHT.rotated(j*PI*.5)
				overlay.draw_line(center+dir*6.,center+dir*13.,ink,1.5,true)
				overlay.draw_line(center+dir*6.,center+dir.orthogonal()*6.,ink,1.6,true)
			if priority or key==model.reference:
				overlay.draw_arc(center,16.,0,TAU,40,ink,1.,true)
			var pos := center+Vector2(15,-9)
			caption(pos,"L%d"%item.lagrange,ink,15,false,overlay)
			if center==p:
				boxes_for_hits[key] = Rect2(pos-Vector2(0,16),Vector2(28,20))
			continue
		var col := draw_marker(overlay,key,item,priority,dots)
		if item.ship and not priority and (not density or boxes_for_hits.size()>=MAX_NAMES):
			continue
		var pos := p+Vector2(12,27 if key==model.pilot else -20 if priority else 18)
		if item.ship and item.radius>48. and priority:
			# Leave the hull unobstructed when inspecting newly loaded geometry.
			pos.y = minf(size.y-46.,p.y+item.radius+20.)
		var title := str(item.name).left(20)
		var box := Rect2(pos-Vector2(0,14),Vector2(get_theme_default_font().get_string_size(title,HORIZONTAL_ALIGNMENT_LEFT,-1,14).x,20))
		if ring.has_area() and ring.intersects(box):
			if not priority:
				continue
			pos.x = ring.position.x-box.size.x if ring.position.x>box.size.x else ring.end.x
			box.position.x = pos.x
		if not priority and boxes_for_hits.values().any(func(b): return b.intersects(box)):
			continue
		boxes_for_hits[key] = box
		caption(pos,title,col,14,false,overlay)
	draw_fleet_dots(overlay,dots)
	var counts := 0
	for cell in used:
		if used[cell].size()>1 and not ring.has_point(hits[used[cell][0]]):
			caption(hits[used[cell][0]]+Vector2(5,14),"+%d"%(used[cell].size()-1),DIM,13,false,overlay)
			counts += 1
			if counts>=MAX_COUNTS:
				break
	if not review.event_frame.is_empty():

		return
	var node_branch:="base" if review.draft.is_empty() else "draft"
	for n in review.nodes:
		if not review.show_future or not review.line_enabled(model,model.pilot):
			break
		if n.get("body_id",model.pilot) != model.pilot:
			continue
		for edge in [0.,float(n.get("duration_s",0))]:
			if not n.has("time_s"):
				continue
			var t: float = n.time_s+edge
			if t<model.feed.display_clock:
				continue
			var point: Vector3 = near.sample_point(model.pilot,t,"left",node_branch)
			if point.is_finite():
				var p: Vector2 = near.anchor(point)
				if get_rect_local().has_point(p):
					node_hits.append({"time":t,"point":p,"branch":node_branch,"id":model.pilot,"lap":0})
					mark(p,n.get("node_id",Catalog.t("节点"))+(Catalog.t(" 结束") if edge>0 else ""),AMBER,Vector2(-30,35))
			if n.get("duration_s",0)==0:
				break
	if is_finite(review.time()):
		var samples: Dictionary = review.sample_scene(model,review.branch,review.time(),shift)
		for id in samples:
			var p: Vector2 = near.track_anchor(samples[id].p)
			if get_rect_local().has_point(p):
				var big: bool = id in important or review.watched.has(id)
				if model.engagement and is_finite(review.pinned) and not is_finite(review.hover) and model.is_ship(id):
					preview_hits[id] = p
				overlay.draw_arc(p,7 if big else 3,0,TAU,18,AMBER if big else DIM,1.5,true)
				if big:
					caption(p+Vector2(10,16),id,AMBER,13,false,overlay)
		var branch_name: String = {"draft":Catalog.t("执行预览"),"ideal":Catalog.t("理想轨道")}.get(review.branch,
			Catalog.t("已确认路线") if review.draft.is_empty() and not review.nodes.is_empty() else Catalog.t("原轨迹"))
		caption(Vector2(size.x*.5,86),"T+%.3f s    Δt %+.2f s   ·   %s   %s"%[review.time(),review.time()-model.feed.clock,branch_name,Catalog.t("前") if review.side=="left" else Catalog.t("后")],AMBER,15,true,overlay)
		if model.plot.valid and not is_finite(review.hover) and not review.shows_live_time(model.feed):
			caption(Vector2(size.x*.5,107),Catalog.t("预览仅标记位置  ·  点「返回当前」查看船模"),DIM,13,true,overlay)


func objects_at(p: Vector2, disk := true) -> Array:
	if not get_rect_local().has_point(p):
		return []
	var found := []
	var disks := []
	if disk and model.engagement and is_finite(model.review.pinned) and not is_finite(model.review.hover):
		for id in preview_hits:
			if p.distance_to(preview_hits[id])<=9.:
				found.append(id)
	if pick_cells.is_empty():
		for key in hits:
			var cell:=Vector2i(hits[key]/30.)
			if not pick_cells.has(cell):
				pick_cells[cell]=[]
			pick_cells[cell].append(key)
	var bucket := Vector2i(p/30.)
	var nearby := {}
	for x in range(bucket.x-1,bucket.x+2):
		for y in range(bucket.y-1,bucket.y+2):
			for key in pick_cells.get(Vector2i(x,y),[]):
				nearby[key] = true
	for key in boxes_for_hits:
		if boxes_for_hits[key].has_point(p):
			nearby[key] = true
	for key in large_disks:
		nearby[key] = true
	for key in nearby:
		if not hits.has(key):
			continue
		var radius: float = near.labels.get(key,{}).get("radius",0.)
		if p.distance_to(hits[key])<=9. or boxes_for_hits.get(key,Rect2()).has_point(p):
			if not found.has(key):
				found.append(key)
		elif p.distance_to(hits[key])<=radius and model.is_ship(key):
			disks.append(key)
	if disk and found.is_empty() and disks.is_empty() and near.visible:
		var body: String = near.surface_at(p)
		if body!="":
			disks.append(body)
	return disks if found.is_empty() else found


func find_time(p: Vector2, dragging := false) -> bool:
	var review = model.review
	if not review.event_frame.is_empty():
		return false
	if not dragging and not objects_at(p,false).is_empty():
		return false
	var result := []
	for node in node_hits:
		if dragging and (node.id!=review.sticky.get("id") or node.branch!=review.sticky.get("branch")):
			continue
		if p.distance_to(node.point)<13.:
			result.append(node)
	if result.is_empty():
		var paths: Array = near.pick_paths
		if dragging:
			paths = paths.filter(func(g): return g.id==review.sticky.get("id") and g.branch==review.sticky.get("branch"))
		result = Sampling.pick(paths,p,near.track_anchor,review.sticky,24. if dragging else 7.)
	if result.is_empty():
		return false
	review.hover = result[0].time
	review.side = result[0].get("side","left")
	review.branch = result[0].branch
	review.sticky = result[0]
	review.candidates = result
	cursor_changed.emit()
	overlay.queue_redraw()
	return true


func release_hover() -> void:
	if model and grabbed!="time" and is_finite(model.review.hover):
		model.review.leave()
		cursor_changed.emit()
		overlay.queue_redraw()


func cancel_pointer() -> void:
	if grabbed=="node" and planner:
		planner.finish_drag(true)
	preview_cursor = Vector2.INF
	sky.clear_pointer()
	if grabbed=="roll":
		sky.roll.clear()
		sky.queue_redraw()
	grabbed = ""
	overlay.queue_redraw()
	release_hover()


func preview_modifier(held: bool) -> void:
	if not held:
		if grabbed=="time":
			grabbed = ""
		release_hover()
	elif grabbed=="" and not sky.alt and preview_cursor.is_finite():
		if not find_time(preview_cursor):
			release_hover()


func sky_modifier(held: bool, shift := false) -> void:
	if not sky.visible:
		return
	if held and grabbed=="":
		release_hover()
		if not sky.cursor.is_finite() and get_viewport().gui_get_hovered_control()==self:
			sky.cursor = get_local_mouse_position()
	if not held and grabbed=="snap":
		grabbed = ""
	sky.preview(sky.cursor,held and grabbed in ["","snap"] and not (grabbed=="snap" and moved),shift)


func _gui_input(e: InputEvent) -> void:
	if grabbed=="node":
		if e is InputEventMouseMotion:
			if e.button_mask&MOUSE_BUTTON_MASK_LEFT:
				planner.drag_pixels(e.relative.dot(planner.gizmo.direction),e.shift_pressed)
			else:
				planner.finish_drag(true)
		elif e is InputEventMouseButton:
			if e.button_index==MOUSE_BUTTON_RIGHT and e.pressed:
				planner.finish_drag(true)
			elif e.button_index==MOUSE_BUTTON_LEFT and not e.pressed:
				planner.finish_drag()
		accept_event()
		return
	if e is InputEventMouse:
		preview_cursor = e.position
	if grabbed=="fleet":
		if e is InputEventMouseMotion:
			overlay.queue_redraw()
		elif e is InputEventMouseButton and not e.pressed and e.button_index==MOUSE_BUTTON_LEFT:
			grabbed=""
			var box:=Rect2(origin,e.position-origin).abs()
			if origin.distance_to(e.position)<=5.:
				var candidates:=objects_at(e.position).filter(func(id):return model.ships.has(id))
				if not candidates.is_empty():
					candidates.sort_custom(func(a,b):return hits.get(a,Vector2.INF).distance_squared_to(e.position)<hits.get(b,Vector2.INF).distance_squared_to(e.position))
					fleet_picked.emit([candidates.front()],true)
			else:
				var ids:Array=[]
				for id in hits:
					if model.ships.has(id) and box.has_point(hits[id]):
						ids.append(id)
				fleet_picked.emit(ids,false)
			overlay.queue_redraw()
		elif e is InputEventMouseButton and e.pressed:
			cancel_pointer()
		return
	if grabbed=="roll":
		if e is InputEventMouseButton:
			if e.pressed and e.button_index==MOUSE_BUTTON_RIGHT:
				cancel_pointer()
			elif not e.pressed and e.button_index==MOUSE_BUTTON_LEFT:
				grabbed = ""
				if sky.roll.finish(model,e.position,e.shift_pressed):
					edited.emit()
				sky.queue_redraw()
		elif e is InputEventMouseMotion:
			if e.button_mask&MOUSE_BUTTON_MASK_LEFT:
				sky.roll.move_to(e.position,e.shift_pressed)
				sky.queue_redraw()
			else:
				cancel_pointer()
		return
	if e is InputEventMouseButton:
		if e.pressed and e.button_index in [MOUSE_BUTTON_WHEEL_UP,MOUSE_BUTTON_WHEEL_DOWN]:
			release_hover()
			magnify(1.2 if e.button_index==MOUSE_BUTTON_WHEEL_UP else 1/1.2)
			grabbed = ""
			return
		if e.pressed:
			if not e.shift_pressed or e.button_index!=MOUSE_BUTTON_LEFT:
				release_hover()
			origin = e.position
			moved = false
			button_down = e.button_index
			double_press = e.double_click
			if button_down==MOUSE_BUTTON_LEFT and e.ctrl_pressed and not model.port_view and not sky.visible:
				grabbed="fleet"
				return
			if button_down==MOUSE_BUTTON_LEFT and planner and planner.gizmo.start(self,planner,origin,double_press):
				release_hover()
				grabbed = "node" if planner.active_axis>=0 else ""
				accept_event()
				return
			grabbed = "rotate" if button_down==MOUSE_BUTTON_LEFT else "pan"
			if button_down==MOUSE_BUTTON_LEFT and (not model.port_view or sky.visible):
				if sky.visible and e.alt_pressed:
					release_hover()
					grabbed = "snap"
					sky.preview(origin,true,e.shift_pressed)
				elif sky.visible and not e.shift_pressed and sky.roll.begin(model,origin):
					grabbed = "roll"
					sky.queue_redraw()
				elif e.shift_pressed:
					if find_time(origin):
						grabbed = "time"
					else:
						release_hover()
				elif sky.visible:
					grabbed = "sky"
			return
		if grabbed=="" or e.button_index!=button_down:
			return
		var gesture := grabbed
		grabbed = ""
		if gesture=="time":
			if not e.shift_pressed:
				release_hover()
				return
			var review = model.review
			var candidates: Array = review.candidates
			review.pin(review.time(),review.side,review.branch)
			review.candidates = candidates
			cursor_changed.emit()
			overlay.queue_redraw()
			return
		if moved or origin.distance_to(e.position)>5 or button_down==MOUSE_BUTTON_MIDDLE:
			return
		if gesture=="snap":
			if sky.visible and e.alt_pressed:
				sky.point(e.position,true,e.shift_pressed)
			return
		var ids := objects_at(e.position)
		if gesture=="rotate" and not sky.visible and button_down==MOUSE_BUTTON_LEFT and pick_extension.is_valid():
			if pick_extension.call(e.position,double_press):
				accept_event()
				return
		if gesture=="sky" and sky.visible and ids.is_empty() and not double_press and sky.can_aim():
			sky.point(e.position,false)
			return
		if (ids.size()>1 or button_down==MOUSE_BUTTON_RIGHT):
			actions.emit(ids,e.global_position,button_down==MOUSE_BUTTON_RIGHT)
		elif double_press and not ids.is_empty():
			if str(ids[0]).begins_with("@"):
				go_to("pair")
			else:
				focus_on(ids[0])
		else:
			picked.emit("" if ids.is_empty() else ids[0])
	elif e is InputEventMouseMotion:
		if e.button_mask==0:
			grabbed = ""
			if sky.visible:
				if e.alt_pressed:
					release_hover()
				sky.preview(e.position,e.alt_pressed,e.shift_pressed)
				if e.alt_pressed:
					return
			var ids := objects_at(e.position,false)
			var key := str(ids.front()) if not ids.is_empty() else ""
			if hovered!=key:
				hovered = key
				overlay.queue_redraw()
			if not e.shift_pressed or e.alt_pressed or not find_time(e.position):
				release_hover()
			return
		if grabbed=="":
			return
		moved = moved or origin.distance_to(e.position)>5
		if not moved:
			return
		match grabbed:
			"rotate","sky","snap":
				if sky.visible:
					sky.clear_pointer()
				turn(e.relative)
				return
			"pan": pan += e.relative
			"time":
				if e.shift_pressed:
					find_time(e.position,true)
				else:
					grabbed = ""
					release_hover()
				return
		refresh()
