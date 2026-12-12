extends Control
const Geo = preload("res://flight/geometry.gd")
const Cube = preload("res://flight/cube.gd")
const Near = preload("res://flight/proximity.gd")
const CYAN := Color("#edf0ed")
const AMBER := Color("#ff753d")
const DIM := Color("#9ec3d3")
const DEG := PI/180
signal edited
signal picked(id: String)
signal actions(ids: Array, at: Vector2, right: bool)
signal cursor_changed
signal aimed(direction: Vector3)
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
var node_hits := []
var align_point := Vector2.INF
const Sampling = preload("res://flight/sampling.gd")
const Solar = preload("res://flight/solar.gd")
var model
var planner
var gizmo = preload("res://flight/node_gizmo.gd").new()
var cube = Cube.new()
var near = preload("res://flight/chart.gd").new()
var overlay := Control.new()
var guide_switch := Button.new()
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
var cameras := {}
var miniature = Near.new()
var current_view := ""
var last_pose := Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO)
var pair_zoom := 1.
var pick_cells := {}
var large_disks := []
const MAX_NAMES := 48
const MAX_COUNTS := 32


func _ready() -> void:
	clip_contents = true
	mouse_exited.connect(release_hover)
	mouse_default_cursor_shape = Control.CURSOR_DRAG
	resized.connect(func(): refresh.call_deferred())
	add_child(near)
	near.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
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
	add_child(guide_switch)
	guide_switch.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	guide_switch.offset_left = -151
	guide_switch.offset_right = -14
	guide_switch.offset_top = 196
	guide_switch.offset_bottom = 228
	guide_switch.focus_mode = Control.FOCUS_NONE
	set_guides(0)
	guide_switch.tooltip_text = "按当前状态计算绕主星的瞬时椭圆，切换全部、关注或关闭。\n浅蓝亮线是数值预测，勾选列表中的轨迹可查看时间。"
	guide_switch.pressed.connect(cycle_guides)
	guide_switch.hide()


func set_guides(index: int) -> void:
	near.guides.display = index
	guide_switch.text = "参考轨道 · "+["全部","关注","关闭"][index]


func cycle_guides() -> void:
	set_guides((near.guides.display+1)%3)
	refresh()


func switch_view() -> void:
	# Preserve the map view when returning from the sky or a close inspection.
	near.frame_pair = model.mode==2
	var key := "%s:%s:%s" % [model.live,model.instance,model.mode]
	if key != current_view:
		if current_view != "":
			cameras[current_view] = [camera,zoom,pan,span,focus]
		current_view = key
		grabbed = ""
		if cameras.has(key):
			var c: Array = cameras[key]
			camera = c[0]
			zoom = c[1]
			pan = c[2]
			span = c[3]
			goal = span
			focus = c[4]
		else:
			home()
	refresh()


func home(initial_pair_zoom := 1., redraw := true) -> void:
	zoom = 1.0
	pan = Vector2.ZERO
	focus = ""
	near.model = model
	near.frame_pair = model.mode==2
	pair_zoom = initial_pair_zoom
	if model.mode == 1:
		camera = model.body() if not model.live or not model.attitude(model.subject()).is_empty() else Geo.pose(model.axes(),-20,5,7)
	elif model.mode==2 and (not model.live or model.pair_ready()):
		camera = model.axes()*Geo.look(Vector3(1,.38,.39),Vector3.UP,Vector3.BACK)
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
	if model.mode==1:
		return
	external()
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
	history.append([focus,camera,pan,span])
	if history.size()>16:
		history.pop_front()


func previous_view() -> void:
	if history.is_empty():
		return
	var old: Array = history.pop_back()
	if model.live and old[0]!="" and not model.feed.slots.has(old[0]):
		model.notice.emit("原对象已离开本局")
		return
	focus = old[0]
	camera = old[1]
	pan = old[2]
	span = old[3]
	goal = span
	near.frame_pair = false
	refresh()


func focus_on(id: String) -> void:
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
	var hint: String = model.label(id)+"绕"+model.label(parent)+"的瞬时轨道"
	if model.reference==id:
		hint += " · 当前参考系与对象相同，按 R 切到其他参考体后可查看预测"
	model.notice.emit(hint)


