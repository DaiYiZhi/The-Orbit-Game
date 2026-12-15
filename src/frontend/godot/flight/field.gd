extends Control
const Geo = preload("res://flight/geometry.gd")
const Cube = preload("res://flight/cube.gd")
const Near = preload("res://flight/proximity.gd")
const CYAN := Color("#edf0ed")
const AMBER := Color("#ff995b")
const DIM := Color("#bcc6d0")
const DEG := PI/180
signal edited
signal picked(id: String)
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
const Sampling = preload("res://flight/sampling.gd")
const Solar = preload("res://flight/solar.gd")
var model
var planner
var gizmo = preload("res://flight/node_gizmo.gd").new()
var cube = Cube.new()
var near = preload("res://flight/chart.gd").new()
var panel_marks := Node2D.new()
var sky = preload("res://flight/sky.gd").new()
var overlay := Control.new()
var guide_switch := Button.new()
var integrated_switch := Button.new()
var show_guide_switch := true
var camera := Basis.IDENTITY
var zoom := 1.0
var pan := Vector2.ZERO
var span := 0.0
var goal := 0.0
var last_view := Basis.IDENTITY
var exterior_view := Basis.IDENTITY
var focus := ""
var hits := {}
var controls := {}
var grabbed := ""
var track_pair := false
var follow_axes := Basis.IDENTITY
var follow_origin := ""
var miniature = Near.new()
var last_hull := {}
var last_pose := Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO)
var pair_zoom := 1.
var pick_cells := {}
var large_disks := []
const MAX_NAMES := 48
const MAX_COUNTS := 32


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
	set_guides(2)
	guide_switch.tooltip_text = "默认只看数值积分预测。可额外显示全部或关注对象的瞬时二体椭圆作对照。"
	guide_switch.pressed.connect(cycle_guides)
	guide_switch.hide()
	integrated_switch.focus_mode = Control.FOCUS_NONE
	integrated_switch.tooltip_text = "显示以当前主星为参考的积分预测。关注只保留勾选、选中或接管的轨迹。"
	integrated_switch.pressed.connect(func():
		set_context(not near.context_paths.enabled)
		refresh())
	set_context(true)
	integrated_switch.hide()


func set_context(enabled: bool) -> void:
	near.context_paths.enabled = enabled
	integrated_switch.text = "积分轨迹 · "+("全部" if enabled else "关注")


func set_guides(index: int) -> void:
	near.guides.display = index
	guide_switch.text = "瞬时椭圆 · "+["全部","关注","关"][index]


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
		span = near.full_extent() if not model.live or model.feed.ready else 0.0
		if model.live and model.feed.ready:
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
	if not model.live or model.feed.metric:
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
	if model.live and old[0]!="" and not model.known(old[0]):
		model.notice.emit("原对象已离开本局")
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
	var hint: String = model.label(id)+"的预测轨迹，显示至同刻样本末端"
	if model.reference==id:
		hint += " · 当前参考系与对象相同，按 R 切到其他参考体后可查看预测"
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
		model.notice.emit("缺少有效的相对轨道平面")
		return
	remember_view()
	near.frame_pair = false
	camera = Geo.rtn(r,v)
	fly(r.length()*maxf(2.55,3.15*size.y/maxf(size.x,1.)),spec.a)
	cursor_changed.emit()


func locate_node() -> void:
	if not planner.visible or not planner.handles or model.port_view:
		return
	var node: Dictionary = planner.nodes[planner.focus_index]
	var feed = model.feed
	var preview: bool = not planner.draft_tracks.is_empty()
	var branch: String = planner.handle_branch()
	var tracks: Dictionary = model.review.tracks_for(feed,branch,model.reference)
	var t: float = planner.node_times.get(node.id,feed.clock+planner.library.delay+node.start_s)
	if model.plot.valid:
		var q: PackedFloat64Array = model.plot.sample(model,planner.pilot,t,"left",branch)
		if q.is_empty() or (planner.focus_index>0 and not planner.node_times.has(node.id)):
			model.notice.emit("缺少这个时刻的相对轨迹，请先完整预览")
			return
		remember_view()
		near.frame_pair = false
		fly(maxf(50.,Vector3(q[0],q[1],q[2]).length()*3.6),model.plot.anchor)
		return
	var sample := Sampling.relative(tracks,planner.pilot,model.reference,t,"left",
			1. if preview else feed.scale,feed.inertial_shift)
	if sample.is_empty() or (planner.focus_index>0 and not planner.node_times.has(node.id)):
		model.notice.emit("缺少这个时刻的轨迹，请先完整预览")
		return
	var parent: String = model.primary(planner.pilot)
	var point := Sampling.translated(sample,[],1.,feed.displacement(model.reference,parent,false,true))
	remember_view()
	if not point.is_zero_approx():
		camera = Geo.look(point,Vector3.BACK,Vector3.UP)
	near.frame_pair = false
	fly(maxf(near.local_extent(parent),point.length()*2.6),parent)
	overlay.queue_redraw()


