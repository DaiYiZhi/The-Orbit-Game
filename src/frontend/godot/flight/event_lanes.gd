extends Control
## The upper lane edits the active draft. Lower lanes read the bounded event
## log only. Time is relative to the session on both sides of the live marker.
const LANES := {"shot":1,"ceasefire":2,"hit":3}
const LEFT := 82.
const RIGHT := 36.
const ROW := 19.
var ui
var start := 0.
var stop := 1.
var items := []
var held
var pressed := Vector2.ZERO
var initial := 0.
var moved := false


func setup(parent) -> void:
	ui = parent
	var backdrop: PanelContainer = ui.surface(self,0)
	backdrop.set_anchors_and_offsets_preset(PRESET_FULL_RECT)
	backdrop.show_behind_parent = true
	backdrop.mouse_filter = MOUSE_FILTER_IGNORE
	custom_minimum_size.y = 120.
	tooltip_text = "拖动当前节点调整时间 · 点记录回看 · 点未来时间预览"
	visibility_changed.connect(func():
		if not is_visible_in_tree():
			finish(true))
	hide()


func pixel(time: float) -> float:
	return lerpf(LEFT,size.x-RIGHT,(time-start)/(stop-start))


func stamp(x: float) -> float:
	return lerpf(start,stop,clampf((x-LEFT)/(size.x-LEFT-RIGHT),0.,1.))


func marker(t: float, lane: int, col: Color, event: Dictionary, editable := false) -> void:
	if not is_finite(t) or t<start or t>stop:
		return
	var at := Vector2(pixel(t),ROW*(lane+.7))
	draw_arc(at,5.,0.,TAU,5 if lane==0 else 20,col,2.,true)
	items.append({"at":at,"t":t,"event":event,"editable":editable})


func _draw() -> void:
	if not ui or not ui.feed.ready:
		return
	var m = ui.model
	var p = ui.planner
	var now: float = ui.feed.clock
	var time: float = m.review.time()
	if not m.review.event_frame.is_empty():
		time = m.review.event_frame.time_s
	if not is_instance_valid(held):
		start = maxf(0.,now-300.)
		stop = now+m.horizon
		for event in m.event_log:
			if LANES.has(event.kind):
				start = minf(start,event.time_s)
		if is_finite(time):
			start = minf(start,time)
			stop = maxf(stop,time)
	items.clear()
	var font := get_theme_default_font()
	for i in 5:
		var y := ROW*(i+.7)
		draw_string(font,Vector2(19,y+4),["机动","射击","停火","受击","轨迹"][i],HORIZONTAL_ALIGNMENT_LEFT,54.,13,ui.TEXT if i==0 else ui.DIM)
		draw_line(Vector2(LEFT,y),Vector2(size.x-RIGHT,y),ui.EDGE,1.)
	for i in 9:
		var t := lerpf(start,stop,i/8.)
		var x := pixel(t)
		draw_line(Vector2(x,6.),Vector2(x,98.),Color(ui.DIM,.18))
		draw_string(font,Vector2(x-42,113),"%.0f s"%t,HORIZONTAL_ALIGNMENT_CENTER,84.,12,ui.DIM)
	if p.visible and not p.quick and p.pilot==m.pilot:
		for i in p.nodes.size():
			var n: Dictionary = p.nodes[i]
			var t: float = p.node_times.get(n.id,now+p.library.delay+n.start_s)
			var active: bool = i==p.focus_index and is_instance_valid(p.handles) and m.review.event_frame.is_empty()
			marker(t,0,ui.AMBER if active else ui.TEXT,{},active)
	else:
		for n in m.review.nodes:
			if n.has("time_s"):
				marker(n.time_s,0,ui.AMBER,{})
	for event in m.event_log:
		if LANES.has(event.kind):
			marker(event.time_s,LANES[event.kind],ui.AMBER if event.kind=="hit" else ui.CYAN,event)
	draw_line(Vector2(pixel(now),3),Vector2(pixel(now),97),ui.TEXT,1.5)
	if is_finite(time):
		draw_line(Vector2(pixel(time),3),Vector2(pixel(time),97),ui.AMBER,1.6)
	if m.plot.valid and ui.feed.replay.is_empty() and m.review.event_frame.is_empty():
		var data = ui.field.near.geometry.profile
		var y := ROW*4.7
		if m.plot.proximity:
			data.draw_band(self,y)
			if not data.closest.is_empty():
				forecast_mark(data.closest,y,data.NEAR if data.varied() else data.FAR)
		if m.plot.crossings:
			for hit in data.crossings:
				forecast_mark(hit,y,ui.CYAN if hit.rising else Color("#dcbbff"))


func forecast_mark(hit: Dictionary, y: float, color: Color) -> void:
	if hit.time<start or hit.time>stop:
		return
	var at := Vector2(pixel(hit.time),y)
	if hit.has("distance"):
		draw_circle(at,6.,Color("#101820"))
		draw_arc(at,5.,0.,TAU,24,color,2.,true)
	else:
		var d := -1. if hit.rising else 1.
		draw_polyline(PackedVector2Array([at+Vector2(-5,-5*d),at+Vector2(0,6*d),at+Vector2(5,-5*d)]),color,2.,true)
	items.append({"at":at,"t":hit.time,"event":{},"editable":false,"forecast":hit})


func finish(cancel: bool) -> void:
	if is_instance_valid(held) and held.active_axis==3:
		held.finish_drag(cancel)
	held = null
	queue_redraw()


func _gui_input(e: InputEvent) -> void:
	if is_instance_valid(held):
		if held!=ui.planner.handles or held.active_axis!=3:
			held = null
			return
		if e is InputEventMouseMotion and e.button_mask&MOUSE_BUTTON_MASK_LEFT:
			moved = moved or pressed.distance_to(e.position)>3.
			if moved:
				held.set_value(initial+(stamp(e.position.x)-stamp(pressed.x))*(.05 if e.shift_pressed else 1.))
				queue_redraw()
		elif e is InputEventMouseButton:
			if e.button_index==MOUSE_BUTTON_RIGHT and e.pressed:
				finish(true)
			elif e.button_index==MOUSE_BUTTON_LEFT and not e.pressed:
				finish(false)
				if not moved:
					ui.timeline.pin(ui.feed.clock+ui.planner.library.delay+initial,"left",ui.planner.handle_branch())
		return
	if not e is InputEventMouseButton or e.button_index!=MOUSE_BUTTON_LEFT or not e.pressed:
		return
	var hit := {}
	var best := 10.
	for item in items:
		var d: float = item.at.distance_to(e.position)
		if d<best:
			hit = item
			best = d
	if hit.has("forecast"):
		ui.timeline.pin(hit.t,hit.forecast.side,hit.forecast.branch)
	elif not hit.is_empty() and not hit.event.is_empty():
		ui.timeline.recall(hit.event)
	elif hit.get("editable",false) and is_instance_valid(ui.planner.handles) and ui.planner.handles.begin_drag(3):
		held = ui.planner.handles
		initial = held.value(3)
		pressed = e.position
		moved = false
	elif not hit.is_empty() or (e.position.x>=LEFT and e.position.x<=size.x-RIGHT and stamp(e.position.x)>=ui.feed.clock):
		var branch: String = "draft" if ui.model.review.draft else "base"
		if not hit.is_empty() and ui.planner.visible:
			branch = ui.planner.handle_branch()
		ui.timeline.pin(hit.get("t",stamp(e.position.x)),"left",branch)