func locate_node() -> void:
	if not planner.visible or not planner.handles or model.mode!=0:
		return
	var node: Dictionary = planner.nodes[planner.focus_index]
	var feed = model.feed
	var preview: bool = not planner.draft_tracks.is_empty()
	var tracks: Dictionary = planner.draft_tracks if preview else feed.tracks
	var t: float = planner.node_times.get(node.id,feed.clock+node.start_s)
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
	near.frame_pair = place=="pair"
	match place:
		"all":
			remember_view()
			fly(near.full_extent(),"sun" if model.live and model.feed.slots.has("sun") else "")
		"earth": fly(1.15e9)
		"orbit": fly(near.local_extent(model.selected if model.live else ""))
		"pair": fly(near.pair_extent())
		"port":
			external()
			camera = Geo.look(model.port_frame.x,model.port_frame.y,model.port_frame.z)
			fly(maxf(.20,model.tip().length()*3.0))


func _process(dt: float) -> void:
	if model == null or model.mode==1 or span<=0 or goal<=0 or span==goal:
		return
	var remaining := log(goal/span)
	var step := minf(absf(remaining),minf(14.0,absf(remaining)*12.0)*dt)
	if absf(remaining)<.002:
		span = goal
	else:
		span *= exp(signf(remaining)*step)
	refresh()


func locate() -> void:
	if model.mode==1:
		var v: Vector3 = -model.body().z if model.edit_pose else model.burn_world()
		if not v.is_zero_approx():
			camera = Geo.look(-v,model.axes().z,model.axes().y)
	elif model.mode==2 and not model.live:
		model.port_view = true
		zoom = 1
		edited.emit()
	elif not model.live:
		go_to("pair")
	elif model.feed.ready and model.selected!="":
		focus_on(model.selected)
	refresh()


func external() -> void:
	if model.mode == 2 and model.port_view:
		model.port_view = false
		camera = exterior_view
		zoom = 1
		edited.emit()


func snap(dir: Vector3) -> void:
	external()
	var frame: Basis = model.axes()
	var up := frame.y*signf(dir.z) if absf(dir.z)>.999 else frame.z
	camera = Geo.look(frame*dir,up,frame.x)
	refresh()


func turn(delta: Vector2) -> void:
	external()
	delta *= sensitivity
	camera = (camera*Basis(Vector3.UP,-delta.x*.008)*Basis(Vector3.RIGHT,-delta.y*.008)).orthonormalized()
	refresh()


func magnify(factor: float) -> void:
	if model.mode==1 or (model.mode==2 and model.port_view):
		zoom = clampf(zoom*factor,.45,7)
	elif model.fleet and model.mode==2 and near.frame_pair and model.pair_ready():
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
	if not is_node_ready() or model == null:
		return
	var ready: bool = not model.live or model.feed.ready
	guide_switch.visible = ready and show_guide_switch and model.local() and model.mode==0
	var port: bool = model.mode==2 and model.port_view and not model.live
	near.model = model
	near.visible = model.mode!=1 and ready
	if near.visible:
		if model.fleet and model.mode==2 and near.frame_pair and model.pair_ready():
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
		near.present(model,camera,span,pan,focus,zoom)
	miniature.visible = ready and not port and (not model.live or not model.attitude(model.subject()).is_empty())
	if miniature.visible:
		var pose: Basis = model.body()
		if pose != last_pose or last_view != camera:
			last_pose = pose
			last_view = camera
			miniature.show_attitude(pose,pose)
	cube.axes = model.axes()
	cube.camera = camera
	cube.orbital = model.mode!=2 and not model.inertial and model.node_frame().determinant()>.5
	cube.queue_redraw()
	queue_redraw()
	overlay.queue_redraw()


func caption(p: Vector2, s: String, color := DIM, font_size := 13, centered := false, layer: Control = null) -> void:
	var out: Control = layer if layer else self
	var shift := Vector2(150,0) if centered else Vector2.ZERO
	var align := HORIZONTAL_ALIGNMENT_CENTER if centered else HORIZONTAL_ALIGNMENT_LEFT
	out.draw_string_outline(get_theme_default_font(),p-shift,s,align,300,font_size,3,Color("#080e17"))
	out.draw_string(get_theme_default_font(),p-shift,s,align,300,font_size,color)


func focal() -> float:
	if model.mode==1:
		return minf(size.y*.78,size.x*.425)*zoom
	return near.pixels if near.visible else size.y*1.37


func sky_point(v: Vector3) -> Vector2:
	var q := camera.transposed()*v
	if q.z>=-.035:
		return Vector2.INF
	return size*.5+Vector2(q.x,-q.y)*focal()/(-q.z)