func go_to(place: String) -> void:
	near.model = model
	if place=="pair" and model.live and not model.pair_ready():
		model.notice.emit("请先选择本船和比较船")
		return
	if place in ["all","pair","port"]:
		remember_view()
	near.frame_pair = place=="pair" and model.live
	match place:
		"all":
			fly(near.full_extent(),"sun" if model.live and model.feed.slots.has("sun") else "")
		"earth": fly(1.15e9)
		"orbit": fly(near.local_extent(model.selected if model.live else ""))
		"pair":
			fly(near.pair_extent())
		"port":
			external()
			camera = Geo.look(model.port_frame.x,model.port_frame.y,model.port_frame.z)
			fly(maxf(.20,model.tip().length()*3.0))


func _process(dt: float) -> void:
	if model == null or span<=0 or goal<=0 or span==goal:
		return
	var remaining := log(goal/span)
	var step := minf(absf(remaining),minf(14.0,absf(remaining)*12.0)*dt)
	if absf(remaining)<.002:
		span = goal
	else:
		span *= exp(signf(remaining)*step)
	refresh()


func locate() -> void:
	if not model.live:
		go_to("pair")
	elif model.feed.ready and model.selected!="":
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


func refresh() -> void:
	if not is_node_ready() or model == null or not is_visible_in_tree():
		return
	var ready: bool = not model.live or model.feed.ready
	guide_switch.visible = ready and show_guide_switch and model.local() and not model.plot.rotating
	integrated_switch.visible = guide_switch.visible and model.world_ids.has(model.reference)
	if integrated_switch.visible and near.context_paths.enabled:
		integrated_switch.text = "积分轨迹 · "+("已订阅" if model.fleet else "全部")
	var port: bool = model.port_view and not model.live
	near.model = model
	near.visible = ready
	if near.visible:
		if model.live:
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
			focus = model.feed.info.get("scene",{}).get("focus",model.reference) if model.live else ""
			span = near.local_extent(focus) if focus!="" else near.full_extent()
			goal = span
		if port:
			camera = model.body()
		else:
			exterior_view = camera
		near.pair_only = track_pair and near.frame_pair
		near.planner = planner
		near.present(model,camera,span,pan,focus,zoom)
		panel_marks.visible = near.under_panels
		if near.under_panels and near.render_rect.has_area():
			panel_marks.scale = Vector2(near.viewport.size)/near.render_rect.size
			panel_marks.position = -near.render_rect.position*panel_marks.scale
			panel_marks.queue_redraw()
	if sky.visible:
		sky.refresh()
	miniature.visible = ready and not port and (not model.plot.active() or model.review.shows_live_time(model.feed)) and not (model.docking and not model.live) and (not model.live or not model.attitude(model.subject()).is_empty())
	if miniature.visible:
		var pose: Basis = model.body()
		var hull: Dictionary = model.hull_for(model.subject())
		if pose != last_pose or last_view != camera or hull!=last_hull:
			last_pose = pose
			last_view = camera
			last_hull = hull
			miniature.show_attitude(pose,pose,hull)
	cube.axes = model.plot.axes if model.plot.valid else model.axes()
	cube.camera = camera
	cube.orbital = model.plot.rotating if model.plot.valid else (not model.port_view and not model.inertial and model.node_frame().determinant()>.5)
	cube.queue_redraw()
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
	controls.clear()
	if not model or size.x<2:
		return
	draw_rect(near.render_bounds(),Color("#05070a"))
	if model.live and not model.feed.ready:
		caption(size*.5,"正在连接会话…",DIM,17,true)


