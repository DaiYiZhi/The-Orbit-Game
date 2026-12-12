extends PanelContainer
## Draft changes invalidate only the preview, never a committed schedule.
const Sampling = preload("res://flight/sampling.gd")
const Plot = preload("res://flight/window_plot.gd")
const ORANGE := Color("#ff753d")
const WHITE := Color("#edf0ed")
const BLUE := Color("#9ec3d3")
const GRAY := Color("#97a6ad")
const CELL_REASON := {"coverage":"超出覆盖","order":"到达须晚于出发","budget":"超过 Δv 或燃料预算",
		"no_solution":"此组合无解","failed":"求解失败","estimate":"预计接近"}
signal notice(text: String)
signal scrub(time_s: float, side: String)
signal preview_changed(tracks: Dictionary, nodes: Array)
signal closed
var feed
var watch_ids := []
var preview_id := ""
var token := ""
var commit_id := ""
var window_id := ""
var epoch := 0.
var revision := 0
var pilot := ""
var target := ""
var primary := ""
var view_ref := ""
var saved := {}
var nodes := []
var port_mm_s := []
var constraint := {}
var draft_tracks := {}
var focus_index := 0
var serial := 0
var fields := {}
var dialog := ConfirmationDialog.new()
var expected := ""
var details := ""
var contents := VBoxContainer.new()
var heading := Label.new()
var status := Label.new()
var hint := Label.new()
var confirm_button: Button
var plot = Plot.new()
var match_speed := CheckBox.new()
var lock_dep := CheckBox.new()
var lock_arr := CheckBox.new()
var preset_name := Label.new()
var quick := false
var pending := false
var began := 0
var window_epoch := 0.
var window_basis := {}
var node_times := {}
var generation := -1
var selected_cell := {}
var pinned_time := NAN
var last_review := {}
var plate := VBoxContainer.new()
var draft := VBoxContainer.new()
var next_scan := 0
var horizon := 7200.


func _row(parent: Control) -> HBoxContainer:
	var r := HBoxContainer.new()
	r.add_theme_constant_override("separation",6)
	parent.add_child(r)
	return r


func _fill(item: Control) -> Control:
	item.size_flags_horizontal = SIZE_EXPAND_FILL
	return item


func _write(parent: Control, text: String, tint := WHITE, size_px := 14) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_color_override("font_color",tint)
	l.add_theme_font_size_override("font_size",size_px)
	parent.add_child(l)
	return l