func sky_ray(p: Vector2) -> Vector3:
	var q := (p-size*.5)/focal()
	return camera*Vector3(q.x,-q.y,-1).normalized()


func grid_line(frame: Basis, angle: int, longitude: bool) -> void:
	var limit := 90 if longitude else 180
	var col := Color("#34546b") if angle%90==0 else Color("#21364e")
	if not longitude and angle==0:
		col = Color("#548e9b")
	if model.mode==0:
		col.a = .46
	var line := PackedVector2Array()
	for i in range(-limit,limit+1,3):
		var az := (angle if longitude else i)*DEG
		var el := (i if longitude else angle)*DEG
		var p := sky_point(frame*Vector3(sin(az)*cos(el),cos(az)*cos(el),sin(el)))
		if p.is_finite():
			line.append(p)
		elif not line.is_empty():
			if line.size()>1:
				draw_polyline(line,col,1.,true)
			line.clear()
		if longitude and i==0 and model.mode==1 and get_rect_local().has_point(p):
			caption(p+Vector2(0,21),"%d°"%angle,DIM,11,true)

	if line.size()>1:
		draw_polyline(line,col,1.,true)


func get_rect_local() -> Rect2:
	return Rect2(Vector2.ZERO,size)


func _draw() -> void:
	hits.clear()
	controls.clear()
	if not model or size.x<2:
		return
	draw_rect(get_rect_local(),Color("#090c0e"))
	if model.grid and model.mode==1:
		var b: Basis = model.axes()
		for a in range(-180,180,15):
			grid_line(b,a,true)
		for a in range(-75,76,15):
			grid_line(b,a,false)
	if model.live and not model.feed.ready:
		caption(size*.5,"正在连接会话…",DIM,17,true)
		return
	match model.mode:
		1: draw_sky()
		2:
			if model.live and not model.pair_ready():
				caption(size*.5,"需要两艘有米制状态的飞船 · 可切换月轨练习",DIM,16,true)


func draw_overlay() -> void:
	if not model:
		return
	if miniature.visible:
		var center: Vector2 = miniature.position+miniature.size*.5
		caption(center+Vector2(0,75),"尾视   ↑ 舰背    右舷 →",CYAN,13,true,overlay)
		if model.live and model.pair_ready() and model.review.event_frame.is_empty():
			var local: Vector3 = model.body().transposed()*model.feed.display_relative(model.partner,model.subject()).normalized()
			var p := center+Vector2(local.x,-local.y)*42.
			overlay.draw_arc(p,6,0,TAU,5,AMBER,1.8,true)
	if not near.visible:
		return
	if not model.port_view or model.live:
		draw_map_labels()
	if model.mode!=2:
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
		var center := Vector2(98,size.y-128) if model.port_view else Vector2(size.x-105,size.y-154)
		var range_m := maxf(.005,Vector2(p.x,p.y).length()*1.25)
		range_m = pow(2,ceil(log(range_m)/log(2)))
		overlay.draw_rect(Rect2(center-Vector2(80,90),Vector2(160,176)),Color("#0c1929dc"))
		for i in range(1,5):
			overlay.draw_arc(center,i*14,0,TAU,64,Color("#44637c"),1,true)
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


func draw_map_labels() -> void:
	if model.live:
		draw_scene()
		return
	var anchors: Dictionary = near.labels
	var own_key: String = model.selected if model.live else "@own"
	var other: String = model.partner if model.live else "@target"
	var pin: Vector2 = anchors.get(own_key,{}).get("pos",Vector2.INF)
	var boxes := [Rect2(0,0,206,196),Rect2(size.x-156,0,156,196)]
	var m: bool = not model.live or model.feed.metric
	var bar := pow(10,floor(log(maxf(1e-24,span*136/size.y))/log(10)))
	if bar*size.y/span<28.0:
		bar *= 2
	var base := Vector2(size.x-150,size.y-22)
	overlay.draw_line(base,base+Vector2(bar*size.y/span,0),DIM,1.8)
	caption(base-Vector2(0,7),Solar.distance(bar,m),DIM,12,false,overlay)
	caption(Vector2(size.x*.5,size.y-21),"视野高度   "+Solar.distance(span,m),DIM,13,true,overlay)
	for key in anchors:
		var item: Dictionary = anchors[key]
		var q: Vector2 = item.pos
		var c := Color("#ffcb80") if key=="sun" or key==other else (CYAN if item.ship else DIM)
		hits[key] = q
		if item.radius<2:
			if key=="sun":
				overlay.draw_circle(q,10,Color(c,.17),true,-1,true)
			overlay.draw_circle(q,4 if key=="sun" else 2,c,true,-1,true)
		if key==own_key or (key==other and pin.distance_to(q)<30):
			continue
		if not model.live and not item.ship and not Solar.NAMES.has(key) and span>2e10:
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
	if pin.is_finite():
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
			if not model.live:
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


