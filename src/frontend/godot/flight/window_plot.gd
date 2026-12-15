extends Control
## Absolute departure and arrival axes. Each cell keeps its actual sampled
## time pair, including the one-column/one-row case for a locked endpoint.
signal inspect(cell: Dictionary)
signal choose(cell: Dictionary)
const ORANGE := Color("#ff995b")
const WHITE := Color("#edf0ed")
const BLUE := Color("#dbe4ed")
const GRAY := Color("#aab6c0")
var x_values := []
var days := false
var y_values := []
var cells := []
var chosen := {}
var recommendation := {}:
	set(value):
		recommendation = value
		queue_redraw()
var hover := Vector2i(-1,-1)
var low := INF
var high := 0.0


func _init() -> void:
	custom_minimum_size.y = 220
	size_flags_horizontal = SIZE_EXPAND_FILL
	mouse_exited.connect(func():
		hover = Vector2i(-1,-1)
		inspect.emit(chosen)
		queue_redraw())


func configure(x: Array, y: Array) -> void:
	x_values = x
	y_values = y
	chosen = {}
	recommendation = {}
	hover = Vector2i(-1,-1)
	cells.clear()
	low = INF
	high = 0.
	queue_redraw()


func add_cells(row: Array) -> void:
	cells.append(row)
	for cell in row:
		if cell.has("delta_v_m_s"):
			low = minf(low,cell.delta_v_m_s)
			high = maxf(high,cell.delta_v_m_s)
	queue_redraw()


func best(earliest: bool) -> Dictionary:
	var result := {}
	for row in cells:
		for cell in row:
			if cell.status != "estimate":
				continue
			if result.is_empty() or (earliest and cell.arrival_s < result.arrival_s) or (
					(not earliest or cell.arrival_s == result.arrival_s) and cell.delta_v_m_s < result.delta_v_m_s):
				result = cell
	return result


func _plot() -> Rect2:
	return Rect2(78,22,size.x-89,size.y-54)


func _step() -> Vector2:
	return _plot().size/Vector2(maxi(1,x_values.size()),maxi(1,y_values.size()))


func _cell(x: int, y: int) -> Rect2:
	var area := _plot()
	var step := _step()
	return Rect2(area.position+Vector2(x,y_values.size()-1-y)*step,step)


func recommendation_position() -> Vector2:
	# Refinement can return a time between two grid centres. A locked
	# endpoint still occupies a full column or row.
	var first := _cell(0,0).get_center()
	var last := _cell(x_values.size()-1,y_values.size()-1).get_center()
	var x := 0. if x_values.size()==1 else inverse_lerp(x_values.front(),x_values.back(),recommendation.departure_s)
	var y := 0. if y_values.size()==1 else inverse_lerp(y_values.front(),y_values.back(),recommendation.arrival_s)
	return Vector2(lerpf(first.x,last.x,x),lerpf(first.y,last.y,y))


func _gui_input(event: InputEvent) -> void:
	if not (event is InputEventMouseMotion or event is InputEventMouseButton):
		return
	var pos: Vector2 = event.position
	if x_values.is_empty() or y_values.is_empty() or not _plot().has_point(pos):
		return
	if not recommendation.is_empty() and pos.distance_to(recommendation_position())<=6.:
		if event is InputEventMouseMotion:
			hover = Vector2i(-1,-1)
			inspect.emit(recommendation)
			queue_redraw()
		elif event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
			choose.emit(recommendation)
			accept_event()
		return
	var index := Vector2i((pos-_plot().position)/_step())
	index.y = y_values.size()-1-index.y
	if index.y >= cells.size() or index.y < 0 or index.x >= x_values.size():
		return
	var cell: Dictionary = cells[index.y][index.x]
	if event is InputEventMouseMotion:
		hover = index
		inspect.emit(cell)
		queue_redraw()
	elif event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		choose.emit(cell)
		accept_event()