func _button(parent: Control, text: String, call: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE
	b.pressed.connect(call)
	parent.add_child(b)
	return b


func _numeric_input(parent: Control, key: String, value: float, changed: Callable) -> LineEdit:
	var box := LineEdit.new()
	box.text = String.num(value,12)
	box.custom_minimum_size.x = 74
	box.select_all_on_focus = true
	_fill(box)
	parent.add_child(box)
	fields[key] = box
	box.text_changed.connect(func(_s): changed.call())
	return box


func _num(key: String) -> float:
	var value: String = fields[key].text.strip_edges()
	return value.to_float() if value.is_valid_float() else NAN


func _note(text: String) -> void:
	status.text = text
	if not visible:
		notice.emit(text)


func setup(stream) -> void:
	feed = stream
	hide()
	set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	offset_left = -555
	offset_right = -12
	offset_top = 60
	offset_bottom = -62
	add_child(contents)
	var bar := _row(contents)
	_fill(heading)
	heading.clip_text = true
	heading.add_theme_color_override("font_color",BLUE)
	bar.add_child(heading)
	_button(bar,"关闭",close)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.size_flags_vertical = SIZE_EXPAND_FILL
	contents.add_child(scroll)
	var inside := VBoxContainer.new()
	scroll.add_child(_fill(inside))
	inside.add_child(plate)
	inside.add_child(draft)
	_build_window()
	contents.add_child(status)
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status.add_theme_font_size_override("font_size",14)
	status.add_theme_color_override("font_color",ORANGE)
	var actions := _row(contents)
	_fill(_button(actions,"完整预览",request_preview))
	confirm_button = _button(actions,"核对并确认",ask_confirm)
	_fill(confirm_button)
	confirm_button.disabled = true
	dialog.title = "确认本次机动"
	dialog.ok_button_text = "确认提交"
	dialog.cancel_button_text = "返回编辑"
	add_child(dialog)
	dialog.confirmed.connect(confirm)
	feed.message.connect(_message)
	feed.lost.connect(reset)
	feed.snapshot.connect(_snapshot)


func _build_window() -> void:
	var modes := _row(plate)
	for pair in [["一键交会",1000.,true],["一键飞掠",5000.,false],["一键碰撞",0.,false]]:
		_fill(_button(modes,pair[0],func(): _preset(pair[1],pair[2])))
	_button(modes,"手动节点",_manual)
	var distance := _row(plate)
	_write(distance,"表面净距 m",GRAY)
	_numeric_input(distance,"clearance",1000.,_conditions_changed)
	match_speed.text = "匹配末速"
	match_speed.button_pressed = true
	match_speed.toggled.connect(func(_on): _conditions_changed())
	distance.add_child(match_speed)
	preset_name.custom_minimum_size.x = 82
	preset_name.add_theme_color_override("font_color",ORANGE)
	distance.add_child(preset_name)
	for mode in ["dep","arr"]:
		var r := _row(plate)
		_write(r,"出发 T+ s" if mode == "dep" else "到达 T+ s",GRAY)
		_numeric_input(r,mode+"0",0.,_conditions_changed)
		_write(r,"—",GRAY)
		_numeric_input(r,mode+"1",0.,_conditions_changed)
		var lock := lock_dep if mode == "dep" else lock_arr
		lock.text = "固定起值"
		lock.toggled.connect(func(_on): _conditions_changed())
		r.add_child(lock)
	var options := _row(plate)
	_write(options,"Δv 上限 m/s",GRAY)
	_numeric_input(options,"budget",12000.,_conditions_changed)
	_write(options,"误差 m",GRAY)
	_numeric_input(options,"epsilon",50.,_conditions_changed)
	_write(options,"m/s",GRAY)
	_numeric_input(options,"speed",.1,_conditions_changed)
	var terminal := _row(plate)
	_write(terminal,"末端相对速度 XYZ  m/s",GRAY)
	for key in ["vx","vy","vz"]:
		_numeric_input(terminal,key,0.,_conditions_changed)
	var shortcuts := _row(plate)
	_button(shortcuts,"以游标到达",_arrive_at_cursor)
	_fill(_button(shortcuts,"重算窗口",request_window))
	_fill(_button(shortcuts,"最低 Δv",func(): _choose(plot.best(false))))
	_fill(_button(shortcuts,"最早到达",func(): _choose(plot.best(true))))
	_button(shortcuts,"取消",_cancel_window)
	plate.add_child(plot)
	plot.inspect.connect(_inspect)
	plot.choose.connect(_choose)
	hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	hint.add_theme_font_size_override("font_size",14)
	hint.custom_minimum_size.y = 42
	plate.add_child(hint)
	var endpoints := _row(plate)
	_fill(_button(endpoints,"定位出发",func(): _jump("departure_s")))
	_fill(_button(endpoints,"定位到达",func(): _jump("arrival_s")))
	_fill(_button(endpoints,"生成节点草稿",_adopt))


func _snapshot() -> void:
	if not pilot.is_empty() and not feed.slots.has(pilot):
		reset()
		return
	if feed.frame.get("origin_changed",false):
		_cancel_window()
		selected_cell = {}
		plot.configure([],[])
		_invalidate()
		if visible:
			_note("物理原点已切换，请重新选窗或预览")
		return
	if (not preview_id.is_empty() and feed.frame.get("pilot","") != pilot) or (
			not port_mm_s.is_empty() and feed.frame.get("target","") != target):
		_invalidate()
		_note("操控船或接口已变化")
		return
	if (not preview_id.is_empty() and epoch != feed.clock) or (not window_id.is_empty() and (window_epoch != feed.clock or window_basis != feed.request_basis())):
		_cancel_window()
		_invalidate()
		_note("仿真时刻已改变，请暂停后重算")


func _process(_dt: float) -> void:
	var now := Time.get_ticks_msec()
	if next_scan and now >= next_scan:
		next_scan = 0
		if quick and visible:
			request_window()
	if pending and now-began > 45000:
		_invalidate()
		_note("完整预览超时，请重试")


func _cancel_window() -> void:
	next_scan = 0
	if not window_id.is_empty() and feed.ready:
		feed.command("flight.cancel_window",{"body_id":pilot})
	window_id = ""
	if quick:
		_note("已停止扫描 · 仅当前已算范围")


func _invalidate() -> void:
	if pending and feed.ready and not preview_id.is_empty():
		feed.command("maneuver.cancel_preview",{"body_id":pilot,"prediction_request_id":preview_id})
	revision += 1
	pending = false
	token = ""
	expected = ""
	preview_id = ""
	details = ""
	last_review = {}
	node_times = {}
	confirm_button.disabled = true
	dialog.hide()
	draft_tracks = {}
	preview_changed.emit({},[])


func reset() -> void:
	_cancel_window()
	_invalidate()
	hide()
	quick = false
	pilot = ""
	target = ""
	nodes = []
	saved = {}
	port_mm_s = []
	constraint = {}
	commit_id = ""
	selected_cell = {}
	status.text = ""
	generation = -1


func close() -> void:
	_cancel_window()
	hide()
	if quick and not saved.is_empty():
		_restore()
	closed.emit()


func set_view_reference(id: String) -> void:
	view_ref = id
	if id != "" and not draft_tracks.is_empty() and not draft_tracks.has(id):
		_invalidate()
		_note("当前草稿缺少该参考体轨迹，请重新预览")


func _bind(body_id: String, primary_id: String, view: String) -> void:
	if pilot != body_id:
		reset()
		pilot = body_id
	primary = primary_id
	view_ref = view
	show()


func _manual() -> void:
	if feed.frame.get("pilot","") != pilot:
		_note("当前仅供分析，请先接管 "+pilot)
		return
	_cancel_window()
	if not saved.is_empty():
		nodes = saved.nodes
		target = saved.target
		primary = saved.primary
		constraint = saved.constraint
		port_mm_s = saved.port
		saved = {}
	focus_index = 0
	open_manual(pilot,primary,view_ref,pinned_time)


func _arrive_at_cursor() -> void:
	if not is_finite(pinned_time) or pinned_time <= feed.clock:
		_note("请先固定未来时刻，再打开选窗")
		return
	fields.arr0.text = String.num(pinned_time,6)
	fields.dep0.text = String.num(feed.clock,6)
	fields.dep1.text = String.num((feed.clock+pinned_time)*.5,6)
	lock_dep.set_pressed_no_signal(false)
	lock_arr.set_pressed_no_signal(true)
	_conditions_changed()


func open(body_id: String, target_id: String, primary_id: String, view: String, pinned := NAN) -> void:
	if target_id.is_empty() or target_id == body_id:
		notice.emit("请选择另一艘航天器作为相遇目标")
		return
	_bind(body_id,primary_id,view)
	if not quick:
		saved = {"nodes":nodes.duplicate(true),"constraint":constraint.duplicate(true),"target":target,
				"port":port_mm_s.duplicate(),"primary":primary}
	_invalidate()
	quick = true
	target = target_id
	pinned_time = pinned
	plate.show()
	draft.hide()
	confirm_button.get_parent().hide()
	heading.text = "选窗     %s   →   %s     /     %s" % [pilot,target,primary]
	var start: float = pinned if is_finite(pinned) else feed.clock+60.
	fields.dep0.text = String.num(start,6)
	fields.dep1.text = String.num(start+1200.,6)
	fields.arr0.text = String.num(start+1500.,6)
	fields.arr1.text = String.num(start+4500.,6)
	lock_dep.set_pressed_no_signal(is_finite(pinned))
	lock_arr.set_pressed_no_signal(false)
	_conditions_changed()


func _preset(clearance: float, match_velocity: bool) -> void:
	fields.clearance.text = str(clearance)
	for key in ["vx","vy","vz"]:
		fields[key].text = "0"
	match_speed.set_pressed_no_signal(match_velocity)
	_conditions_changed()


func _conditions_changed() -> void:
	_cancel_window()
	selected_cell = {}
	plot.configure([],[])
	hint.text = ""
	fields.dep1.editable = not lock_dep.button_pressed
	fields.arr1.editable = not lock_arr.button_pressed
	for key in ["vx","vy","vz"]:
		fields[key].editable = match_speed.button_pressed
	var d := _num("clearance")
	if not is_finite(d) or d < 0.:
		preset_name.text = "净距无效"
		_note("输入非负净距")
		return
	preset_name.text = ("同速接触" if match_speed.button_pressed else "碰撞") if d == 0. else (
			"交会" if match_speed.button_pressed else "飞掠")
	_note("等待重算")
	next_scan = Time.get_ticks_msec()+310


func _axis(name_: String, locked: bool) -> Array:
	var start := _num(name_+"0")
	var end := start if locked else _num(name_+"1")
	if not is_finite(start) or not is_finite(end) or end < start or start < 0.:
		return []
	if start == end:
		return [start]
	var axis := []
	for i in 11:
		axis.append(lerpf(start,end,i/10.))
	return axis


func request_window() -> void:
	_cancel_window()
	var x := _axis("dep",lock_dep.button_pressed)
	var y := _axis("arr",lock_arr.button_pressed)
	if x.is_empty() or y.is_empty() or y.back() <= x.front():
		_note("时间范围无效，出发须早于到达")
		return
	for key in ["budget","epsilon","speed","clearance","vx","vy","vz"]:
		if not is_finite(_num(key)) or (_num(key)<0. and key not in ["vx","vy","vz"]):
			_note("请核对边界条件和误差输入")
			return
	if not feed.ready or not feed.timing.get("paused",false):
		_note("请暂停仿真后重算窗口")
		return
	plot.configure(x,y)
	selected_cell = {}
	window_epoch = feed.clock
	window_basis = feed.request_basis()
	var params := {"body_id":pilot,"target_body_id":target,"reference_body_id":primary,
			"departures_s":x,"arrivals_s":y,"budget_m_s":_num("budget"),"clearance_m":_num("clearance"),
			"position_tolerance_m":_num("epsilon"),"speed_tolerance_m_s":_num("speed")}
	if match_speed.button_pressed:
		params.relative_velocity_m_s = [_num("vx"),_num("vy"),_num("vz")]
	window_id = feed.command("flight.window",params)
	_note("计算中 · 单击格点保留候选，斜线表示不可选")


func _inspect(cell: Dictionary) -> void:
	if cell.is_empty():
		hint.text = "粗估只用于选窗 · 完整预览将复核沿途接触、到达偏差和油耗"
		return
	var summary := "T+ %.2f → %.2f s    航时 %.2f s    %s" % [
			cell.departure_s,cell.arrival_s,cell.arrival_s-cell.departure_s,CELL_REASON.get(cell.status,"")]
	if cell.has("delta_v_m_s"):
		var amounts := PackedStringArray()
		for node in cell.segments:
			amounts.append("%.2f" % node.delta_v_m_s)
		summary += "\nΔv  %s = %.2f m/s   燃料 %.2f kg   通过 %.2f m/s" % [
				" + ".join(amounts),cell.delta_v_m_s,cell.fuel_kg,cell.speed_m_s]
	hint.text = summary


func _choose(cell: Dictionary) -> void:
	if cell.is_empty():
		_note("当前已算范围内无可选方案")
		return
	_inspect(cell)
	if cell.status != "estimate":
		_note(CELL_REASON.get(cell.status,"不可选"))
		return
	selected_cell = cell
	plot.chosen = cell
	plot.queue_redraw()


func _jump(field: String) -> void:
	if not selected_cell.is_empty():
		scrub.emit(selected_cell[field],"right" if field == "arrival_s" else "left")


func _adopt() -> void:
	if selected_cell.is_empty() or window_epoch != feed.clock or window_basis != feed.request_basis():
		_note("先选取本次计算的有效格点")
		return
	if feed.frame.get("pilot","") != pilot:
		_note("当前仅供分析，请先接管 "+pilot)
		return
	_cancel_window()
	nodes = selected_cell.segments.duplicate(true)
	constraint = selected_cell.constraint.duplicate(true)
	constraint.merge(window_basis,true)
	if constraint.has("context_revision"):
		constraint.context_revision = int(constraint.context_revision)
	port_mm_s = []
	serial = maxi(nodes.size(),serial)
	focus_index = 0
	_show_draft()


func _restore() -> void:
	_invalidate()
	nodes = saved.nodes
	target = saved.target
	primary = saved.primary
	constraint = saved.constraint
	port_mm_s = saved.port
	saved = {}
	focus_index = 0
	quick = false
	if visible:
		if nodes.is_empty():
			close()
		else:
			_show_draft()


func _new_node(offset: float) -> Dictionary:
	serial += 1
	return {"id":"N%02d" % serial,"kind":"impulse","start_s":offset,"duration_s":0.,
			"isp_s":float(feed.bodies[pilot].tags.get("isp_s",1200.)),"delta_v_m_s":1.,
			"direction":{"mode":"frame","frame":"RTN","reference_body_id":primary,"vector":[0.,1.,0.]}}


func open_manual(body_id: String, primary_id: String, view: String, pinned := NAN) -> void:
	_bind(body_id,primary_id,view)
	if nodes.is_empty() or not port_mm_s.is_empty():
		_invalidate()
		port_mm_s = []
		constraint = {}
		target = ""
		nodes = [_new_node(maxf(0.,pinned-feed.clock) if is_finite(pinned) else 60.)]
		focus_index = 0
	_show_draft()


func open_translation(body_id: String, target_id: String, primary_id: String, view: String, mm_s: Array) -> void:
	_bind(body_id,primary_id,view)
	_invalidate()
	port_mm_s = mm_s.duplicate()
	target = target_id
	saved = {}
	constraint = {}
	nodes = [_new_node(0.)]
	nodes[0].id = "translation"
	focus_index = 0
	_show_draft()


func _show_draft() -> void:
	quick = false
	plate.hide()
	draft.show()
	confirm_button.get_parent().show()
	heading.text = "机动草稿     %s   /   %s" % [pilot,primary]
	for child in draft.get_children():
		draft.remove_child(child)
		child.queue_free()
	if not saved.is_empty():
		_button(draft,"取消候选，恢复进入选窗前的草稿",_restore)
	if not constraint.is_empty():
		_write(draft,"%s    %s    净距 %.6f m    Δv 上限 %.1f m/s" % [
				preset_name.text,target,constraint.clearance_m,constraint.budget_m_s],BLUE)
	if not port_mm_s.is_empty():
		_write(draft,"接口平移    %s   →   %s" % [pilot,target],BLUE)
		var port := _row(draft)
		for i in 3:
			_write(port,["横向","垂直","接近"][i],GRAY)
			_numeric_input(port,"port%d" % i,port_mm_s[i],_edit_translation)
		_write(draft,"单位 mm/s · 在本帧接口坐标换算，若姿态改变请重新预览",GRAY)
		_note("平移修正只修改草稿")
		return
	var bar := _row(draft)
	var select := OptionButton.new()
	for node in nodes:
		select.add_item("%s   +%.3f s" % [node.id,node.start_s])
	select.select(focus_index)
	select.item_selected.connect(func(i): focus_index = i; _show_draft())
	bar.add_child(_fill(select))
	_button(bar,"新增节点",_append_node)
	_button(bar,"删除",_remove_node).disabled = nodes.size() < 2
	var active: Dictionary = nodes[focus_index]
	var timing := _row(draft)
	_write(timing,"偏移 s",GRAY)
	_numeric_input(timing,"offset",active.start_s,_edit_node)
	_write(timing,"方向",GRAY)
	var frame := OptionButton.new()
	frame.add_item("惯性 XYZ")
	var refs := [""]
	for key in feed.order:
		if float(feed.bodies[key].get("m",0)) > 0.:
			refs.append(key)
			frame.add_item("RTN · "+key)
	frame.select(maxi(0,refs.find(active.direction.get("reference_body_id",""))))
	frame.item_selected.connect(func(i): _change_frame(refs[i]))
	timing.add_child(_fill(frame))
	var components := _row(draft)
	var axes := ["R","T","N"] if active.direction.mode == "frame" else ["X","Y","Z"]
	var v: Array = active.direction.vector
	var norm := sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2])
	for i in 3:
		_write(components,axes[i],BLUE)
		_numeric_input(components,"dv%d"%i,v[i]*active.delta_v_m_s/norm,_edit_node)
	_write(components,"m/s",GRAY)
	var jump := _row(draft)
	_fill(_button(jump,"点火前",func(): scrub.emit(node_times.get(active.id,feed.clock+active.start_s),"left")))
	_fill(_button(jump,"点火后",func(): scrub.emit(node_times.get(active.id,feed.clock+active.start_s),"right")))
	if not constraint.is_empty():
		_button(jump,"到达",func(): scrub.emit(constraint.arrival_s,"right"))
		_button(jump,"最近点",func():
			if last_review.has("closest_s"):
				scrub.emit(last_review.closest_s,"left")
			else:
				_note("请先完成预览"))
	var coverage := _row(draft)
	_write(coverage,"预测时长 s",GRAY)
	_numeric_input(coverage,"horizon",horizon,_edit_horizon)
	_write(draft,"全部节点",BLUE)
	for node in nodes:
		_write(draft,"%s    T+ %.3f s    Δv %.5f m/s    %s" % [
				node.id,feed.clock+node.start_s,node.delta_v_m_s,node.direction.get("reference_body_id","XYZ")])
	_note(details if not details.is_empty() else "调整节点后请完整预览 · 所有节点一次提交")


