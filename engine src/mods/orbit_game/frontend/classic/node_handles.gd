extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## One impulse editor for both the map and the sidebar. RTN describes the
## handles only. The draft, files and execution retain inertial XYZ in SI.
const Solar = preload("res://mods/orbit_game/frontend/classic/solar.gd")
const COLORS := [Color("#ff946d"),Color("#70dfb6"),Color("#91bfff"),Color("#e6ce91")]
const ROW := 24.
const LEFT := 36.
const RIGHT := 108.
const FINE := .05
var sketch = preload("res://mods/orbit_game/frontend/classic/node_sketch.gd").new()
var query = preload("res://mods/orbit_game/frontend/classic/sketch_query.gd").new()
var gizmo = preload("res://mods/orbit_game/frontend/classic/node_gizmo.gd").new()
var editor
var game
var field
var labels := ["X","Y","Z","T+"]
var bars := Control.new()
var fine_mode := CheckButton.new()
var automatic := CheckBox.new()
var orbital := CheckButton.new()
var locate := Button.new()
var summary := Label.new()
var debounce := Timer.new()
var active_axis := -1
var drag_extent := 0.
var drag_axes := Basis.IDENTITY
var drag_state := {}
var start_text := []
var start_value := 0.
var drag_value := 0.
var dirty := false
var identity := []
var signature := []
var queued := []
var impulse := []
var reviewed := false


func localize() -> void:
	if available():
		_display()


func setup(panel) -> void:
	editor = panel
	game = panel.game
	field = game.ui.field
	field.planner = self
	field.node_layer.draw.connect(paint)
	var tools := HBoxContainer.new()
	add_child(tools)
	orbital.text = "RTN"
	orbital.button_pressed = true
	orbital.tooltip_text = "手柄沿径向 R、横向 T 和法向 N 调整，输入框始终显示惯性系 XYZ。"
	orbital.toggled.connect(func(_enabled): _display())
	tools.add_child(orbital)
	fine_mode.text = "×0.05"
	fine_mode.tooltip_text = "也可按住 Shift 临时精调"
	tools.add_child(fine_mode)
	locate.text = "定位节点"
	locate.pressed.connect(locate_node)
	tools.add_child(locate)
	bars.custom_minimum_size = Vector2(264.,ROW*4.)
	bars.mouse_default_cursor_shape = Control.CURSOR_HSIZE
	bars.tooltip_text = "左右拖动调整，Shift 精调。双击归零，拖动时右键或 Esc 撤销。"
	add_child(bars)
	bars.draw.connect(_draw_bars)
	bars.gui_input.connect(_bar_input)
	var options := HBoxContainer.new()
	add_child(options)
	var zero := Button.new()
	zero.text = "Δv 归零"
	zero.pressed.connect(zero_dv)
	options.add_child(zero)
	automatic.text = "松手自动复核"
	automatic.tooltip_text = "仅暂停时请求完整复核，执行仍需单独确认。"
	automatic.toggled.connect(func(_enabled): debounce.stop())
	options.add_child(automatic)
	for button in [orbital,fine_mode,locate,zero,automatic]:
		button.focus_mode = Control.FOCUS_NONE
	summary.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	summary.add_theme_font_size_override("font_size",13)
	add_child(summary)
	debounce.one_shot = true
	debounce.wait_time = .25
	debounce.timeout.connect(_review)
	add_child(debounce)
	visibility_changed.connect(func():
		if not is_visible_in_tree():
			reset())
	get_window().focus_exited.connect(finish_drag.bind(true))


func available() -> bool:
	return (is_visible_in_tree() and game.api.ready_state and game.api.paused and game.pilot!=""
		and editor.mode.selected==0 and editor.kind.selected==0 and not game.dock.visible
		and not game._cruise and not game.searching and editor.nodes.selected>=0
		and editor.nodes.selected<game.draft.size() and game.ui.feed.ready)


func _identity() -> Array:
	return [game._stamp(),game.api.header.get("metadata_revision",-1),field.model.reference,
		field.model.primary(game.pilot),game.draft[editor.nodes.selected].id]


func _signature() -> Array:
	return [game._edit_version,game.preview.get("token",""),editor.at.text,
		editor.vector[0].text,editor.vector[1].text,editor.vector[2].text,
		editor.delay.text,editor.horizon.text,editor.time_scale()]


func reset() -> void:
	active_axis = -1
	if field.grabbed=="node":
		field.grabbed = ""
	debounce.stop()
	identity = []
	signature = []
	impulse = []
	query.reset()
	sketch.clear()
	gizmo.hits.clear()
	field.node_layer.queue_redraw()
	bars.queue_redraw()


func _process(_delta: float) -> void:
	if not available():
		if not identity.is_empty():
			reset()
		if is_visible_in_tree():
			summary.text = "暂停后可拖动机动手柄"
			locate.disabled = true
		return
	var key := _identity()
	if key!=identity:
		reset()
		identity = key
	if signature!=_signature():
		_update()
	query.tick(game)