func draw_sky() -> void:
	var frame: Basis = model.axes()
	var mid := size*.5
	var names := ["径向外","顺轨","法向","径向内","逆轨","负法向"]
	var r: Vector3 = model.feed.display_relative(model.subject(),model.reference) if model.live else Geo.orbit(model.offset).x*Geo.RADIUS
	var radius: float = model.radius(model.reference) if model.live else Geo.MOON
	if radius>0 and r.length()>radius:
		var normal := -r.normalized()
		var side := normal.cross(Vector3.UP if absf(normal.y)<.98 else Vector3.RIGHT).normalized()
		var edge := normal.rotated(side,asin(radius/r.length()))
		var last := Vector2.INF
		for i in 241:
			var limb := sky_point(edge.rotated(normal,i*TAU/240))
			if limb.is_finite() and last.is_finite():
				draw_line(last,limb,Color("#8398b5"),1.2,true)
			last = limb
	if model.inertial or model.node_frame().determinant()<.5:
		names = ["+X","+Y","+Z","−X","−Y","−Z"]
	for i in 6:
		var point := sky_point(frame[i%3]*(1 if i<3 else -1))
		if get_rect_local().has_point(point):
			draw_arc(point,7,0,TAU,24,DIM,1.1,true)
			draw_circle(point,2.5,DIM)
			caption(point+Vector2(14,-12),names[i])
	align_point = Vector2.INF
	if model.live:
		var subject: String = model.subject()
		var view := camera.transposed()
		var sky_scale := focal()
		var rect := get_rect_local()
		var dots := PackedVector2Array()
		for id in model.feed.order:
			if id==subject:
				continue
			var direction: Vector3 = view*model.feed.display_relative(id,subject).normalized()
			if direction.z>=-.035:
				continue
			var q := mid+Vector2(direction.x,-direction.y)*sky_scale/(-direction.z)
			if rect.has_point(q):
				if model.fleet:
					dots.append(q-Vector2(1.5,0.))
					dots.append(q+Vector2(1.5,0.))
				else:
					draw_circle(q,2,DIM)
				if id==model.partner:
					caption(q+Vector2(6,15),model.label(id))
		if not dots.is_empty():
			draw_multiline(dots,DIM,2.)
		var pair: Dictionary = model.feed.frame.get("proximity",{})
		if pair.get("compatible",false) and model.partner==model.feed.frame.get("target",""):
			align_point = sky_point(Vector3(pair.align_direction[0],pair.align_direction[1],pair.align_direction[2]))
			if get_rect_local().has_point(align_point):
				draw_arc(align_point,24,0,TAU,36,DIM,2,true)
				caption(align_point+Vector2(32,5),"接口配平")
		if model.attitude(model.subject()).is_empty():
			caption(Vector2(mid.x,size.y-45),"姿态未知 · 观察模式",DIM,15,true)
			return
	var body: Basis = model.body()
	var nose := sky_point(-body.z)
	var aim := -body.z
	if model.live:
		aim = -model.basis_for(model.subject(),"goal").z if model.pending_point=="" else model.pending_direction
	var goal_point := sky_point(aim)
	if get_rect_local().has_point(nose):
		draw_arc(nose,14,0,TAU,5,CYAN,2,true)
		var up := sky_point(-body.z+body.y*.02)
		if up.is_finite():
			draw_line(nose,nose+nose.direction_to(up)*36,CYAN,1.8,true)
	else:
		caption(Vector2(mid.x,size.y-68),"舰首在视野外 · F 定位",DIM,14,true)
	if get_rect_local().has_point(goal_point):
		for d in [-1,1]:
			var p := goal_point+Vector2(18*d,0)
			draw_line(p-Vector2(0,13),p+Vector2(0,13),AMBER,2)
			for j in [-1,1]:
				draw_line(p+Vector2(0,13*j),p+Vector2(-7*d,13*j),AMBER,2)
	var angle := rad_to_deg(aim.angle_to(-body.z))
	if angle>.01:
		if nose.is_finite() and goal_point.is_finite():
			draw_dashed_line(nose,goal_point,DIM,1.3,5,true)
		caption(Vector2(mid.x,size.y-45),"目标方向   /   剩余 %.2f°"%angle,AMBER,16,true)


