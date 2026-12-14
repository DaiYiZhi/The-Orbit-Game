extends VBoxContainer
## The panel and the map edit the same four fields. One drag owns one axis.
const KEYS := ["dv0","dv1","dv2","offset"]
const COLORS := [Color("#ff946d"),Color("#70dfb6"),Color("#91bfff"),Color("#e6ce91")]
const ROW := 28.
const LEFT := 41.
const RIGHT := 114.
const FINE := .05
var planner
var labels := []
var bars := Control.new()
var fine_mode := CheckButton.new()
var automatic := CheckBox.new()
var debounce := Timer.new()
var active_axis := -1
var start_text := ""
var drag_extent := 0.
var queued_revision := -1
var queued_frame := {}


func setup(panel, axes: Array) -> void:
	planner = panel
	labels = axes + ["T+"]
	bars.custom_minimum_size = Vector2(276.,ROW*4.)
	bars.mouse_default_cursor_shape = Control.CURSOR_HSIZE
	bars.tooltip_text = "左右拖动调整，Shift 精调。双击归零，拖动时右键或 Esc 撤销。"
	add_child(bars)
	bars.draw.connect(_draw_bars)
	bars.gui_input.connect(_bar_input)
	for key in KEYS:
		planner.fields[key].text_changed.connect(func(_text): bars.queue_redraw())
	var tools := HBoxContainer.new()
	add_child(tools)
	fine_mode.text = "精调 ×0.05"
	fine_mode.tooltip_text = "也可按住 Shift 临时精调"
	fine_mode.focus_mode = Control.FOCUS_NONE
	tools.add_child(fine_mode)
	var zero := Button.new()
	zero.text = "Δv 归零"
	zero.focus_mode = Control.FOCUS_NONE
	zero.pressed.connect(zero_dv)
	tools.add_child(zero)
	automatic.text = "松手自动预览"
	automatic.tooltip_text = "仅暂停时更新手动节点的完整预览，提交仍需单独确认"
	automatic.focus_mode = Control.FOCUS_NONE
	automatic.disabled = not panel.constraint.is_empty()
	if automatic.disabled:
		automatic.tooltip_text = "选窗候选需要手动请求完整预览"
	automatic.button_pressed = panel.auto_preview and not automatic.disabled
	automatic.toggled.connect(func(enabled): planner.auto_preview = enabled; debounce.stop())
	tools.add_child(automatic)
	debounce.one_shot = true
	# Dragging never submits work. Locally only coalesce quick re-grabs.
	debounce.wait_time = .08 if not panel.feed.scene.is_empty() else .38
	debounce.timeout.connect(_preview)
	add_child(debounce)
	visibility_changed.connect(func():
		if not is_visible_in_tree():
			active_axis = -1
			debounce.stop())


func value(axis: int) -> float:
	return planner._num(KEYS[axis])


func _extent(axis: int) -> float:
	if active_axis==axis:
		return drag_extent
	var base := 600. if axis==3 else 100.
	var magnitude := absf(value(axis))
	if not is_finite(magnitude) or magnitude<=base:
		return base
	return base*pow(2.,ceilf(log(magnitude/base)/log(2.)))


func units_per_pixel(axis: int, fine := false) -> float:
	var distance := maxf(1.,bars.size.x-LEFT-RIGHT)
	var span := _extent(axis)*(1. if axis==3 else 2.)
	return span/distance*(FINE if fine or fine_mode.button_pressed else 1.)


func begin_drag(axis: int) -> bool:
	if axis<0 or axis>=KEYS.size() or not is_visible_in_tree() or not is_finite(value(axis)):
		return false
	if active_axis>=0 or planner.handles!=self or planner.quick or not planner.commit_id.is_empty():
		return false
	debounce.stop()
	start_text = planner.fields[KEYS[axis]].text
	drag_extent = _extent(axis)
	active_axis = axis
	bars.queue_redraw()
	return true


func drag_pixels(delta_px: float, fine := false) -> void:
	if active_axis>=0:
		set_value(value(active_axis)+delta_px*units_per_pixel(active_axis,fine))


func set_value(amount: float) -> void:
	if active_axis<0 or not is_finite(amount) or planner.handles!=self:
		return
	if active_axis==3:
		amount = maxf(0.,amount)
	var box: LineEdit = planner.fields[KEYS[active_axis]]
	var next := String.num(amount,12)
	if box.text==next:
		return
	box.text = next
	planner._edit_node()
	bars.queue_redraw()