func _edit_horizon() -> void:
	_invalidate()
	horizon = _num("horizon")
	_note("预览时长已变更")


func _edit_translation() -> void:
	_invalidate()
	for i in 3:
		port_mm_s[i] = _num("port%d" % i)
	_note("修正值已改变，请重新预览")


func _change_frame(id: String) -> void:
	_invalidate()
	var active: Dictionary = nodes[focus_index]
	if id.is_empty():
		active.direction = {"mode":"vector","vector":active.direction.vector}
	else:
		primary = id
		active.direction = {"mode":"frame","frame":"RTN","reference_body_id":id,"vector":active.direction.vector}
	_show_draft()


func _edit_node() -> void:
	_invalidate()
	var active: Dictionary = nodes[focus_index]
	active.start_s = _num("offset")
	var x := _num("dv0")
	var y := _num("dv1")
	var z := _num("dv2")
	active.delta_v_m_s = sqrt(x*x+y*y+z*z)
	active.direction.vector = [x,y,z] if active.delta_v_m_s > 0. else [1.,0.,0.]
	_note("%s   Δv %.6f m/s · 编辑后需重新预览" % [active.id,active.delta_v_m_s])


func _append_node() -> void:
	_invalidate()
	nodes.append(_new_node(nodes.back().start_s+600.))
	focus_index = nodes.size()-1
	_show_draft()