func draw_scene() -> void:
	boxes_for_hits.clear()
	node_hits.clear()
	hits.clear()
	pick_cells.clear()
	large_disks.clear()
	var used := {}
	var dots := PackedVector2Array()
	var shift: PackedFloat64Array = near.reference_shift
	var review = model.review
	var important := [model.pilot,model.partner,model.selected,hovered,focus]
	var crowded: bool = model.fleet
	var reviewing := is_finite(review.time())
	var bar := pow(10,floor(log(maxf(1e-24,span*136/size.y))/log(10)))
	var base := Vector2(24,size.y-27)
	overlay.draw_line(base,base+Vector2(bar*size.y/span,0),DIM,2)
	caption(base-Vector2(0,9),Solar.distance(bar,model.feed.metric),DIM,13,false,overlay)
	for key in near.labels:
		var item: Dictionary = near.labels[key]
		var p: Vector2 = item.pos
		var priority: bool = key in important
		var col := AMBER if key==model.pilot else (CYAN if priority else DIM)
		hits[key] = p
		var bucket := Vector2i(p/30.)
		if not pick_cells.has(bucket):
			pick_cells[bucket] = []
		pick_cells[bucket].append(key)
		if item.radius>30.:
			large_disks.append(key)
		var cell := Vector2i(p/12.)
		if item.ship and not priority and item.radius<2:
			if used.has(cell):
				used[cell].append(key)
				continue
			used[cell] = [key]
		if item.radius<2 or priority:
			if crowded and item.ship and not priority:
				dots.append(p-Vector2(1.5,0.))
				dots.append(p+Vector2(1.5,0.))
			elif reviewing:
				overlay.draw_rect(Rect2(p-Vector2.ONE*2,Vector2.ONE*4),Color(col,.48))
			else:
				overlay.draw_circle(p,2.6 if priority else 1.9,col,true,-1,true)
		if priority and item.radius<15:
			overlay.draw_arc(p,9,0,TAU,5,col,1.6,true)
		if item.ship and (priority or item.radius>2.) and model.mode!=2 and model.attitude(key).has("q"):
			var pose: Basis = model.basis_for(key)
			var heading: Vector3 = camera.transposed()*-pose.z
			var end := p+Vector2(heading.x,-heading.y)*maxf(18,item.radius*1.25)
			overlay.draw_line(p,end,col,1.8,true)
			overlay.draw_circle(end,2,col)
			if priority:
				var v: Vector3 = camera.transposed()*model.feed.display_relative(key,model.reference,true).normalized() if model.review.event_frame.is_empty() else Vector3.ZERO
				overlay.draw_dashed_line(p,p+Vector2(v.x,-v.y)*maxf(40,item.radius*1.5),DIM,1.2,5,true)
		if item.ship and not priority and (not density or boxes_for_hits.size()>=MAX_NAMES):
			continue
		var pos := p+Vector2(12,27 if key==model.pilot else -20 if priority else 18)
		var title := str(item.name).left(20)
		var box := Rect2(pos-Vector2(0,14),Vector2(get_theme_default_font().get_string_size(title,HORIZONTAL_ALIGNMENT_LEFT,-1,14).x,20))
		if not priority and boxes_for_hits.values().any(func(b): return b.intersects(box)):
			continue
		boxes_for_hits[key] = box
		caption(pos,title,col,14,false,overlay)
	if not dots.is_empty():
		overlay.draw_multiline(dots,Color(DIM,.48) if reviewing else DIM,2.)
	var counts := 0
	for cell in used:
		if used[cell].size()>1:
			caption(hits[used[cell][0]]+Vector2(5,14),"+%d"%(used[cell].size()-1),DIM,13,false,overlay)
			counts += 1
			if counts>=MAX_COUNTS:
				break
	for n in review.nodes:
		if n.get("body_id",model.pilot) != model.pilot:
			continue
		for edge in [0.,float(n.get("duration_s",0))]:
			if not n.has("time_s"):
				continue
			var t: float = n.time_s+edge
			var sample := Sampling.relative(review.draft,model.pilot,model.reference,t,"left",1.,model.feed.inertial_shift)
			if not sample.is_empty():
				var p: Vector2 = near.anchor(Sampling.translated(sample,[],1.,shift))
				if get_rect_local().has_point(p):
					node_hits.append({"time":t,"point":p,"branch":"draft","id":model.pilot,"lap":0})
					mark(p,n.get("node_id","节点")+(" 结束" if edge>0 else ""),AMBER,Vector2(-30,35))
			if n.get("duration_s",0)==0:
				break
	if is_finite(review.time()):
		var samples: Dictionary = review.sample_scene(model,review.branch,review.time(),shift)
		for id in samples:
			var p: Vector2 = near.anchor(samples[id].p)
			if get_rect_local().has_point(p):
				var big: bool = id in important or review.watched.has(id)
				overlay.draw_arc(p,7 if big else 3,0,TAU,18,AMBER if big else DIM,1.5,true)
				if big:
					caption(p+Vector2(10,16),id,AMBER,13,false,overlay)
		caption(Vector2(size.x*.5,38),"T+%.3f s    Δt %+.2f s   ·   %s   %s"%[review.time(),review.time()-model.feed.clock,"草稿" if review.branch=="draft" else "原轨迹","前" if review.side=="left" else "后"],AMBER,15,true,overlay)
	if planner:
		gizmo.paint(self,planner)


