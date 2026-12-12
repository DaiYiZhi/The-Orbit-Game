extends Control
## Camera in the current display basis. Cell centres, edges and corners encode 26 views.
signal snapped(direction: Vector3)
signal dragged(delta: Vector2)
signal turned(axis: int, angle: float)
var axes := Basis.IDENTITY
var camera := Basis.IDENTITY
var orbital := false
var hits := []
var hover = null
var held := false
var moved := false
var start := Vector2.ZERO
const CENTER := Vector2(74,67)


func _ready() -> void:
	custom_minimum_size = Vector2(148,148)
	tooltip_text = "点面、棱、角切换视角，外圈转动 90°。拖动自由旋转。"
	mouse_exited.connect(func(): hover = null; queue_redraw())


func _draw() -> void:
	hits.clear()
	draw_arc(CENTER,54,0,TAU,72,Color("#50647a"),1,true)
	for i in 4:
		var n := Vector2.RIGHT.rotated(i*PI/2)
		var c := CENTER+n*61
		var e := n.orthogonal()*4
		draw_colored_polygon(PackedVector2Array([c+n*4,c-n*3+e,c-n*3-e]), Color("#ffb76b") if hover is int and hover == i else Color("#88a0b9"))
		hits.append([Rect2(c-Vector2(7,7),Vector2(14,14)),i])
	var b := camera.transposed()*axes
	var names := ["R","T","N"] if orbital else ["X","Y","Z"]
	var cuts := [-1.0,-0.54,0.54,1.0]
	for i in 3:
		var sign_i := signf(b[i].z)
		if absf(b[i].z)<0.001:
			continue
		var j := (i+1)%3
		var k := (i+2)%3
		for u in 3:
			for v in 3:
				var cell := Vector3.ZERO
				cell[i] = sign_i
				cell[j] = u-1
				cell[k] = v-1
				var poly := PackedVector2Array()
				for corner in [Vector2i.ZERO,Vector2i.RIGHT,Vector2i.ONE,Vector2i.DOWN]:
					var p := cell
					p[j] = cuts[u+corner.x]
					p[k] = cuts[v+corner.y]
					var a := b*p
					poly.append(CENTER+Vector2(a.x,-a.y)*29)
				var mid := u==1 and v==1
				var col := Color("#2d4158") if u==1 or v==1 else Color("#394f67")
				if mid:
					col = [Color("#357076"),Color("#526b83"),Color("#645b8d")][i]
				draw_colored_polygon(poly,Color("#c48448") if hover is Vector3 and hover == cell else col)
				hits.append([poly,cell])
				var edge := poly.duplicate()
				edge.append(edge[0])
				draw_polyline(edge,Color("#8295a9"),0.8,true)
				if mid and absf(b[i].z) > 0.32:
					var pos := (poly[0]+poly[2])/2-Vector2(15,-4)
					draw_string(get_theme_default_font(),pos,("+" if sign_i>0 else "−")+names[i],HORIZONTAL_ALIGNMENT_CENTER,30,12)
	var label := "视图立方体"
	if hover is Vector3:
		label = ""
		for i in 3:
			if hover[i]:
				label += (" +" if hover[i]>0 else " −")+names[i]
	elif hover is int:
		label = "转动 90°"
	draw_string(get_theme_default_font(),Vector2(0,144),label,HORIZONTAL_ALIGNMENT_CENTER,148,12,Color("#abc1d9"))


func hit(point: Vector2):
	for pair in hits:
		if pair[0] is Rect2:
			if pair[0].has_point(point):
				return pair[1]
		elif Geometry2D.is_point_in_polygon(point,pair[0]):
			return pair[1]
	return null


func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.pressed:
			start = event.position
			held = true
			moved = false
		elif held:
			held = false
			if not moved:
				var dir = hit(start)
				if dir is Vector3:
					snapped.emit(dir.normalized())
				elif dir is int:
					turned.emit(dir%2,PI/2 if dir<2 else -PI/2)
	if event is InputEventMouseMotion:
		hover = hit(event.position)
		if held and (moved or start.distance_to(event.position)>3):
			moved = true
			dragged.emit(event.relative)
		queue_redraw()