func _remove_node() -> void:
	_invalidate()
	nodes.remove_at(focus_index)
	focus_index = mini(focus_index,nodes.size()-1)
	_show_draft()


func request_preview() -> void:
	if feed.frame.get("pilot","") != pilot or pilot.is_empty():
		_note("当前仅供分析，请先接管 "+pilot)
		return
	if not feed.ready or not feed.timing.get("paused",false) or not commit_id.is_empty():
		_note("需要先暂停仿真并等待上一份提交完成")
		return
	_invalidate()
	if not is_finite(horizon) or horizon <= 0.:
		_note("请输入正的预测时长")
		return
	var previous := -1.
	for node in nodes:
		if not is_finite(node.start_s) or node.start_s <= previous or node.start_s < 0. or not is_finite(node.delta_v_m_s):
			_note("请按顺序输入节点时刻和有效 Δv")
			return
		previous = node.start_s
	for v in port_mm_s:
		if not is_finite(v):
			_note("请核对平移速度")
			return
	var plan := {"schema":"cde2.maneuver-plan.v1","id":"flight-%d" % Time.get_ticks_usec(),
			"body_id":pilot,"scene_frame":feed.info.maneuver_capabilities.scene_frame,"revision":1,
			"name":"Godot · "+pilot,"segments":nodes.duplicate(true)}
	epoch = feed.clock
	var duration := maxf(horizon,previous+60.) if port_mm_s.is_empty() else 600.
	var request := {"body_id":pilot,"plan":plan,"reference_body_id":primary,"view_reference_body_id":view_ref,
			"effective_time_s":epoch,"samples":clampi(ceili(duration/12.)+1,121,1025),"horizon_s":duration,
			"edit_revision":revision,"watch_ids":watch_ids}
	if not target.is_empty():
		request.target_body_id = target
	if not port_mm_s.is_empty():
		request.port_mm_s = port_mm_s
	if not constraint.is_empty():
		var basis: Dictionary = feed.request_basis()
		for key in basis:
			if constraint.get(key)!=basis[key]:
				_note("选窗依据已变化，请重新计算")
				return
		request.constraint = constraint
	began = Time.get_ticks_msec()
	preview_id = feed.command("maneuver.preview",request)
	pending = not preview_id.is_empty()
	_note("正在隔离预览 · 核对全部节点和沿途接触" if pending else "连接不可用")