func objects_at(p: Vector2, disk := true) -> Array:
	var found := []
	var disks := []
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
	var result := []
	for node in node_hits:
		if p.distance_to(node.point)<13.:
			result.append(node)
	if result.is_empty():
		if not dragging and not objects_at(p,false).is_empty():
			return false
		result = Sampling.pick(near.pick_paths,p,near.anchor,review.sticky,24. if dragging else 7.)
	if result.is_empty():
		return false
	review.hover = result[0].time
	review.side = "left"
	review.branch = result[0].branch
	review.sticky = result[0]
	review.candidates = result
	cursor_changed.emit()
	overlay.queue_redraw()
	return true


func release_hover() -> void:
	if model and is_finite(model.review.hover):
		model.review.leave()
		cursor_changed.emit()
		overlay.queue_redraw()


func _gui_input(e: InputEvent) -> void:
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
			magnify(1.2 if e.button_index==MOUSE_BUTTON_WHEEL_UP else 1/1.2)
			grabbed = ""
			return
		if e.pressed:
			origin = e.position
			moved = false
			button_down = e.button_index
			double_press = e.double_click
			grabbed = "rotate" if model.mode==1 or button_down==MOUSE_BUTTON_LEFT else "pan"
			if model.mode==0 and button_down==MOUSE_BUTTON_LEFT:
				if model.live and planner and planner.visible and gizmo.start(origin):
					grabbed = "handle"
				elif model.live and find_time(origin):
					grabbed = "time"
				elif not model.live and controls.has("node") and origin.distance_to(controls.node)<20:
					grabbed = "node"
			return
		if grabbed=="" or e.button_index!=button_down:
			return
		var gesture := grabbed
		grabbed = ""
		if gesture=="time":
			var review = model.review
			var candidates: Array = review.candidates
			review.pin(review.time(),review.side,review.branch)
			review.candidates = candidates
			cursor_changed.emit()
			overlay.queue_redraw()
			return
		if moved or origin.distance_to(e.position)>5 or button_down==MOUSE_BUTTON_MIDDLE:
			return
		if model.mode==1:
			if button_down==MOUSE_BUTTON_LEFT:
				var v := sky_ray(e.position)
				var align := align_point.is_finite() and align_point.distance_to(e.position)<24
				if align:
					v = sky_ray(align_point)
				model.command_direction(v,align)
				aimed.emit(v)
				edited.emit()
				refresh()
			return
		var ids := objects_at(e.position)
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
			if model.live and model.mode==0:
				var ids := objects_at(e.position,false)
				var key := str(ids.front()) if not ids.is_empty() else ""
				if hovered!=key:
					hovered = key
					overlay.queue_redraw()
				if not find_time(e.position):
					release_hover()
			return
		if grabbed=="":
			return
		moved = moved or origin.distance_to(e.position)>5
		if not moved:
			return
		match grabbed:
			"rotate": turn(e.relative)
			"pan": pan += e.relative
			"time":
				find_time(e.position,true)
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