func _contours(level: float) -> void:
	for y in range(1,cells.size()):
		for x in range(1,x_values.size()):
			var corners := [Vector2i(x-1,y-1),Vector2i(x,y-1),Vector2i(x,y),Vector2i(x-1,y)]
			var hits := PackedVector2Array()
			for i in 4:
				var a: Vector2i = corners[i]
				var b: Vector2i = corners[(i+1)%4]
				var v: float = cells[a.y][a.x].get("delta_v_m_s",INF)
				var w: float = cells[b.y][b.x].get("delta_v_m_s",INF)
				if is_finite(v) and is_finite(w) and (v < level) != (w < level):
					hits.append(_cell(a.x,a.y).get_center().lerp(_cell(b.x,b.y).get_center(),(level-v)/(w-v)))
			for i in range(1,hits.size(),2):
				draw_line(hits[i-1],hits[i],BLUE,1.,true)


func _draw() -> void:
	if x_values.is_empty() or y_values.is_empty():
		return
	var font := get_theme_default_font()
	draw_string(font,Vector2(0,15),"在途 天 ↑" if days else "到达 s ↑",HORIZONTAL_ALIGNMENT_LEFT,-1,13,GRAY)
	var contour_step := (high-low)/5.
	if is_finite(low):
		draw_string(font,Vector2(78,15),"Δv  %.1f – %.1f  m/s    等值距 %.1f" % [low,high,contour_step],HORIZONTAL_ALIGNMENT_LEFT,-1,13,BLUE)
	for y in y_values.size():
		var at := _cell(0,y).get_center()
		if y == 0 or y == y_values.size()-1 or y == y_values.size()/2:
			draw_string(font,Vector2(0,at.y+4),"%.1f" % y_values[y],HORIZONTAL_ALIGNMENT_RIGHT,69,13,GRAY)
		for x in x_values.size():
			var rect := _cell(x,y).grow(-.7)
			var cell: Dictionary = cells[y][x] if y < cells.size() else {}
			var col := Color("#0c1014")
			if cell.has("delta_v_m_s"):
				col = Color("#394955").lerp(Color("#0c1014"),(cell.delta_v_m_s-low)/maxf(1.e-10,high-low))
			draw_rect(rect,col)
			if cell.get("status") in ["surface","surface_review"]:
				draw_line(rect.position,rect.end,Color("#fa7c78"),1.5)
			elif not cell.is_empty() and cell.status != "estimate":
				draw_line(rect.position,rect.end,ORANGE if cell.status == "budget" else GRAY)
			if cell == chosen and not chosen.is_empty():
				draw_rect(rect,ORANGE,false,2.)
			elif hover == Vector2i(x,y):
				draw_rect(rect,WHITE,false)
	if is_finite(low) and contour_step > .01:
		for k in range(1,5):
			_contours(low+k*contour_step)
	if not recommendation.is_empty():
		var point := recommendation_position()
		var diamond := PackedVector2Array([point+Vector2.UP*6.,point+Vector2.RIGHT*6.,
				point+Vector2.DOWN*6.,point+Vector2.LEFT*6.,point+Vector2.UP*6.])
		if is_same(chosen,recommendation):
			draw_arc(point,9.,0.,TAU,32,ORANGE,2.,true)
		draw_polyline(diamond,Color("#081620"),5.,true)
		draw_polyline(diamond,Color("#70ead1"),2.,true)
	draw_string(font,Vector2(0,size.y-6),"等待 天 →" if days else "出发 s →",HORIZONTAL_ALIGNMENT_LEFT,-1,13,GRAY)
	for x in x_values.size():
		if x == 0 or x == x_values.size()-1 or x == x_values.size()/2:
			var at := _cell(x,0).get_center()
			draw_string(font,Vector2(minf(size.x-76,at.x-38),size.y-6),"%.1f" % x_values[x],HORIZONTAL_ALIGNMENT_CENTER,76,13,GRAY)