func finish_drag(cancel := false) -> void:
	if active_axis<0 or planner.handles!=self:
		return
	var box: LineEdit = planner.fields[KEYS[active_axis]]
	active_axis = -1
	bars.queue_redraw()
	if box.text==start_text:
		return
	if cancel:
		box.text = start_text
		planner._edit_node()
	else:
		_schedule_preview()


func zero_dv() -> void:
	if active_axis>=0 or planner.handles!=self or not planner.commit_id.is_empty():
		return
	debounce.stop()
	for i in 3:
		planner.fields[KEYS[i]].text = "0"
	planner._edit_node()
	bars.queue_redraw()


func _can_preview() -> bool:
	var feed = planner.feed
	return (is_visible_in_tree() and planner.handles==self and planner.auto_preview
			and planner.constraint.is_empty() and planner.port_mm_s.is_empty() and not planner.quick
			and planner.commit_id.is_empty() and not planner.pending and planner.token.is_empty()
			and feed.ready and feed.timing.get("paused",false) and planner.controlled_pilot()==planner.pilot
			and not planner.pilot.is_empty() and planner.nodes[planner.focus_index].delta_v_m_s>0.)


func _schedule_preview() -> void:
	if _can_preview():
		queued_revision = planner.revision
		queued_frame = planner.feed.request_basis()
		debounce.start()


func _preview() -> void:
	if _can_preview() and queued_revision==planner.revision and queued_frame==planner.feed.request_basis():
		planner.request_preview()


func _bar_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and active_axis>=0:
		drag_pixels(event.relative.x,event.shift_pressed)
		bars.accept_event()
	elif event is InputEventMouseButton:
		if event.button_index==MOUSE_BUTTON_RIGHT and event.pressed:
			finish_drag(true)
		elif event.button_index!=MOUSE_BUTTON_LEFT:
			return
		elif not event.pressed:
			finish_drag()
		else:
			var axis := floori(event.position.y/ROW)
			if not event.double_click and (event.position.x<LEFT-16. or event.position.x>bars.size.x-RIGHT+18.):
				return
			if not begin_drag(axis):
				return
			if event.double_click:
				set_value(0.)
				finish_drag()
			elif not event.shift_pressed and not fine_mode.button_pressed:
				var x := clampf(event.position.x,LEFT,bars.size.x-RIGHT)
				var middle := LEFT if axis==3 else (LEFT+bars.size.x-RIGHT)*.5
				if absf(x-_thumb(axis))>8.:
					set_value(0. if absf(x-middle)<=4. else (x-middle)*units_per_pixel(axis))
		bars.accept_event()


func _thumb(axis: int) -> float:
	var x := value(axis)
	var fraction := clampf(x/_extent(axis),-1.,1.) if is_finite(x) else 0.
	return lerpf(LEFT,bars.size.x-RIGHT,maxf(0.,fraction) if axis==3 else .5+.5*fraction)


func _draw_bars() -> void:
	var font := get_theme_default_font()
	var end := bars.size.x-RIGHT
	for axis in 4:
		var tint: Color = COLORS[axis]
		var y := (axis+.5)*ROW
		var zero := LEFT if axis==3 else (LEFT+end)*.5
		var thumb := _thumb(axis)
		bars.draw_string(font,Vector2(1,y+5),labels[axis],HORIZONTAL_ALIGNMENT_LEFT,25,14,tint)
		bars.draw_line(Vector2(LEFT,y),Vector2(end,y),Color("#374953"),3.)
		for i in 11:
			var x := lerpf(LEFT,end,i*.1)
			bars.draw_line(Vector2(x,y-3),Vector2(x,y+3),Color("#596671"))
		bars.draw_line(Vector2(zero,y-8),Vector2(zero,y+8),Color("#c0cacf"),1.5)
		bars.draw_line(Vector2(zero,y),Vector2(thumb,y),tint,3.)
		bars.draw_circle(Vector2(thumb,y),7. if active_axis==axis else 5.,tint,true,-1.,true)
		bars.draw_string(font,Vector2(26,y+4),"0" if axis==3 else "−",HORIZONTAL_ALIGNMENT_LEFT,12,13,tint)
		bars.draw_string(font,Vector2(end+7.,y+4),"+",HORIZONTAL_ALIGNMENT_LEFT,12,13,tint)
		var text := "%+.3f"%value(axis) if is_finite(value(axis)) else "—"
		bars.draw_string(font,Vector2(end+21.,y+4),text,HORIZONTAL_ALIGNMENT_RIGHT,91,13,tint)
