extends Button
## Small line symbols share the same logical units as the label and hit target.
var layer: String
var tint: Color
var active := false


func setup(key: String, caption: String, accent: Color) -> void:
	layer = key
	tint = accent
	text = caption
	focus_mode = FOCUS_NONE
	tooltip_text = "再次点击关闭 · 可叠加 · 1 收起所有图层"
	alignment = HORIZONTAL_ALIGNMENT_RIGHT
	custom_minimum_size.x = 93.
	mouse_entered.connect(queue_redraw)
	mouse_exited.connect(queue_redraw)
	display(false)


func display(enabled: bool) -> void:
	active = enabled
	var ink := tint if active else Color("#bfc7cf")
	add_theme_color_override("font_color",ink)
	for state in ["normal","hover","pressed"]:
		var frame := StyleBoxFlat.new()
		frame.set_content_margin_all(5)
		frame.content_margin_right = 11.
		frame.bg_color = Color(ink,.12 if state!="normal" else .055 if active else 0.)
		frame.border_color = ink
		frame.border_width_bottom = 2 if active else 0
		add_theme_stylebox_override(state,frame)
	queue_redraw()


func _draw() -> void:
	var col := tint if active else Color.WHITE if is_hovered() else Color("#bfc7cf")
	var c := Vector2(18,roundf(size.y*.5))
	match layer:
		"sky":
			draw_arc(c,8.,0,TAU,40,col,1.3,true)
			draw_line(c-Vector2(10,0),c+Vector2(10,0),col,1.,true)
			for sign_x in [-1.,1.]:
				draw_arc(c+Vector2(8.*sign_x,0),11.3,(PI if sign_x>0 else 0.)-PI*.25,(PI if sign_x>0 else 0.)+PI*.25,16,col,1.,true)
		"dock":
			for dir in [-1.,1.]:
				draw_line(c+Vector2(3*dir,-7),c+Vector2(3*dir,7),col,1.1,true)
				draw_line(c+Vector2(10*dir,0),c+Vector2(3*dir,0),col,1.,true)
				for y in [-4,4]:
					draw_line(c+Vector2(8*dir,y),c+Vector2(3*dir,y),col,1.,true)
		"engage":
			draw_arc(c,6.,0,TAU,5,col,1.3,true)
			for d in [Vector2.UP,Vector2.RIGHT,Vector2.DOWN,Vector2.LEFT]:
				draw_line(c+d*6.,c+d*10.,col,1.5,true)