func _update() -> void:
	signature = _signature()
	query.reset()
	sketch.samples = []
	reviewed = not game.preview.is_empty() and game.preview_mode in ["manual","fit"]
	impulse = []
	var numbers: Array = editor.vector+[editor.at,editor.delay,editor.horizon]
	for box in numbers:
		if not box.text.is_valid_float() or not is_finite(box.text.to_float()):
			sketch.clear()
			_display()
			return
	impulse = [editor.vector[0].text.to_float(),editor.vector[1].text.to_float(),editor.vector[2].text.to_float()]
	var offset: float = editor.at.text.to_float()*editor.time_scale()
	var delay: float = editor.delay.text.to_float()
	var horizon: float = editor.horizon.text.to_float()*editor.time_scale()
	var time: float = game.api.time_s+delay+offset
	var index: int = editor.nodes.selected
	var nodes: Array = game.draft.duplicate()
	nodes[index] = {"id":nodes[index].id,"kind":"impulse","frame":"inertial","at_s":offset,
		"duration_s":0.,"vector":impulse}
	var first := true
	sketch.span_s = horizon-offset-delay
	for node in nodes:
		if node.at_s<offset:
			first = false
		elif node.at_s>offset:
			sketch.span_s = minf(sketch.span_s,node.at_s-offset)
	if offset<0. or delay<.05 or not is_finite(time):
		sketch.clear()
		_display()
		return
	if reviewed or sketch.state.get("time",-INF)!=time:
		sketch.clear()
		if reviewed:
			sketch.from_tracks(field.model,time,"ideal" if game.preview_mode=="fit" else "draft")
		elif first:
			sketch.from_tracks(field.model,time,"base")
		if sketch.state.is_empty() and active_axis==3:
			sketch.shift_epoch(field.model,drag_state,time)
	if not reviewed and is_finite(horizon) and horizon>=offset+delay and horizon<=game.manual_horizon():
		var ref: String = field.model.reference
		if ref=="" or game.ui.feed.slots.has(ref):
			query.offer({"body_id":game.pilot,"generation":game.api.body(game.pilot).generation,
				"selected":nodes[index].id,"reference":ref,"effective_s":game.api.time_s+delay,
				"nodes":nodes,"horizon_s":horizon})
	_display()


func receive(packet: Dictionary) -> void:
	if not query.receive(packet) or not available() or identity!=_identity() or signature!=_signature():
		return
	if not query.failed:
		sketch.accept(packet.result.points,impulse,game.ui.feed.inertial_shift,field.model.reference=="")
	_display()


func _display() -> void:
	var basis: Basis = sketch.axes()
	orbital.disabled = sketch.state.is_empty() or not basis.is_finite() or basis.determinant()<.5
	labels = ["R","T","N","T+"] if orbital.button_pressed and not orbital.disabled else ["X","Y","Z","T+"]
	locate.disabled = sketch.state.is_empty()
	sketch.update(field.model,impulse)
	var status := Catalog.t("已复核") if reviewed else Catalog.t("未复核")
	if not reviewed:
		if not sketch.samples.is_empty():
			status = Catalog.t("青线 IAS15 · 未复核")
		elif query.failed or query.pending.is_empty():
			status = Catalog.t("请检查节点与预测跨度")
		else:
			status = Catalog.t("试算中 · 未复核")
	var info := "Δv %.3f m/s   ·   "%magnitude()+status
	if not sketch.elements.is_empty():
		var orbit: Dictionary = sketch.elements
		var far := Solar.distance(orbit.apo) if is_finite(orbit.apo) else "∞"
		info += "\n"+Catalog.t("二体估算 · 近 %s   远 %s")%[Solar.distance(orbit.peri),far]
	summary.text = info
	summary.tooltip_text = Catalog.t("近远拱点为距主星中心的距离。金色虚线为二体估算或短时相对运动方向，青色试算线未做正式安全复核。")
	bars.queue_redraw()
	field.node_layer.queue_redraw()


func paint() -> void:
	if not available() or field.model.port_view or field.sky.visible or not field.model.review.event_frame.is_empty():
		return
	if not reviewed:
		sketch.paint(field.node_layer,field.near)
		var canvas: Control = field.node_layer
		var font := canvas.get_theme_default_font()
		var lines := summary.text.split("\n")
		for i in lines.size():
			var at := Vector2(20.,82.+i*19.)
			var color: Color = sketch.CONIC if i>0 else sketch.TRIAL
			canvas.draw_string_outline(font,at,lines[i],HORIZONTAL_ALIGNMENT_LEFT,-1,14,5,Color("#060b12"))
			canvas.draw_string(font,at,lines[i],HORIZONTAL_ALIGNMENT_LEFT,-1,14,color)
	gizmo.paint(field,self)