func _message(packet: Dictionary) -> void:
	if packet.get("stream_instance_id",feed.info.get("stream_instance_id")) != feed.info.get("stream_instance_id"):
		return
	if packet.get("type") == "maneuver_state":
		var updated := int(packet.context_revision)
		if generation >= 0 and generation != updated:
			_cancel_window()
			selected_cell = {}
			plot.configure([],[])
			_invalidate()
		generation = updated
	var id: String = str(packet.get("request_id",""))
	if id.is_empty() or packet.get("queued",false):
		return
	if id == window_id:
		if not packet.get("ok",true):
			window_id = ""
			_note(str(packet.get("error","选窗失败")))
		elif packet.get("progress",false):
			plot.add_cells(packet.cells)
			_note("当前已算范围    %d / %d 行" % [plot.cells.size(),plot.y_values.size()])
		elif packet.get("complete",false):
			window_id = ""
			_note("已算完本次范围 · 粗估不产生执行授权" if not plot.best(false).is_empty() else "无可选方案，悬停查看每个格点原因")
			_inspect(selected_cell)
	elif id == preview_id and pending and not packet.get("progress",false):
		pending = false
		if not packet.get("ok",false):
			_note(str(packet.get("error","预览失败")))
			return
		var result: Dictionary = packet.get("preview",{})
		if not result.get("complete",false) or packet.get("body_id") != pilot or int(packet.get("edit_revision",-1)) != revision or epoch != feed.clock or not feed.timing.get("paused",false) or not feed.matches_preview(result):
			_note("预览与当前草稿不一致，请重试")
			return
		draft_tracks = Sampling.preview_tracks(result)
		if not draft_tracks.has(pilot) or (not view_ref.is_empty() and not draft_tracks.has(view_ref)):
			_note("缺少所需参考体轨迹，请重新预览")
			return
		for node in result.nodes:
			if node.get("body_id",pilot)==pilot and node.has("time_s") and node.has("node_id") and node.get("plan_id",packet.get("plan_id"))==packet.get("plan_id"):
				node_times[node.node_id] = node.time_s
		preview_changed.emit(draft_tracks,result.nodes)
		var report: Dictionary = packet.get("review",{})
		last_review = report
		details = "%s   Δv %.4f m/s   燃料 %.4f kg" % [pilot,report.get("delta_v_m_s",0.),report.get("fuel_kg",0.)]
		if report.has("clearance_m"):
			details += "\n位置误差 %.3f m   到达相对速度 %.5f m/s   最小净距 %.3f m" % [report.position_error_m,report.arrival_speed_m_s,report.clearance_m]
			details += "\n最近点 T+ %.3f s" % report.closest_s
			if report.speed_error_m_s != null:
				details += "   速度残差 %.6f m/s" % report.speed_error_m_s
			if not selected_cell.is_empty():
				details += "   比粗估 Δv %+.3f m/s" % (report.delta_v_m_s-selected_cell.delta_v_m_s)
		if report.get("contact"):
			details += "\nJolt 预计首次接触 T+ %.4f s" % report.contact.time_s
		if report.get("failures",[]).size() > 0:
			details += "\n"+" · ".join(report.failures)
		_note(details)
		token = str(packet.get("preview_token",""))
		confirm_button.disabled = token.is_empty()
	elif id == commit_id:
		commit_id = ""
		if packet.get("ok",false):
			_note("已接受节点    "+"  ".join(packet.get("accepted_nodes",[])))
		else:
			_note(str(packet.get("error","提交失败")))


func ask_confirm() -> void:
	if token.is_empty() or pending or not commit_id.is_empty():
		return
	expected = token
	var lines := PackedStringArray([details])
	if not port_mm_s.is_empty():
		lines.append("接口平移 %s    %s mm/s" % [target,str(port_mm_s)])
	else:
		for node in nodes:
			lines.append("%s   T+ %.3f s   %.6f m/s    %s %s" % [node.id,epoch+node.start_s,
					node.delta_v_m_s,node.direction.get("reference_body_id","XYZ"),str(node.direction.vector)])
	dialog.dialog_text = "\n".join(lines)
	dialog.popup_centered()


func confirm() -> void:
	if not token.is_empty() and expected == token and feed.clock == epoch and feed.timing.get("paused",false) and feed.frame.get("pilot","") == pilot:
		commit_id = feed.command("maneuver.commit",{"body_id":pilot,"preview_token":token})
		_invalidate()
		_note("等待运行时回执" if not commit_id.is_empty() else "连接不可用")
	else:
		_note("预览已失效")