func draw_overlay() -> void:
	if not model:
		return
	if miniature.visible:
		var center: Vector2 = miniature.position+miniature.size*.5
		caption(center+Vector2(0,75),"尾视   ↑ 舰背    右舷 →",CYAN,13,true,overlay)
		var event: Dictionary = model.review.event_frame
		if event.get("kind","")=="hit" and event.get("body_id","")==model.subject():
			var faces := {"port":Vector2.LEFT,"starboard":Vector2.RIGHT,"dorsal":Vector2.UP,"ventral":Vector2.DOWN}
			var face: String = event.get("hit_face","")
			if faces.has(face):
				var hit: Vector2 = center+faces[face]*45.
				overlay.draw_arc(hit,9,0,TAU,5,AMBER,2.,true)
		if model.live and model.pair_ready() and event.is_empty() and not is_finite(model.review.time()):
			var local: Vector3 = model.body().transposed()*model.feed.display_relative(model.partner,model.subject()).normalized()
			var p := center+Vector2(local.x,-local.y)*42.
			overlay.draw_arc(p,6,0,TAU,5,AMBER,1.8,true)
	if not near.visible:
		return
	if not model.port_view or model.live:
		draw_map_labels()
	if not model.docking:
		return
	var mid := size*.5
	if not model.live and model.port_view:
		var mark: Vector2 = near.screen_point(near.camera_position(Vector3.ZERO))
		for i in 4:
			var axis := Vector2.RIGHT.rotated(i*PI/2)
			overlay.draw_line(mid+axis*11,mid+axis*57,CYAN,1.8,true)
			for j in range(-15,16,3):
				var u := axis.rotated(j*DEG)
				overlay.draw_line(mid+u*size.y*.35,mid+u*(size.y*.35+(12 if j==0 else 5)),CYAN,1,true)
		overlay.draw_arc(mid,11,0,TAU,48,CYAN,1.7,true)
		if mark.is_finite():
			overlay.draw_dashed_line(mid,mark,AMBER,1,4,true)
			overlay.draw_arc(mark,9,0,TAU,5,AMBER,2,true)
		caption(Vector2(mid.x,size.y-32),"＋ 本船轴线      ◇ 目标接口中心",DIM,13,true,overlay)
	if not model.live:
		var p: Vector3 = model.tip()
		var center := Vector2(98,size.y-150)
		var range_m := maxf(.005,Vector2(p.x,p.y).length()*1.25)
		range_m = pow(2,ceil(log(range_m)/log(2)))
		overlay.draw_rect(Rect2(center-Vector2(80,90),Vector2(160,176)),Color("#080c10ed"))
		for i in range(1,5):
			overlay.draw_arc(center,i*14,0,TAU,64,Color("#596270"),1,true)
		for dir in [Vector2.RIGHT,Vector2.UP]:
			overlay.draw_line(center-dir*62,center+dir*62,DIM,1)
		var spot := center+Vector2(p.x,-p.y)*56/range_m
		overlay.draw_line(center,spot,AMBER,1.3,true)
		var drift := Vector2(model.velocity.x,-model.velocity.y)*280/range_m
		overlay.draw_line(spot,center+(spot-center+drift).limit_length(62),CYAN,1.5,true)
		overlay.draw_circle(spot,4,AMBER,true,-1,true)
		caption(center+Vector2(0,-68),"接口偏移  ±%.1f mm"%(range_m*1000),CYAN,12,true,overlay)
		caption(center+Vector2(0,78),"横向 %.1f mm"%(Vector2(p.x,p.y).length()*1000),DIM,13,true,overlay)


func mark(q: Vector2, title: String, col: Color, d: Vector2) -> void:
	overlay.draw_circle(q,7,Color("#101b27"))
	overlay.draw_arc(q,8,0,TAU,28,col,1.7,true)
	overlay.draw_circle(q,3,col)
	overlay.draw_line(q+d.normalized()*9,q+d,col,1,true)
	caption(q+d+Vector2(4,4),title,col,13,false,overlay)


func draw_panel_marks() -> void:
	# Markers outside the picking area belong to the chart texture. Keep
	# text and controls on the window canvas, out of the frosted background.
	if not near.is_visible_in_tree() or (model.live and not model.feed.ready):
		return
	var area := get_rect_local()
	var important := [model.pilot,model.partner,model.selected,hovered,focus]
	var dots := PackedVector2Array()
	for key in near.labels:
		var item: Dictionary = near.labels[key]
		if area.has_point(item.pos) or item.has("lagrange"):
			continue
		if model.live:
			draw_marker(panel_marks,key,item,key in important,dots)
		else:
			draw_practice_dot(panel_marks,key,item)
	draw_fleet_dots(panel_marks,dots)


