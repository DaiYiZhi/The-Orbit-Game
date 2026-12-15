extends Control
## The chart around the planet is menu art. Flight always uses the live viewport.
const Ui = preload("res://styles/widgets.gd")
var phase := 0.


func _process(delta: float) -> void:
	if is_visible_in_tree():
		phase = fmod(phase+delta*.036,TAU)
		queue_redraw()


func _draw() -> void:
	var left := size.x*.065
	var font := Ui.typeface()
	var planet := size*Vector2(.193,1.075)
	var h := size.y
	var icon := Vector2(left+20.,h*.091)
	draw_circle(icon,9.,Ui.CYAN,true,-1.,true)
	var loop := PackedVector2Array()
	for i in 61:
		loop.append(icon+Vector2(cos(i*PI/30.)*24.,sin(i*PI/30.)*8.).rotated(-.59))
	draw_polyline(loop,Ui.INK,1.4,true)
	draw_circle(loop[26],3.,Ui.INK,true,-1.,true)
	draw_string(font,icon+Vector2(42.,7.),"O R B I T     /     轨 道",HORIZONTAL_ALIGNMENT_LEFT,-1,18,Ui.INK)
	draw_string(font,Vector2(left,h*.265),"轨道飞行",HORIZONTAL_ALIGNMENT_LEFT,-1,64,Ui.INK)
	draw_string(font,Vector2(left+4.,h*.318),"选择出发轨道，规划一次真实的变轨。",HORIZONTAL_ALIGNMENT_LEFT,-1,19,Color("#c7ddec"))
	var clip := Rect2(0.,0.,size.x*.57,h)
	for j in 3:
		var radius := h*(.694+j*.092)
		var start := -PI*.88+j*.08
		var tint := Color(Ui.CYAN if j==1 else Ui.INK,.51 if j==1 else .21)
		draw_arc(planet,radius,start,-.29,180,tint,1.1,true)
		var angle := -1.55 + .46*j + sin(phase+1.28*j)*.24
		var point := planet + Vector2.from_angle(angle)*radius
		if not clip.has_point(point):
			continue
		var color := Ui.CYAN if j==1 else Ui.INK
		draw_circle(point,10.,Color(color,.13),true,-1.,true)
		draw_circle(point,3.,color,true,-1.,true)
		if j == 1:
			var elbow := point+Vector2(32.,-33.)
			draw_line(point,elbow,Color(Ui.INK,.52),1.,true)
			draw_line(elbow,elbow+Vector2(104.,0.),Color(Ui.INK,.52),1.,true)
			draw_string(font,elbow+Vector2(6.,-9.),"ORBIT   02",HORIZONTAL_ALIGNMENT_LEFT,-1,13,Ui.INK)
	var pos := Vector2(left,h*.917)
	draw_line(pos,pos+Vector2(42.,0.),Ui.CYAN,2.,true)
	draw_string(font,pos+Vector2(58.,6.),"THE ORBIT GAME",HORIZONTAL_ALIGNMENT_LEFT,-1,15,Ui.INK)