func locate_node() -> void:
	if not available() or sketch.state.is_empty():
		return
	var point: Vector3 = sketch.center(field.near)
	if not point.is_finite():
		return
	field.remember_view()
	field.external()
	field.near.frame_pair = false
	field.follow_origin = ""
	field.focus = field.near.origin_id
	field.pan = Vector2.ZERO
	var r: Vector3 = sketch.state.r
	var rotation: Basis = sketch.rotation(field.model,sketch.state.time)
	if sketch.relative_view(field.model):
		field.near.focus_offset = point
		field.goal = field.span
		field.refresh()
		return
	# Frame the estimated orbit, leaving room for the handles at the top.
	field.near.focus_offset = point-rotation*r
	var normal: Vector3 = r.cross(sketch.state.v)
	if not normal.is_zero_approx():
		field.camera = Basis.looking_at(-(rotation*normal).normalized(),(rotation*r).normalized())
	field.span = maxf(field.minimum(),r.length()*3.3)
	field.goal = field.span
	field.refresh()


func axes() -> Basis:
	if active_axis>=0:
		return drag_axes
	return sketch.axes() if orbital.button_pressed and not orbital.disabled else Basis.IDENTITY


func magnitude() -> float:
	return Vector3(impulse[0],impulse[1],impulse[2]).length() if impulse.size()==3 else 0.


func value(axis: int) -> float:
	if axis==3:
		return editor.at.text.to_float()*editor.time_scale()
	if impulse.size()!=3:
		return NAN
	var unit: Vector3 = axes()[axis]
	return impulse[0]*unit.x+impulse[1]*unit.y+impulse[2]*unit.z


func _extent(axis: int) -> float:
	if active_axis==axis:
		return drag_extent
	var base := 600. if axis==3 else 100.
	if axis!=3 and field.span>0. and field.span<10000. and sketch.relative_view(field.model):
		base = clampf(field.span*.005,.1,10.)
	if axis==3 and editor.horizon.text.is_valid_float():
		base = clampf(editor.horizon.text.to_float()*editor.time_scale(),1.,86400.)
	var magnitude := absf(value(axis))
	if not is_finite(magnitude) or magnitude<=base:
		return base
	return base*pow(2.,ceilf(log(magnitude/base)/log(2.)))


func units_per_pixel(axis: int, fine := false) -> float:
	var distance := maxf(1.,bars.size.x-LEFT-RIGHT)
	var span := _extent(axis)*(1. if axis==3 else 2.)
	return span/distance*(FINE if fine or fine_mode.button_pressed else 1.)


func begin_drag(axis: int) -> bool:
	if not available() or active_axis>=0 or game._pending!="" or axis<0 or axis>3:
		return false
	if identity!=_identity() or signature!=_signature() or impulse.size()!=3 or not is_finite(value(axis)):
		return false
	debounce.stop()
	start_text = [editor.vector[0].text,editor.vector[1].text,editor.vector[2].text,editor.at.text]
	start_value = value(axis)
	drag_value = start_value
	drag_extent = _extent(axis)
	drag_axes = axes()
	drag_state = sketch.state
	dirty = false
	active_axis = axis
	bars.queue_redraw()
	return true


func drag_pixels(delta_px: float, fine := false) -> void:
	if active_axis>=0:
		set_value(drag_value+delta_px*units_per_pixel(active_axis,fine))


func set_value(amount: float) -> void:
	if active_axis<0 or not is_finite(amount) or not available() or identity!=_identity():
		return
	if active_axis==3:
		amount = maxf(0.,amount)
	if drag_value==amount:
		return
	drag_value = amount
	if active_axis==3:
		editor.at.text = String.num(amount/editor.time_scale(),14)
	else:
		# Accumulate in scalar doubles from the drag origin. Projecting the
		# whole vector back and forth every frame would erase tiny fine edits.
		var axis: Vector3 = drag_axes[active_axis]
		for i in 3:
			if axis[i]!=0.:
				editor.vector[i].text = String.num(start_text[i].to_float()+(amount-start_value)*axis[i],14)
	if not dirty:
		dirty = true
		game.invalidate()
	_update()


func finish_drag(cancel := false) -> void:
	if active_axis<0:
		return
	active_axis = -1
	if field.grabbed=="node":
		field.grabbed = ""
	bars.queue_redraw()
	field.node_layer.queue_redraw()
	if not dirty or not available() or identity!=_identity():
		return
	if cancel:
		for i in 3:
			editor.vector[i].text = start_text[i]
		editor.at.text = start_text[3]
		_update()
	if editor.flush():
		editor.update_node_caption(editor.nodes.selected)
		if not cancel:
			_schedule_review()


func zero_dv() -> void:
	if not available() or active_axis>=0 or game._pending!="":
		return
	for box in editor.vector:
		box.text = "0"
	game.invalidate()
	_update()
	editor.flush()


func _schedule_review() -> void:
	if automatic.button_pressed and magnitude()>0.:
		queued = [identity,signature]
		debounce.start()


func _review() -> void:
	if (available() and active_axis<0 and automatic.button_pressed and game._pending==""
			and game._clock_request=="" and game.preview.is_empty() and queued==[_identity(),_signature()]):
		game.preview_plan("manual")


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
		var format := "%+.5f" if _extent(axis)<1. else "%+.3f"
		var text := format%value(axis) if is_finite(value(axis)) else "—"
		bars.draw_string(font,Vector2(end+21.,y+4),text,HORIZONTAL_ALIGNMENT_RIGHT,91,13,tint)