func draw_practice_dot(layer: CanvasItem, key: String, item: Dictionary) -> void:
	if item.radius<2:
		var c := Color("#ffcb80") if key=="sun" or key=="@target" else (CYAN if item.ship else DIM)
		if key=="sun":
			layer.draw_circle(item.pos,10,Color(c,.17),true,-1,true)
		layer.draw_circle(item.pos,4 if key=="sun" else 2,c,true,-1,true)


func draw_map_labels() -> void:
	if model.live:
		draw_scene()
		return
	var anchors: Dictionary = near.labels
	var own_key := "@own"
	var other := "@target"
	var pin: Vector2 = anchors.get(own_key,{}).get("pos",Vector2.INF)
	var boxes := [Rect2(0,0,206,68),Rect2(size.x-156,0,156,196)]
	var bar := pow(10,floor(log(maxf(1e-24,span*136/size.y))/log(10)))
	if bar*size.y/span<28.0:
		bar *= 2
	var base := Vector2(size.x-150,size.y-22)
	overlay.draw_line(base,base+Vector2(bar*size.y/span,0),DIM,1.8)
	caption(base-Vector2(0,7),Solar.distance(bar,true),DIM,12,false,overlay)
	caption(Vector2(size.x*.5,size.y-21),"视野高度   "+Solar.distance(span,true),DIM,13,true,overlay)
	for key in anchors:
		var item: Dictionary = anchors[key]
		var q: Vector2 = item.pos
		var c := Color("#ffcb80") if key=="sun" or key==other else (CYAN if item.ship else DIM)
		if not get_rect_local().has_point(q):
			continue
		draw_practice_dot(overlay,key,item)
		hits[key] = q
		if key==own_key or (key==other and pin.distance_to(q)<30):
			continue
		if not item.ship and not Solar.NAMES.has(key) and span>2e10:
			continue
		var pos := q+Vector2(9,15)
		if item.radius>36:
			pos = q+Vector2(0,minf(item.radius*.55,80))
		var rect := Rect2(pos-Vector2(0,14),Vector2(maxi(54,item.name.length()*10),21))
		if key=="sun" and item.radius<2:
			caption(q+Vector2(12,24),str(item.name),AMBER,13,false,overlay)
			continue
		if boxes.any(func(b): return b.intersects(rect)) or (pin.distance_to(q)<90 and key!=other):
			continue
		boxes.append(rect)
		caption(pos,str(item.name).left(18),c,13,item.radius>36,overlay)
	if get_rect_local().has_point(pin):
		var own: Dictionary = anchors[own_key]
		if own.radius<12:
			var title := str(own.name)
			if anchors.has(other) and anchors[other].pos.distance_to(pin)<30:
				title += "  +  "+str(anchors[other].name)
			mark(pin,title,CYAN,Vector2(23,-35))
		else:
			caption(pin+Vector2(10,-minf(own.radius+16,104)),str(own.name),CYAN,13,true,overlay)
	if near.node_pos.is_finite():
		var node: Vector2 = near.anchor(near.node_pos)
		if get_rect_local().has_point(node) and pin.distance_to(node)>12:
			controls.node = node
			mark(node,"N01  +%d s"%model.offset,AMBER,Vector2(29,36))
			var v: Vector3 = camera.transposed()*model.burn_world()
			var end: Vector2 = node+Vector2(v.x,-v.y)*(.28*model.delta+38)
			overlay.draw_line(node,end,AMBER,2,true)
			overlay.draw_circle(end,3,AMBER)
			if near.apoapsis.is_finite():
				var ap: Vector2 = near.anchor(near.apoapsis)
				if get_rect_local().grow(-55).has_point(ap) and ap.distance_to(node)>110:
					mark(ap,"远月点  %.0f km"%(model.example.ap/1000),AMBER,Vector2(16,-30))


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
		var bucket := Vector2i(p/30.)
		if not pick_cells.has(bucket):
			pick_cells[bucket] = []
		pick_cells[bucket].append(key)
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
		gizmo.hits.clear()
		return
	for n in review.nodes:
		if n.get("body_id",model.pilot) != model.pilot:
			continue
		for edge in [0.,float(n.get("duration_s",0))]:
			if not n.has("time_s"):
				continue
			var t: float = n.time_s+edge
			var point: Vector3 = near.sample_point(model.pilot,t,"left","draft")
			if point.is_finite():
				var p: Vector2 = near.anchor(point)
				if get_rect_local().has_point(p):
					node_hits.append({"time":t,"point":p,"branch":"draft","id":model.pilot,"lap":0})
					mark(p,n.get("node_id","节点")+(" 结束" if edge>0 else ""),AMBER,Vector2(-30,35))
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
		var branch_name: String = {"draft":"执行预览","ideal":"理想轨道"}.get(review.branch,"原轨迹")
		caption(Vector2(size.x*.5,86),"T+%.3f s    Δt %+.2f s   ·   %s   %s"%[review.time(),review.time()-model.feed.clock,branch_name,"前" if review.side=="left" else "后"],AMBER,15,true,overlay)
		if model.plot.valid and not is_finite(review.hover) and not review.shows_live_time(model.feed):
			caption(Vector2(size.x*.5,107),"预览仅标记位置  ·  点「返回当前」查看船模",DIM,13,true,overlay)
	if planner:
		gizmo.paint(self,planner)


