extends Control
## View annotations belong to the workbench. No input capture or physics writes.
const Ui = preload("res://styles/widgets.gd")
var api
var view
var typeface: Font
var show_guides := true
var label_areas: Array[Rect2] = []
var area := Rect2()


func setup(host) -> void:
	api = host
	view = host.viewport_3d
	typeface = Ui.build_theme().default_font
	view.rendered.connect(queue_redraw)
	queue_redraw()


func _text(x: float, y: float, text: String, ink: Color, pixels := 14, width := -1.) -> void:
	draw_string(typeface,Vector2(x,y),text,HORIZONTAL_ALIGNMENT_LEFT,width,pixels,ink)


func _dot(p: Vector2, radius: float, ink: Color) -> void:
	draw_circle(p,radius,ink,true,-1.,true)


func _line(a: Vector2, b: Vector2, ink: Color, thickness := 1.) -> void:
	draw_line(a,b,ink,thickness,true)


func _draw() -> void:
	if not is_instance_valid(view) or typeface == null:
		return
	area = view.container.get_rect()
	if area.size.x < 270 or area.size.y < 180:
		return
	label_areas.clear()
	if api.ready_state and api.rows.size() == api.bodies.size()*6:
		if not api.selected.is_empty():
			_marker(api.selected,true)
		for body in api.bodies:
			if body.body_id == api.selected:
				continue
			if api.bodies.size() <= 20 or body.body_id == view.hovered or view.screen_radius(body.body_id)>20:
				_marker(body.body_id,false)
	_header()
	_footer()


func _header() -> void:
	var mark := Vector2(40,42)
	var ring := PackedVector2Array()
	for j in 65:
		var angle := TAU*j/64.
		ring.append(mark + Vector2(20.*cos(angle),7.*sin(angle)).rotated(-.61))
	draw_polyline(ring,Ui.CYAN,1.35,true)
	_dot(mark,7.,Ui.CYAN)
	_dot(ring[26],2.7,Ui.INK)
	_text(72,40,tr("O R B I T    /    实验台"),Ui.INK,16)
	var note := tr("%d 个物体  ·  SI 单位")%api.bodies.size()
	_text(72,61,note,Ui.MUTED,12)
	if area.size.x < 450:
		return
	var right := area.end.x - 28.
	var running: bool = not api.paused and api.ready_state
	var state := tr("运行中") if running else (tr("已暂停") if api.ready_state else tr("离线"))
	var tint := Ui.CYAN if running else Ui.AMBER
	var clock := "T + %.2f s"%float(api.time_s)
	var tw := typeface.get_string_size(clock,HORIZONTAL_ALIGNMENT_LEFT,-1.,17).x
	_text(right-tw,40,clock,Ui.INK,17)
	_dot(Vector2(right-54,57),3.,tint)
	_text(right-43,61,state,tint,13)


func _footer() -> void:
	var b := area.end.y
	var x := area.end.x
	var axes: Basis = view.axes.transposed()
	var base := Vector2(58,b-62)
	var names := ["X","Y","Z"]
	var colors := [Ui.AMBER,Ui.CYAN,Ui.BLUE]
	for i in 3:
		var v: Vector3 = axes[i]
		var delta := Vector2(v.x,-v.y)
		var ink: Color = colors[i]
		_line(base,base+delta*24.,ink,1.5)
		_dot(base+delta*24.,2.,ink)
		_text(base.x+delta.x*35.-4.,base.y+delta.y*35.+4.,names[i],ink,11)
	_dot(base,2.4,Ui.INK)
	if area.size.x > 530:
		_text(114,b-48,tr("拖动旋转    右键平移    滚轮缩放    双击跟随"),Ui.MUTED,13)
		var label := tr("参考线为瞬时二体轨道估计") if show_guides else tr("参考线已隐藏")
		_text(114,b-25,label,Color("#809bb8"),12)
	if area.size.x > 665:
		var meters_per_pixel := float(view.distance)/float(view.focal_px)
		var power := pow(10.,floor(log(100.*meters_per_pixel)/log(10.)))
		var span := power
		if span < 23.*meters_per_pixel:
			span *= 5.
		elif span < 51.*meters_per_pixel:
			span *= 2.
		var width := span/meters_per_pixel
		var units := "%s m"%str(span) if span < 1000. else "%s km"%str(span/1000.)
		var tw := typeface.get_string_size(units,HORIZONTAL_ALIGNMENT_LEFT,-1.,13).x
		_text(x-28.-tw,b-44.,units,Ui.MUTED,13)
		var end := Vector2(x-28.,b-30.)
		var start := end-Vector2(width,0.)
		_line(start,end,Ui.MUTED)
		for point in [start,end]:
			_line(point-Vector2(0.,5.),point+Vector2(0.,1.),Ui.MUTED)


func _marker(id: String, selected: bool) -> void:
	var p: Vector2 = view.screen_position(id)
	if not p.is_finite() or not area.has_point(p):
		return
	var radius := maxf(7.,float(view.screen_radius(id)))
	var hot: bool = selected or view.hovered == id
	var color: Color = view.body_color(id)
	if hot:
		for i in 4:
			var angle := i*PI*.5
			draw_arc(p,radius+7.,angle-.42,angle+.42,14,color,1.7,true)
	var width := minf(128.,maxf(50.,typeface.get_string_size(id,HORIZONTAL_ALIGNMENT_LEFT,-1.,15).x+4.))
	var dx := 1. if p.x+radius+width+50 < area.end.x else -1.
	var azimuth := Vector2(dx,-.75).normalized()
	var start := p+azimuth*(radius+9.)
	var elbow := start+azimuth*22.
	var line_end := elbow+Vector2(15.*dx,0.)
	var left := line_end.x+6. if dx > 0 else line_end.x-width-6.
	var rect := Rect2(left-4.,line_end.y-16.,width+8.,32.)
	if rect.position.y < 73. or rect.end.y > area.end.y-84. or not area.encloses(rect):
		return
	for occupied in label_areas:
		if rect.intersects(occupied):
			return
	label_areas.append(rect)
	var edge := Color(color,.9 if hot else .54)
	_line(start,elbow,edge)
	_line(elbow,line_end,edge)
	_dot(line_end,1.8,edge)
	_text(left,line_end.y+5.,id,color if hot else Ui.INK,15,width)
	if selected:
		_text(left,line_end.y+23.,tr("已选择"),Ui.CYAN,11)