func objects_at(p: Vector2, disk := true) -> Array:
	if not get_rect_local().has_point(p):
		return []
	var found := []
	var disks := []
	if disk and model.engagement and is_finite(model.review.pinned) and not is_finite(model.review.hover):
		for id in preview_hits:
			if p.distance_to(preview_hits[id])<=9.:
				found.append(id)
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
	preview_cursor = Vector2.INF
	sky.clear_pointer()
	if grabbed=="handle":
		gizmo.finish(true)
	elif grabbed=="roll":
		sky.roll.clear()
		sky.queue_redraw()
	grabbed = ""
	release_hover()


func preview_modifier(held: bool) -> void:
	if not model.live:
		return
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
	if e is InputEventMouse:
		preview_cursor = e.position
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
		if grabbed=="handle":
			if e.pressed and e.button_index==MOUSE_BUTTON_RIGHT:
				gizmo.finish(true)
				grabbed = ""
			elif not e.pressed and e.button_index==MOUSE_BUTTON_LEFT:
				gizmo.finish()
				grabbed = ""
			return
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
			grabbed = "rotate" if button_down==MOUSE_BUTTON_LEFT else "pan"
			if button_down==MOUSE_BUTTON_LEFT and (not model.port_view or sky.visible):
				if model.live and planner and planner.visible and gizmo.start(origin):
					grabbed = "handle"
					release_hover()
				elif sky.visible and e.alt_pressed:
					release_hover()
					grabbed = "snap"
					sky.preview(origin,true,e.shift_pressed)
				elif sky.visible and not e.shift_pressed and sky.roll.begin(model,origin):
					grabbed = "roll"
					sky.queue_redraw()
				elif model.live and e.shift_pressed:
					if find_time(origin):
						grabbed = "time"
					else:
						release_hover()
				elif not model.live and controls.has("node") and origin.distance_to(controls.node)<20:
					grabbed = "node"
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
		if gesture=="sky" and sky.visible and ids.is_empty() and not double_press and sky.can_aim():
			sky.point(e.position,false)
			return
		if model.live and (ids.size()>1 or button_down==MOUSE_BUTTON_RIGHT):
			actions.emit(ids,e.global_position,button_down==MOUSE_BUTTON_RIGHT)
		elif double_press and not ids.is_empty():
			if str(ids[0]).begins_with("@"):
				go_to("pair")
			else:
				focus_on(ids[0])
		elif model.live:
			picked.emit("" if ids.is_empty() else ids[0])
	elif e is InputEventMouseMotion:
		if grabbed=="handle":
			if e.button_mask&MOUSE_BUTTON_MASK_LEFT:
				gizmo.move_by(e.relative,e.shift_pressed)
			else:
				gizmo.finish()
				grabbed = ""
			return
		if e.button_mask==0:
			grabbed = ""
			if sky.visible:
				if e.alt_pressed:
					release_hover()
				sky.preview(e.position,e.alt_pressed,e.shift_pressed)
				if e.alt_pressed:
					return
			if model.live:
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
			"node":
				var earth: bool = model.previous_ref=="earth"
				var points: PackedVector2Array = near.ring_screen
				var best := INF
				for i in points.size():
					var t := (11100.0 if earth else TAU/Geo.RATE)*i/400
					if t>3600:
						break
					var d: float = e.position.distance_to(points[i])
					if d<best:
						best = d
						model.offset = round(t)
				model.refresh_example()
				edited.emit()
		refresh()
