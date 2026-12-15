extends PanelContainer
## Draft changes invalidate only the preview, never a committed schedule.
const Sampling = preload("res://flight/sampling.gd")
const Plot = preload("res://flight/window_plot.gd")
const ShipPicker = preload("res://flight/ship_picker.gd")
const ORANGE := Color("#ff995b")
const WHITE := Color("#edf0ed")
const BLUE := Color("#9ec3d3")
const GRAY := Color("#97a6ad")
const CELL_REASON := {"coverage":"超出覆盖","order":"到达须晚于出发","budget":"超过 Δv 或燃料预算",
		"surface":"近心点净空不足","surface_review":"点火复核未通过",
		"no_solution":"此组合无解","failed":"求解失败","estimate":"预计接近"}
signal notice(text: String)
signal scrub(time_s: float, side: String)
signal preview_changed(tracks: Dictionary, nodes: Array)
signal take_control(body_id: String)
signal handles_changed
signal locate_node
signal closed
var feed
var shared_pilot: Callable
var submitted := {}
var execution := []
var library = preload("res://flight/plan_library.gd").new()
var preview_watch: Callable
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
var ideal_tracks := {}
var burn_fit := {}
var burn_mode := "auto"
var engine_thrust := 0.
var execution_mode: OptionButton
var nose_frame := -1
var focus_index := 0
var serial := 0
var fields := {}
var dialog := ConfirmationDialog.new()
var confirmation := TextEdit.new()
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
var scroll := ScrollContainer.new()
var ships := ShipPicker.new()
var choosing_target := false
var source_button: Button
var target_button: Button
var swap_button: Button
var control_button: Button
var pause_button: Button
var scan_button: Button
var adopt_button: Button
var preview_candidate: Button
var quick_actions: HBoxContainer
var advanced := VBoxContainer.new()
var route_row: HBoxContainer
var reserve_row: HBoxContainer
var preference := OptionButton.new()
var route_button: Button
var route_summary: Label
var window_optimizer := {}
var route_alternatives := []
var picked_during_scan := false
var waiting_for_pilot := false
var control_deadline := 0
var node_selector: OptionButton
var node_labels: Array[Label] = []
var handles
var auto_preview := false
var next_scan := 0
var horizon := 7200.
signal step_requested(days: float)
var journey = preload("res://flight/transfer_panel.gd").new()
var tour = preload("res://flight/tour_panel.gd").new()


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


func controlled_pilot() -> String:
	if feed.scene.is_empty() and shared_pilot.is_valid():
		return shared_pilot.call()
	return feed.frame.get("pilot","")


func setup(stream, chosen_pilot := Callable()) -> void:
	feed = stream
	shared_pilot = chosen_pilot
	library.setup(self)
	hide()
	custom_minimum_size.x = 548
	size_flags_vertical = SIZE_EXPAND_FILL
	add_child(contents)
	var bar := _row(contents)
	_fill(heading)
	heading.clip_text = true
	heading.add_theme_color_override("font_color",BLUE)
	bar.add_child(heading)
	_button(bar,"关闭",close)
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.size_flags_vertical = SIZE_EXPAND_FILL
	contents.add_child(scroll)
	var inside := VBoxContainer.new()
	scroll.add_child(_fill(inside))
	inside.add_child(ships)
	ships.hide()
	ships.chosen.connect(_choose_ship)
	ships.canceled.connect(_hide_picker)
	inside.add_child(plate)
	inside.add_child(journey)
	journey.setup(self)
	inside.add_child(tour)
	tour.setup(self)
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
	confirmation.editable = false
	confirmation.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	dialog.add_child(confirmation)
	dialog.confirmed.connect(confirm)
	feed.message.connect(_message)
	feed.lost.connect(reset)
	feed.snapshot.connect(_snapshot)
	feed.catalog.connect(_catalog)


func _build_window() -> void:
	var pair_row := _row(plate)
	source_button = _button(pair_row,"",func(): _pick_ship(false))
	swap_button = _button(pair_row,"互换",_swap)
	target_button = _button(pair_row,"",func(): _pick_ship(true))
	for button in [source_button,target_button]:
		_fill(button)
		button.clip_text = true
		button.add_theme_color_override("font_color",BLUE)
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
	var more := _button(distance,"时间与预算 ▾",func(): advanced.visible = not advanced.visible)
	more.toggle_mode = true
	route_row = _row(plate)
	_write(route_row,"航线建议",BLUE)
	for choice in ["均衡","省油","早到","手选"]:
		preference.add_item(choice)
	preference.item_selected.connect(func(_i): _conditions_changed())
	route_row.add_child(_fill(preference))
	route_button = _button(route_row,"选中推荐",func(): _choose(plot.recommendation))
	route_button.add_theme_color_override("font_color",Color("#70ead1"))
	route_button.tooltip_text = "选择图中菱形标记的粗估方案，不执行机动"
	plate.add_child(advanced)
	advanced.hide()
	for mode in ["dep","arr"]:
		var r := _row(advanced)
		_write(r,"出发 T+ s" if mode == "dep" else "到达 T+ s",GRAY)
		_numeric_input(r,mode+"0",0.,_conditions_changed)
		_write(r,"—",GRAY)
		_numeric_input(r,mode+"1",0.,_conditions_changed)
		var lock := lock_dep if mode == "dep" else lock_arr
		lock.text = "固定起值"
		lock.toggled.connect(func(_on): _conditions_changed())
		r.add_child(lock)
	var options := _row(advanced)
	_write(options,"Δv 上限 m/s",GRAY)
	_numeric_input(options,"budget",12000.,_conditions_changed)
	_write(options,"误差 m",GRAY)
	_numeric_input(options,"epsilon",50.,_conditions_changed)
	_write(options,"m/s",GRAY)
	_numeric_input(options,"speed",.1,_conditions_changed)
	var terminal := _row(advanced)
	_write(terminal,"末端相对速度 XYZ  m/s",GRAY)
	for key in ["vx","vy","vz"]:
		_numeric_input(terminal,key,0.,_conditions_changed)
	reserve_row = _row(advanced)
	_write(reserve_row,"保留燃料 kg",GRAY)
	_numeric_input(reserve_row,"reserve",0.,_conditions_changed)
	_write(reserve_row,"只约束推荐及其草稿，手选格点不受限",BLUE,13)
	var endpoints := _row(advanced)
	_fill(_button(endpoints,"以游标到达",_arrive_at_cursor))
	_fill(_button(endpoints,"定位出发",func(): _jump("departure_s")))
	_fill(_button(endpoints,"定位到达",func(): _jump("arrival_s")))
	var shortcuts := _row(plate)
	scan_button = _button(shortcuts,"重算窗口",request_window)
	_fill(scan_button)
	_fill(_button(shortcuts,"最低 Δv",func(): _choose(plot.best(false))))
	_fill(_button(shortcuts,"最早到达",func(): _choose(plot.best(true))))
	_button(shortcuts,"停止",_cancel_window)
	route_summary = _write(plate,"",Color("#70ead1"))
	route_summary.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	route_summary.hide()
	plate.add_child(plot)
	plot.inspect.connect(_inspect)
	plot.choose.connect(_choose)
	hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	hint.add_theme_font_size_override("font_size",14)
	hint.custom_minimum_size.y = 42
	plate.add_child(hint)
	quick_actions = _row(contents)
	control_button = _button(quick_actions,"接管本船",_take_control)
	pause_button = _button(quick_actions,"暂停仿真",func(): feed.command("runtime_timing",{"paused":true}))
	adopt_button = _button(quick_actions,"生成节点草稿",_adopt)
	preview_candidate = _button(quick_actions,"完整预览候选",_preview_candidate)
	preview_candidate.add_theme_color_override("font_color",ORANGE)
	for button in [control_button,pause_button,adopt_button,preview_candidate]:
		_fill(button)
	quick_actions.hide()


func _pick_ship(choose_target: bool) -> void:
	choosing_target = choose_target
	plate.hide()
	quick_actions.hide()
	scroll.scroll_vertical = 0
	ships.open(feed,pilot,choose_target)


func _hide_picker() -> void:
	journey.hide()
	tour.hide()
	ships.hide()
	plate.visible = quick
	quick_actions.visible = quick
	scroll.scroll_vertical = 0


func _choose_ship(id: String) -> void:
	if not _eligible(id):
		_note("航天器已不可用，请重新选择")
		return
	_hide_picker()
	if choosing_target:
		_set_pair(pilot,id)
	else:
		_set_pair(id,target)
		if target.is_empty():
			_pick_ship(true)


func _swap() -> void:
	_set_pair(target,pilot)


func _eligible(id: String) -> bool:
	return not id.is_empty() and feed.bodies.has(id) and id in feed.info.get("maneuver_capabilities",{}).get("target_ids",[])


func _set_pair(body_id: String, target_id: String) -> void:
	if not window_id.is_empty():
		_cancel_window()
	pilot = body_id if _eligible(body_id) else ""
	primary = ShipPicker.primary_for(feed,pilot)
	target = target_id if _eligible(target_id) and target_id!=pilot else ""
	if not pilot.is_empty() and ShipPicker.primary_for(feed,target)!=primary:
		target = ""
	waiting_for_pilot = false
	_conditions_changed()


func _can_scan() -> bool:
	return (not pilot.is_empty() and not target.is_empty() and pilot!=target and not primary.is_empty()
			and ShipPicker.primary_for(feed,target)==primary and not waiting_for_pilot)


func _refresh_pair() -> void:
	var controlled: bool = not pilot.is_empty() and controlled_pilot()==pilot
	var paused: bool = feed.timing.get("paused",false)
	var locked: bool = feed.frame.get("attitudes",{}).get(pilot,{}).get("locked_to")!=null
	heading.text = "快捷机动    /    "+(ShipPicker.primary_name(primary) if primary!="" else "选择两艘同主星航天器")
	source_button.text = "本船    "+(ShipPicker.name_for(feed,pilot) if pilot!="" else "选择航天器")
	target_button.text = "目标    "+(ShipPicker.name_for(feed,target) if target!="" else "选择航天器")
	source_button.tooltip_text = source_button.text
	target_button.tooltip_text = target_button.text
	source_button.disabled = waiting_for_pilot
	target_button.disabled = pilot.is_empty() or waiting_for_pilot
	swap_button.disabled = not _can_scan()
	control_button.disabled = pilot.is_empty() or controlled or waiting_for_pilot or locked
	control_button.text = "已锁定" if locked else ("已接管" if controlled else ("等待接管" if waiting_for_pilot else "接管本船"))
	pause_button.visible = not paused
	scan_button.disabled = not _can_scan() or not paused
	adopt_button.disabled = not controlled or not paused or locked or selected_cell.is_empty()
	preview_candidate.disabled = adopt_button.disabled
	route_row.visible = _transport()
	reserve_row.visible = route_row.visible and preference.selected!=3
	route_button.visible = reserve_row.visible
	route_button.disabled = plot.recommendation.is_empty() or not paused or not _can_scan()
	adopt_button.text = "编辑推荐节点" if is_same(selected_cell,plot.recommendation) and not selected_cell.is_empty() else "生成节点草稿"


func _take_control() -> void:
	if not _eligible(pilot) or control_button.disabled:
		return
	# A role change advances the authoritative frame. Never reuse its old grid.
	waiting_for_pilot = true
	control_deadline = Time.get_ticks_msec()+6000
	_conditions_changed()
	take_control.emit(pilot)


func _preview_candidate() -> void:
	if _adopt():
		request_preview()


func _catalog() -> void:
	generation = int(feed.info.get("context_revision",-1))
	if not pilot.is_empty() and not _eligible(pilot):
		reset()
	elif not preview_id.is_empty():
		_invalidate()
		_note("对象目录已更新，需重新预览")


func _snapshot() -> void:
	if not pilot.is_empty() and not feed.slots.has(pilot):
		reset()
		return
	if quick and not target.is_empty() and not feed.slots.has(target):
		_set_pair(pilot,"")
		_note("目标已离开，请重新选择")
		return
	if quick and waiting_for_pilot and controlled_pilot()==pilot:
		waiting_for_pilot = false
		_conditions_changed()
		return
	if feed.frame.get("origin_changed",false):
		_cancel_window()
		_clear_recommendation()
		selected_cell = {}
		plot.configure([],[])
		_invalidate()
		if quick:
			_refresh_pair()
		if visible:
			_note("物理原点已切换，请重新选窗或预览")
		return
	if not preview_id.is_empty() and nose_frame>=0 and feed.frame.frame_sequence!=nose_frame:
		_invalidate()
		_note("船头指向或仿真帧已变化，请重新预览")
		return
	if (not preview_id.is_empty() and controlled_pilot() != pilot) or (
			not quick and not port_mm_s.is_empty() and feed.frame.get("target","") != target):
		_invalidate()
		_note("操控船或接口已变化")
		return
	if quick and not plot.x_values.is_empty() and (window_epoch!=feed.clock or window_basis!=feed.request_basis()):
		_conditions_changed()
	elif not preview_id.is_empty() and not constraint.is_empty() and window_basis!=feed.request_basis():
		_invalidate()
		_note("选窗依据已变化，请返回选窗重新计算")
	elif not preview_id.is_empty() and epoch != feed.clock:
		_cancel_window()
		_invalidate()
		_note("仿真时刻已改变，请暂停后重算")


func _process(_dt: float) -> void:
	var now := Time.get_ticks_msec()
	if waiting_for_pilot and now>=control_deadline:
		waiting_for_pilot = false
		_refresh_pair()
		_note("未收到接管确认，请重新接管本船")
	if next_scan and now >= next_scan:
		next_scan = 0
		if quick and visible:
			request_window()
	if pending and now-began > 45000:
		_invalidate()
		_note("完整预览超时，请重试")


func _cancel_window() -> void:
	next_scan = 0
	if not window_id.is_empty():
		if feed.ready:
			feed.command("flight.cancel_window",{"body_id":pilot})
		if quick and visible:
			_note("已停止扫描 · 仅当前已算范围")
	window_id = ""


func _invalidate(clear_display := true) -> void:
	if pending and feed.ready and not preview_id.is_empty():
		feed.command("maneuver.cancel_preview",{"body_id":pilot,"prediction_request_id":preview_id})
	revision += 1
	pending = false
	token = ""
	expected = ""
	preview_id = ""
	details = ""
	last_review = {}
	submitted = {}
	node_times = {}
	confirm_button.disabled = true
	dialog.hide()
	draft_tracks = {}
	ideal_tracks = {}
	burn_fit = {}
	nose_frame = -1
	if clear_display:
		preview_changed.emit({},[])


func reset() -> void:
	tour.group = ""
	tour.active_events = []
	journey.last_target = ""
	journey.remaining_at = 0.
	journey.correction_at = 0.
	library.reset()
	_cancel_window()
	_invalidate()
	hide()
	quick = false
	handles = null
	auto_preview = false
	burn_mode = "auto"
	engine_thrust = 0.
	waiting_for_pilot = false
	_hide_picker()
	pilot = ""
	target = ""
	nodes = []
	saved = {}
	port_mm_s = []
	constraint = {}
	commit_id = ""
	selected_cell = {}
	preference.select(0)
	fields.reserve.text = "0"
	_clear_recommendation()
	status.text = ""
	execution = []
	horizon = 7200.
	# Opening a new pilot's draft may reset the panel *after* flight.roles
	# advanced the session. The catalog only carries the initial revision.
	generation = maxi(feed.prediction_context,int(feed.info.get("context_revision",-1)))


func close() -> void:
	library.abort_prompt.hide()
	library.document.hide()
	library.request_id = ""
	_cancel_window()
	waiting_for_pilot = false
	hide()
	if quick and not saved.is_empty():
		_restore()
	closed.emit()


func before_step() -> void:
	# Preserve manual offsets. A transfer candidate belongs to its old epoch.
	close()
	if not saved.is_empty():
		_load_saved()
	_invalidate()


func set_view_reference(id: String) -> void:
	view_ref = id
	# Changing the chart origin does not edit the plan. A missing column
	# can hide this overlay, but must not erase a validated preview.
	if id != "" and not draft_tracks.is_empty() and (not draft_tracks.has(id) or (
			not ideal_tracks.is_empty() and not ideal_tracks.has(id))):
		_note("当前预览缺少该参考体。切回原参考系或重新预览可查看轨迹。")
	elif not token.is_empty():
		_note(preview_details())


func _bind(body_id: String, primary_id: String, view: String) -> void:
	if pilot != body_id:
		reset()
		pilot = body_id
	if engine_thrust==0.:
		engine_thrust = default_thrust()
	primary = primary_id
	view_ref = view
	show()


func _manual() -> void:
	if pilot.is_empty() or controlled_pilot() != pilot:
		_note("当前仅供分析，请先接管 "+pilot)
		return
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


func open_quick(body_id: String, target_id: String, view: String, pinned := NAN) -> void:
	open(body_id,target_id,ShipPicker.primary_for(feed,body_id),view,pinned)


func open(body_id: String, target_id: String, primary_id: String, view: String, pinned := NAN) -> void:
	if not quick:
		library.reset()
		saved = {"pilot":pilot,"nodes":nodes.duplicate(true),"constraint":constraint.duplicate(true),
				"burn_mode":burn_mode,"engine_thrust":engine_thrust,
				"target":target,"port":port_mm_s.duplicate(),"primary":primary,"horizon":horizon}
		burn_mode = "auto"
		engine_thrust = 0.
	_invalidate()
	handles = null
	nodes = []
	constraint = {}
	port_mm_s = []
	show()
	quick = true
	view_ref = view
	pinned_time = pinned
	_hide_picker()
	draft.hide()
	confirm_button.get_parent().hide()
	var start: float = pinned if is_finite(pinned) else feed.clock+60.
	fields.dep0.text = String.num(start,6)
	fields.dep1.text = String.num(start+1200.,6)
	fields.arr0.text = String.num(start+1500.,6)
	fields.arr1.text = String.num(start+4500.,6)
	lock_dep.set_pressed_no_signal(is_finite(pinned))
	lock_arr.set_pressed_no_signal(false)
	_set_pair(body_id,target_id)
	if "transfer" in feed.info.get("scene",{}).get("capabilities",[]):
		_set_pair("SC-01","")
		if feed.scene=="journey" and tour.active_events.is_empty():
			journey.show_panel()
		else:
			tour.display()
		return
	if pilot.is_empty():
		_pick_ship(false)
	elif target.is_empty():
		_pick_ship(true)
	elif primary_id!=primary:
		_note("已按本船主星重新选窗")


func _preset(clearance: float, match_velocity: bool) -> void:
	fields.clearance.text = str(clearance)
	for key in ["vx","vy","vz"]:
		fields[key].text = "0"
	match_speed.set_pressed_no_signal(match_velocity)
	_conditions_changed()


func _transport() -> bool:
	var distance := _num("clearance")
	return (not feed.scene.is_empty() and is_finite(distance) and distance>0. and match_speed.button_pressed
			and _num("vx")==0. and _num("vy")==0. and _num("vz")==0.)


func _clear_recommendation() -> void:
	window_optimizer = {}
	route_alternatives.clear()
	picked_during_scan = false
	plot.recommendation = {}
	route_button.disabled = true
	route_summary.hide()


func _conditions_changed() -> void:
	if tour.visible:
		tour.changed()
		return
	if journey.visible:
		journey.changed()
		return
	_cancel_window()
	_clear_recommendation()
	selected_cell = {}
	plot.configure([],[])
	_refresh_pair()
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
	if waiting_for_pilot:
		_note("等待本船接管回执，随后按新帧重算")
		return
	if not _can_scan():
		_note("选择本船和目标即可只读估算，预览前请接管本船")
		return
	if not feed.timing.get("paused",false):
		_note("请暂停仿真，再计算时间窗口")
		return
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
	_clear_recommendation()
	selected_cell = {}
	plot.configure([],[])
	_refresh_pair()
	if not quick or not _can_scan() or not _eligible(pilot) or not _eligible(target):
		_note("请选择同一主星下不同的本船和目标")
		return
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
	if _transport() and preference.selected!=3:
		var reserve := _num("reserve")
		if not is_finite(reserve) or reserve<0.:
			_note("请在时间与预算中输入非负的保留燃料量")
			return
		window_optimizer = {"time_weight":[.5,0.,1.][preference.selected],"reserve_kg":reserve}
	plot.configure(x,y)
	window_epoch = feed.clock
	window_basis = feed.request_basis()
	var params := {"body_id":pilot,"target_body_id":target,"reference_body_id":primary,
			"departures_s":x,"arrivals_s":y,"budget_m_s":_num("budget"),"clearance_m":_num("clearance"),
			"position_tolerance_m":_num("epsilon"),"speed_tolerance_m_s":_num("speed")}
	if match_speed.button_pressed:
		params.relative_velocity_m_s = [_num("vx"),_num("vy"),_num("vz")]
	if not window_optimizer.is_empty():
		params.optimizer = window_optimizer
	window_id = feed.command("flight.window",params)
	_note("计算中 · 单击格点保留候选，斜线表示不可选" if window_id!="" else "连接不可用，请重试")


func _finish_window(packet: Dictionary) -> void:
	window_id = ""
	_inspect(selected_cell)
	if window_optimizer.is_empty() or not packet.get("optimization") is Dictionary:
		_note("单击格点选取方案，或选择最低 Δv、最早到达" if not plot.best(false).is_empty() else "无可选方案，悬停查看每个格点原因")
		return
	var result: Dictionary = packet.optimization
	if (result.get("reserve_kg")!=window_optimizer.reserve_kg
			or result.get("time_weight")!=window_optimizer.time_weight):
		_note("航线建议与本次条件不符，请重新计算")
		return
	route_summary.show()
	if result.get("status")=="no_feasible":
		route_summary.text = ("无推荐 · 预计余油不满足保留量，可调整时间与预算。手选格点不受此限制。"
				if result.get("reason")=="reserve" else "无可行航线 · 请扩大出发或到达时间范围，或调整预算。")
		_note("保留手选方案" if not selected_cell.is_empty() else "悬停格点可查看粗估详情")
		return
	var candidate = result.get("candidate")
	if (result.get("status")!="recommended" or not candidate is Dictionary
			or candidate.get("status")!="estimate" or candidate.get("segments",[]).is_empty()
			or candidate.get("constraint",{}).get("target_body_id")!=target
			or candidate.constraint.get("reserve_kg")!=window_optimizer.reserve_kg):
		route_summary.text = "推荐方案不完整，请重算或手选格点"
		return
	# Keep the refined solution separate even when its times coincide with
	# a grid cell. Only this copy carries the minimum fuel constraint.
	plot.recommendation = candidate.duplicate(true)
	route_alternatives = result.get("alternatives",[]).duplicate(true)
	var reason: String = ["兼顾耗油和到达时间","优先节省燃料","优先提早到达"][preference.selected]
	var arc := "绕行一圈 · 网格显示零圈" if candidate.get("revolutions",0)==1 else "零圈转移"
	route_summary.text = "◇ 推荐粗估 · %s    %s    预计剩余 %.2f kg"%[reason,arc,result.remaining_kg]
	var gain := PackedStringArray()
	if result.saved_vs_earliest_kg>0.:
		gain.append("比最早方案省 %.2f kg"%result.saved_vs_earliest_kg)
	if result.earlier_vs_cheapest_s>0.:
		gain.append("比最省油方案早 %.1f s"%result.earlier_vs_cheapest_s)
	if not gain.is_empty():
		route_summary.text += "\n"+"    ".join(gain)
	else:
		route_summary.text += "\n与最省油、最早到达的方案持平"
	if not picked_during_scan and selected_cell.is_empty():
		_choose(plot.recommendation)
	else:
		_refresh_pair()
		_note("保留手选结果 · 点击菱形或「选中推荐」可切换，手选不受保留燃料限制")


func _inspect(cell: Dictionary) -> void:
	if cell.is_empty():
		hint.text = "红色斜线表示近心点过低 · 可调整出发和到达时间重新选窗"
		return
	var summary := "T+ %.2f → %.2f s    航时 %.2f s    %s" % [
			cell.departure_s,cell.arrival_s,cell.arrival_s-cell.departure_s,CELL_REASON.get(cell.status,"")]
	if cell.has("periapsis_altitude_m"):
		summary += "    近心点高度 %.3f km"%(cell.periapsis_altitude_m*.001)
	if cell.has("surface_clearance_m"):
		summary += "\n复核地表净空 %.3f km    请改选其他格点"%(cell.surface_clearance_m*.001)
	if cell.has("delta_v_m_s"):
		var amounts := PackedStringArray()
		for node in cell.segments:
			amounts.append("%.2f" % node.delta_v_m_s)
		summary += "\nΔv  %s = %.2f m/s   燃料 %.2f kg   通过 %.2f m/s" % [
				" + ".join(amounts),cell.delta_v_m_s,cell.fuel_kg,cell.speed_m_s]
	hint.text = summary


func _choose(cell: Dictionary) -> void:
	if not window_id.is_empty():
		picked_during_scan = true
	if cell.is_empty():
		_note("当前已算范围内无可选方案")
		return
	_inspect(cell)
	if cell.status != "estimate":
		selected_cell = {}
		plot.chosen = {}
		plot.queue_redraw()
		_refresh_pair()
		_note(CELL_REASON.get(cell.status,"不可选"))
		return
	selected_cell = cell
	plot.chosen = cell
	plot.queue_redraw()
	_refresh_pair()
	if controlled_pilot()!=pilot:
		_note("只读估算 · 接管本船后将按新帧重算，再选取候选预览")
	elif is_same(cell,plot.recommendation):
		_note("已选推荐 · 请完整预览，核对实际耗油与到达误差")
	elif window_optimizer.get("reserve_kg",0.)>0.:
		_note("已手选格点 · 不应用推荐方案的保留燃料限制")
	else:
		_note("已选候选 · 可编辑节点或直接完整预览，预览不会执行")


func _jump(field: String) -> void:
	if not selected_cell.is_empty():
		scrub.emit(selected_cell[field],"right" if field == "arrival_s" else "left")


func _adopt() -> bool:
	if not quick or selected_cell.is_empty() or window_epoch != feed.clock or window_basis != feed.request_basis():
		_note("先选取本次计算的有效格点")
		return false
	if controlled_pilot() != pilot:
		_note("当前仅供分析，请先接管 "+pilot)
		return false
	if (not _can_scan() or not feed.timing.get("paused",false) or selected_cell.get("status")!="estimate"
			or selected_cell.get("constraint",{}).get("target_body_id")!=target or selected_cell.get("segments",[]).is_empty()):
		_note("候选与当前船只或时间不一致，请重新选窗")
		return false
	_cancel_window()
	nodes = selected_cell.segments.duplicate(true)
	constraint = selected_cell.constraint.duplicate(true)
	constraint.merge(window_basis,true)
	if constraint.has("context_revision"):
		constraint.context_revision = int(constraint.context_revision)
	var coverage := float(feed.info.get("scene",{}).get("coverage_s",INF))
	horizon = minf(coverage,constraint.arrival_s+120.)-feed.clock
	port_mm_s = []
	serial = maxi(nodes.size(),serial)
	focus_index = 0
	_show_draft()
	return true


func _load_saved() -> void:
	handles = null
	pilot = saved.pilot
	burn_mode = saved.burn_mode
	engine_thrust = saved.engine_thrust
	horizon = saved.horizon
	nodes = saved.nodes
	target = saved.target
	primary = saved.primary
	constraint = saved.constraint
	port_mm_s = saved.port
	saved = {}
	focus_index = 0
	quick = false
	selected_cell = {}


func _restore() -> void:
	_invalidate()
	_load_saved()
	_hide_picker()
	if visible:
		if nodes.is_empty():
			close()
		else:
			_show_draft()


func _new_node(offset: float) -> Dictionary:
	# Handles always describe the instantaneous reference trajectory.
	serial += 1
	while nodes.any(func(n): return n.id == "N%02d" % serial):
		serial += 1
	return {"id":"N%02d" % serial,"kind":"impulse","start_s":offset,"duration_s":0.,
			"isp_s":float(feed.bodies[pilot].get("tags",{}).get("isp_s",300. if feed.scene.is_empty() else 1200.)),"delta_v_m_s":1.,
			"direction":{"mode":"frame","frame":"RTN","reference_body_id":primary,"vector":[0.,1.,0.]}}


func default_thrust() -> float:
	var value = feed.bodies.get(pilot,{}).get("tags",{}).get("thrust_n")
	return float(value) if value!=null else 120000.


func fit_available() -> bool:
	return (port_mm_s.is_empty() and not nodes.is_empty() and not library.advanced()
		and nodes.all(func(n): return n.kind=="impulse")
		and "auto" in feed.info.get("maneuver_capabilities",{}).get("burn_fit",[]))


func fitted() -> bool:
	return fit_available() and burn_mode!="impulse"


func handle_branch() -> String:
	if not ideal_tracks.is_empty():
		return "ideal"
	return "draft" if not draft_tracks.is_empty() else "base"


func preview_details() -> String:
	if burn_fit.is_empty():
		return details
	var burn: Dictionary = burn_fit.plan.segments[focus_index]
	return details+"\n%s    T+%.4f s 点火    持续 %.4f s"%[burn.id,epoch+library.delay+burn.start_s,burn.duration_s]


func show_execution_mode() -> void:
	if not fit_available():
		if nodes.any(func(n): return n.kind=="impulse"):
			_write(draft,"按原始节点执行 · 脉冲为瞬时变速",ORANGE)
		return
	var line := _row(draft)
	_write(line,"执行",GRAY)
	execution_mode = OptionButton.new()
	var modes := ["auto"]
	execution_mode.add_item("自动拟合 · 持续点火")
	if "nose" in feed.info.maneuver_capabilities.burn_fit:
		modes.append("nose")
		execution_mode.add_item("手动 · 沿船头点火")
	modes.append("impulse")
	execution_mode.add_item("瞬时脉冲 · 开发")
	execution_mode.select(modes.find(burn_mode))
	execution_mode.item_selected.connect(func(i):
		_invalidate()
		burn_mode = modes[i]
		_show_draft())
	line.add_child(_fill(execution_mode))
	if fitted():
		if engine_thrust==0.:
			engine_thrust = default_thrust()
		_write(line,"推力 N",GRAY)
		_numeric_input(line,"engine_thrust",engine_thrust,func():
			_invalidate()
			engine_thrust = _num("engine_thrust")
			_note("推力已改变，请重新预览"))
		var tip := "手柄指定瞬时 Δv。紫色虚线是理想轨道，实线是持续点火预览，交战视角可按距离分色。"
		if burn_mode=="nose":
			tip = "手柄给出目标与耗油量。按实际船头推进，可在天球转向，航迹会随之改变。"
		_write(draft,tip,BLUE).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART


func open_manual(body_id: String, primary_id: String, view: String, pinned := NAN) -> void:
	if quick:
		_cancel_window()
		_load_saved()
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
	_cancel_window()
	_bind(body_id,primary_id,view)
	_invalidate()
	library.reset()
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
	waiting_for_pilot = false
	_hide_picker()
	draft.show()
	confirm_button.get_parent().show()
	heading.text = "机动草稿     %s   /   %s" % [pilot,primary]
	handles = null
	for child in draft.get_children():
		draft.remove_child(child)
		child.queue_free()
	node_labels.clear()
	if not saved.is_empty():
		var options := _row(draft)
		_fill(_button(options,"返回选窗",_reopen_window))
		_fill(_button(options,"取消候选，恢复原草稿",_restore))
	if constraint.has("arrival_kind"):
		var desc := _write(draft,"远航    %s    高度 %.3f km    Δv 上限 %.1f m/s    保留 %.1f kg"%[
				target,constraint.altitude_m*.001,constraint.budget_m_s,constraint.reserve_kg],BLUE)
		desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		if constraint.arrival_kind=="capture":
			desc.text += "\n比能 %.6f km²/s²    黄道倾角 %.3f°    路径角 %.3f°"%[
					constraint.energy_m2_s2*1.e-6,constraint.inclination_deg,constraint.path_angle_deg]
		elif constraint.arrival_kind=="return":
			desc.text += "\n自由返回    地球近地点 %.3f km"%(constraint.earth_altitude_m*.001)
		else:
			desc.text += "\n末站飞掠"
		for e in constraint.get("encounters",[]):
			var stage := _row(draft)
			var label: String = "%s   T+%.5f 天   %.1f km"%[tour.LABEL[e.id],e.time_s/86400.,e.altitude_m*.001]
			if e.has("boost_m_s"):
				label += "   点火 +%.1f m/s"%e.boost_m_s
			_encounter_button(stage,label,e.time_s)
	elif not constraint.is_empty():
		var summary := _write(draft,"%s    %s    净距 %.6f m    Δv 上限 %.1f m/s" % [
				preset_name.text,target,constraint.clearance_m,constraint.budget_m_s],BLUE)
		if constraint.has("reserve_kg"):
			summary.text += "    保留燃料 %s kg"%String.num(constraint.reserve_kg)
		summary.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	if not port_mm_s.is_empty():
		_write(draft,"接口平移    %s   →   %s" % [pilot,target],BLUE)
		var port := _row(draft)
		for i in 3:
			_write(port,["横向","垂直","接近"][i],GRAY)
			_numeric_input(port,"port%d" % i,port_mm_s[i],_edit_translation)
		_write(draft,"单位 mm/s · 在本帧接口坐标换算，若姿态改变请重新预览",GRAY)
		_note("平移修正只修改草稿")
		return
	if constraint.is_empty():
		execution = library.signature()
		library.render(draft)
		if library.advanced():
			_write(draft,"高级计划 · 在「高级 JSON」中编辑完整节点与曲线",BLUE)
			var range_row := _row(draft)
			_write(range_row,"预测时长 s",GRAY)
			_numeric_input(range_row,"horizon",horizon,_edit_horizon)
			for node in nodes:
				_write(draft,"%s    +%.3f s    %s    %s"%[node.id,node.start_s,node.kind,node.direction.mode])
			_note(details if not details.is_empty() else "请完整预览并核对全部节点")
			return
	show_execution_mode()
	var bar := _row(draft)
	node_selector = OptionButton.new()
	node_selector.fit_to_longest_item = false
	node_selector.clip_text = true
	for node in nodes:
		node_selector.add_item(node.id)
	node_selector.select(focus_index)
	node_selector.item_selected.connect(func(i): focus_index = i; _show_draft())
	bar.add_child(_fill(node_selector))
	_button(bar,"新增节点",_append_node)
	_button(bar,"删除",_remove_node).disabled = nodes.size() < 2
	var active: Dictionary = nodes[focus_index]
	if constraint.is_empty():
		var kind := OptionButton.new()
		kind.add_item("Δv 手柄")
		kind.add_item("自定推力曲线")
		kind.select(1 if active.kind == "burn" else 0)
		kind.item_selected.connect(_change_kind)
		bar.add_child(kind)
	var timing := _row(draft)
	_write(timing,"偏移 s",GRAY)
	_numeric_input(timing,"offset",active.start_s,_edit_node)
	_write(timing,"Isp s",GRAY)
	_numeric_input(timing,"isp",active.isp_s,_edit_node)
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
	var burn: bool = active.kind == "burn"
	if burn:
		var thrust := _row(draft)
		_write(thrust,"持续 s",GRAY)
		_numeric_input(thrust,"duration",active.duration_s,_edit_node)
		_write(thrust,"起始 N",GRAY)
		_numeric_input(thrust,"thrust0",active.thrust_curve[0].thrust_n,_edit_node)
		_write(thrust,"结束 N",GRAY)
		_numeric_input(thrust,"thrust1",active.thrust_curve[1].thrust_n,_edit_node)
	var components := _row(draft)
	var axes := ["R","T","N"] if active.direction.mode == "frame" else ["X","Y","Z"]
	var v: Array = active.direction.vector
	var norm := sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2])
	for i in 3:
		_write(components,axes[i],BLUE)
		var value: float = v[i] if burn else (v[i]*active.delta_v_m_s/norm if norm > 0 else 0.)
		_numeric_input(components,"dv%d"%i,value,_edit_node)
	_write(components,"方向" if burn else "m/s",GRAY)
	if not burn:
		handles = preload("res://flight/node_handles.gd").new()
		draft.add_child(handles)
		handles.setup(self,axes)
	handles_changed.emit()
	var jump := _row(draft)
	_fill(_button(jump,"定位节点",func(): locate_node.emit()))
	_fill(_button(jump,"点火前",func(): jump_edge(active,false)))
	_fill(_button(jump,"关机后" if burn or fitted() else "点火后",func(): jump_edge(active,true)))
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
	for i in nodes.size():
		node_labels.append(_write(draft,""))
		node_labels[i].autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_update_summary(i)
	_note(preview_details() if not details.is_empty() else "调整节点后请完整预览 · 所有节点一次提交")


func _encounter_button(stage: Control, label: String, at: float) -> void:
	_fill(_button(stage,label,func(): scrub.emit(at,"right")))


func jump_edge(active: Dictionary, cutoff: bool) -> void:
	if fitted() and burn_fit.is_empty():
		_note("请先预览以计算实际点火和关机时刻")
		return
	var physical: Dictionary = active if burn_fit.is_empty() else burn_fit.plan.segments[focus_index]
	var t: float = feed.clock+library.delay+physical.start_s
	scrub.emit(t+physical.duration_s if cutoff else t,"right" if cutoff else "left")


func _update_summary(index: int) -> void:
	var node: Dictionary = nodes[index]
	node_selector.set_item_text(index,"%s   +%.3f s" % [node.id,node.start_s])
	node_labels[index].text = describe(node,feed.clock+library.delay)


func describe(node: Dictionary, base: float) -> String:
	var effect := "Δv %.5f m/s" % node.delta_v_m_s
	if node.kind == "burn":
		effect = "%.3f s · %.3f → %.3f N" % [node.duration_s,node.thrust_curve[0].thrust_n,node.thrust_curve[1].thrust_n]
	var ref: String = node.direction.get("reference_body_id","") if node.direction.mode=="frame" else "XYZ"
	return "%s    T+ %.3f s    %s    %s    Isp %.2f s" % [node.id,base+node.start_s,effect,ref,node.isp_s]


func _change_kind(index: int) -> void:
	_invalidate()
	var node: Dictionary = nodes[focus_index]
	node.kind = "burn" if index else "impulse"
	node.duration_s = 10. if index else 0.
	node.delta_v_m_s = 0. if index else 1.
	node.thrust_curve = [{"t_s":0.,"thrust_n":100.},{"t_s":10.,"thrust_n":100.}] if index else []
	_show_draft()


func _offer_alternative() -> void:
	plot.recommendation = {}
	while not route_alternatives.is_empty():
		var option: Dictionary = route_alternatives.pop_front()
		var candidate: Dictionary = option.get("candidate",{})
		var limits: Dictionary = candidate.get("constraint",{})
		if (candidate.get("status")!="estimate" or candidate.get("segments",[]).is_empty()
				or limits.get("target_body_id")!=target or limits.get("reserve_kg")!=window_optimizer.get("reserve_kg")
				or option.get("remaining_kg",-1.)<limits.get("reserve_kg",0.)):
			continue
		plot.recommendation = candidate
		var arc := "绕行一圈" if candidate.get("revolutions",0)==1 else "零圈转移"
		route_summary.text = "上次未通过复核 · 备选粗估 · %s    预计剩余 %.2f kg\nT+%.1f → %.1f s    点「选中推荐」后重新预览"%[
				arc,option.remaining_kg,candidate.departure_s,candidate.arrival_s]
		return
	route_summary.text = "推荐未通过复核，暂无其他备选。请调整时间或手选格点。"


func _reopen_window() -> void:
	if constraint.has("arrival_kind"):
		var multi := constraint.has("encounters")
		_invalidate()
		library.reset()
		quick = true
		nodes = []
		constraint = {}
		target = ""
		if multi:
			tour.display()
		else:
			journey.show_panel()
		return
	# Retire only the unedited transfer at the thrust used for this grid.
	# A manual edit must not disqualify the original Lambert candidate.
	var changed_engine := burn_mode!="auto" or (engine_thrust>0. and engine_thrust!=default_thrust())
	var original: bool = (not changed_engine and not selected_cell.is_empty() and nodes==selected_cell.get("segments")
			and not constraint.is_empty() and window_basis==feed.request_basis() and window_epoch==feed.clock
			and horizon==minf(float(feed.info.get("scene",{}).get("coverage_s",INF)),constraint.arrival_s+120.)-window_epoch)
	var failed_route: bool = (original and is_same(selected_cell,plot.recommendation)
			and not last_review.get("failures",[]).is_empty())
	if original and (failed_route or last_review.get("surface_clearance_m",INF)<=0.):
		if failed_route:
			_offer_alternative()
		else:
			selected_cell.status = "surface_review"
			selected_cell.surface_clearance_m = last_review.surface_clearance_m
			selected_cell.periapsis_altitude_m = last_review.periapsis_altitude_m
		selected_cell = {}
		plot.chosen = {}
		plot.queue_redraw()
	_invalidate()
	handles = null
	nodes = []
	constraint = {}
	quick = true
	_hide_picker()
	draft.hide()
	confirm_button.get_parent().hide()
	primary = ShipPicker.primary_for(feed,pilot)
	var recheck: bool = changed_engine and plot.cells.any(func(row):
		return row.any(func(cell): return cell.status=="surface_review"))
	if recheck or window_basis!=feed.request_basis() or window_epoch!=feed.clock or plot.cells.is_empty():
		_conditions_changed()
	else:
		_refresh_pair()
		_inspect(selected_cell)
		_note("备选尚未复核，请重新选择并预览" if failed_route and not plot.recommendation.is_empty() else "可改选格点或修改条件重算")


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
	# Only the first edit needs to remove preview geometry from the map.
	_invalidate(not draft_tracks.is_empty() or not preview_id.is_empty() or not token.is_empty())
	var active: Dictionary = nodes[focus_index]
	active.start_s = _num("offset")
	active.isp_s = _num("isp")
	var x := _num("dv0")
	var y := _num("dv1")
	var z := _num("dv2")
	var norm := sqrt(x*x+y*y+z*z)
	if active.kind == "burn":
		active.duration_s = _num("duration")
		active.thrust_curve = [{"t_s":0.,"thrust_n":_num("thrust0")},{"t_s":active.duration_s,"thrust_n":_num("thrust1")}]
		active.direction.vector = [x,y,z]
	else:
		active.delta_v_m_s = norm
		active.direction.vector = [x,y,z] if norm > 0. else [1.,0.,0.]
	_update_summary(focus_index)
	handles_changed.emit()
	_note("编辑后需重新预览")


func valid_nodes() -> bool:
	if library.advanced():
		return true # Only validated JSON can reach this read-only summary.
	var previous := -1.
	for node in nodes:
		if not is_finite(node.isp_s) or node.isp_s<=0.:
			_note("请输入正数比冲")
			return false
		if (not is_finite(node.start_s) or node.start_s < 0. or node.start_s < previous
				or not is_finite(node.delta_v_m_s) or not is_finite(node.duration_s)):
			_note("请按顺序输入不重叠的节点和有效数值")
			return false
		if node.kind == "burn":
			var v: Array = node.direction.vector
			var norm := sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2])
			if node.duration_s <= 0. or not is_finite(norm) or norm <= 0.:
				_note("燃烧时长必须为正，方向向量不能为零")
				return false
			for key in node.thrust_curve:
				if not is_finite(key.thrust_n) or key.thrust_n < 0.:
					_note("请输入非负推力")
					return false
		previous = node.start_s+node.duration_s
	return not nodes.is_empty()


func _append_node() -> void:
	_invalidate()
	nodes.append(_new_node(nodes.back().start_s+nodes.back().duration_s+600.))
	focus_index = nodes.size()-1
	_show_draft()


func _remove_node() -> void:
	_invalidate()
	nodes.remove_at(focus_index)
	focus_index = mini(focus_index,nodes.size()-1)
	_show_draft()


func request_preview() -> void:
	if handles and handles.active_axis>=0:
		return
	if quick:
		_note("请先选取候选并生成节点草稿")
		return
	if controlled_pilot() != pilot or pilot.is_empty():
		_note("当前仅供分析，请先接管 "+pilot)
		return
	if not feed.ready or not feed.timing.get("paused",false) or not commit_id.is_empty():
		_note("需要先暂停仿真并等待上一份提交完成")
		return
	_invalidate()
	if not is_finite(horizon) or horizon <= 0.:
		_note("请输入正的预测时长")
		return
	if not valid_nodes() or not library.ready():
		return
	var previous: float = library.delay+nodes.back().start_s+nodes.back().duration_s
	for v in port_mm_s:
		if not is_finite(v):
			_note("请核对平移速度")
			return
	var plan: Dictionary = library.make_plan()
	epoch = feed.clock
	var duration := maxf(horizon,previous+60.) if port_mm_s.is_empty() else 600.
	if not constraint.is_empty():
		var remaining: float = float(feed.info.get("scene",{}).get("coverage_s",INF))-feed.clock
		duration = maxf(horizon,minf(remaining,previous+60.))
	var request := {"body_id":pilot,"plan":plan,"reference_body_id":primary,"view_reference_body_id":view_ref,
			"effective_time_s":epoch+library.delay,"samples":clampi(ceili(duration/12.)+1,121,1024),"horizon_s":duration,
			"edit_revision":revision,"watch_ids":preview_watch.call() if preview_watch.is_valid() else []}
	if not library.revision_of.is_empty():
		request.replace_active = true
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
	submitted = plan
	if not port_mm_s.is_empty() and "auto" in feed.info.maneuver_capabilities.get("burn_fit",[]):
		request.burn_fit = {"mode":"auto","thrust_n":default_thrust()}
	if fitted():
		if not is_finite(engine_thrust) or engine_thrust<=0. or nodes.any(func(n): return n.delta_v_m_s<=0.):
			_note("持续点火需要正推力和非零 Δv")
			return
		request.burn_fit = {"mode":burn_mode,"thrust_n":engine_thrust}
		if burn_mode=="nose":
			nose_frame = int(feed.frame.frame_sequence)
	began = Time.get_ticks_msec()
	preview_id = feed.command("maneuver.preview",request)
	pending = not preview_id.is_empty()
	_note("正在隔离预览 · 核对全部节点和燃料" if pending else "连接不可用")


func _message(packet: Dictionary) -> void:
	if packet.get("stream_instance_id",feed.info.get("stream_instance_id")) != feed.info.get("stream_instance_id"):
		return
	# A gateway receipt only confirms transport. Wait for the producer result.
	if packet.get("type")=="command_ack" and packet.get("ok",false):
		return
	if packet.get("type")=="runtime_timing" and packet.get("ok",true):
		if not feed.timing.get("paused",false) and not preview_id.is_empty():
			_invalidate()
			_note("仿真已继续，请暂停后重新预览")
		if quick and visible:
			_conditions_changed()
	if packet.get("type") == "maneuver_state":
		var updated := int(packet.get("context_revision",-1))
		if generation >= 0 and generation != updated:
			_cancel_window()
			_clear_recommendation()
			selected_cell = {}
			plot.configure([],[])
			_invalidate()
			if quick:
				_refresh_pair()
		generation = updated
		if not quick and port_mm_s.is_empty() and constraint.is_empty() and not nodes.is_empty() and execution!=library.signature():
			if library.revision_of != library.identity() or library.active().get("pending_revision") != null:
				library.revision_of = {}
				library.delay = 0.
			if visible:
				_show_draft()
	var id: String = str(packet.get("request_id",""))
	if id.is_empty() or packet.get("queued",false):
		return
	if id == library.request_id:
		library.receive(packet)
	elif id == window_id:
		if tour.visible:
			tour.receive(packet)
		elif journey.visible:
			journey.receive(packet)
		elif (not quick or not feed.ready or not feed.timing.get("paused",false)
				or window_epoch!=feed.clock or window_basis!=feed.request_basis()):
			window_id = ""
			_conditions_changed()
		elif not packet.get("ok",true):
			window_id = ""
			_note(str(packet.get("error","选窗失败")))
		elif packet.get("progress",false):
			plot.add_cells(packet.cells)
			_note("当前已算范围    %d / %d 行" % [plot.cells.size(),plot.y_values.size()])
		elif packet.get("complete",false):
			_finish_window(packet)
	elif id == preview_id and pending and not packet.get("progress",false):
		pending = false
		if not packet.get("ok",false):
			_note(str(packet.get("error","预览失败")))
			return
		var result: Dictionary = packet.get("preview",{})
		if (not result.get("complete",false) or packet.get("body_id") != pilot or controlled_pilot()!=pilot
				or int(packet.get("edit_revision",-1)) != revision or epoch != feed.clock
				or not feed.timing.get("paused",false) or not feed.matches_preview(result)
				or (generation>=0 and int(packet.get("context_revision",-1))!=generation)):
			_note("预览与当前草稿不一致，请重试")
			return
		burn_fit = result.get("burn_fit",{})
		if fitted() and (burn_fit.get("mode")!=burn_mode or not burn_fit.has("plan") or not burn_fit.has("ideal")):
			_note("缺少持续点火结果，请重新预览")
			return
		draft_tracks = Sampling.preview_tracks(result)
		ideal_tracks = Sampling.preview_tracks(burn_fit.get("ideal",{}))
		if not draft_tracks.has(pilot) or (not view_ref.is_empty() and not draft_tracks.has(view_ref)):
			_note("缺少所需参考体轨迹，请重新预览")
			return
		for node in burn_fit.get("ideal",result).get("nodes",[]):
			if (node.get("body_id")==pilot and node.has("time_s") and node.has("node_id")
					and node.get("plan_id")==submitted.id and node.get("revision")==submitted.revision):
				node_times[node.node_id] = node.time_s
		if port_mm_s.is_empty() and nodes.any(func(n): return not node_times.has(n.id)):
			_note("预览未覆盖本次草稿的全部节点，请重试")
			return
		preview_changed.emit(draft_tracks,result.nodes)
		var report: Dictionary = packet.get("review",{})
		last_review = report
		if feed.scene.is_empty():
			details = shared_summary(result)
		else:
			details = "%s   预计耗油 %.4f kg" % [pilot,report.get("fuel_kg",0.)]
			if report.has("reserve_kg"):
				details += "\n预览剩余 %.4f kg    要求保留 %s kg"%[report.remaining_kg,String.num(report.reserve_kg)]
			if burn_fit.is_empty() and report.get("delta_v_m_s",0.)>0.:
				details += "   累计 Δv %.4f m/s"%report.delta_v_m_s
		if report.has("arrival"):
			var a: Dictionary = report.arrival
			details += "\n到达 %.3f km    比能 %.6f km²/s²    倾角 %.4f°    路径角 %.4f°"%[
					a.altitude_m*.001,a.energy_m2_s2*1.e-6,a.inclination_deg,a.path_angle_deg]
			if a.has("energy_m2_s2_error"):
				details += "\n偏差    比能 %+.6f km²/s²    倾角 %+.4f°    路径角 %+.4f°"%[
						a.energy_m2_s2_error*1.e-6,a.inclination_deg_error,a.path_angle_deg_error]
				if a.apoapsis_m!=null:
					details += "\n近远点 %.3f × %.3f km"%[a.periapsis_m*.001,a.apoapsis_m*.001]
			else:
				details += "\n最近高度 %.3f km"%(report.encounter_altitude_m*.001)
			if report.has("earth_altitude_m"):
				details += "    返回地球 %.3f km    T+%.4f 天"%[report.earth_altitude_m*.001,report.return_s/86400.]
			if report.has("encounters"):
				details += "\n%d 站已复核 · 核对窗口可查看各站 B 平面与偏转"%report.encounters.size()
		if not burn_fit.is_empty():
			details += "\n目标 Δv %.4f m/s    推力累计 %.4f m/s"%[burn_fit.target_delta_v_m_s,burn_fit.delivered_delta_v_m_s]
			if burn_fit.has("curve_iterations"):
				details += "\n为满足余油或 Δv 预算，已采用惯性方向曲线"
			details += "\nT+%.3f s    拟合偏差 %.4f m    %.6f m/s"%[burn_fit.comparison_s,burn_fit.position_error_m,burn_fit.velocity_error_m_s]
		if report.has("clearance_m"):
			if report.has("periapsis_altitude_m"):
				details += "\n近心点高度 %.3f km    预览最低高度 %.3f km"%[report.periapsis_altitude_m*.001,report.min_altitude_m*.001]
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
		_note(preview_details())
		token = packet.preview_token if packet.get("preview_token") is String else ""
		confirm_button.disabled = token.is_empty()
	elif id == commit_id:
		commit_id = ""
		if packet.get("ok",false):
			if constraint.has("arrival_kind") and packet.get("command")!="maneuver.abort":
				journey.remember_commit(constraint,nodes,epoch+library.delay)
			tour.active_events = [] if packet.get("command")=="maneuver.abort" else constraint.get("encounters",[]).duplicate(true)
			_note("已中止剩余机动" if packet.get("command")=="maneuver.abort" else "已接受计划    "+"  ".join(packet.get("accepted_nodes",[])))
		else:
			_note(str(packet.get("error","提交失败")))


func shared_summary(result: Dictionary) -> String:
	var summary := "%s   共享实况 · 仅轨道预测，未审核接触"%pilot
	var start = feed.craft_status.get(pilot,{}).get("fuel_mass_kg")
	for craft in result.get("crafts",[]):
		if craft.body_id==pilot and craft.get("fuel_mass_kg")!=null:
			summary += "\n预计剩余燃料 %.4f kg"%craft.fuel_mass_kg
			if start!=null:
				summary += "   预计耗油 %.4f kg"%(start-craft.fuel_mass_kg)
	return summary


func ask_confirm() -> void:
	if token.is_empty() or pending or not commit_id.is_empty():
		return
	expected = token
	var lines := PackedStringArray([details])
	for e in last_review.get("encounters",[]):
		lines.append("%s   T+%.6f 天    %s %.3f km"%[tour.LABEL[e.id],e.closest_s/86400.,
				"入轨高度" if e.get("capture",false) else "最近高度",e.altitude_m*.001])
		if e.has("turn_deg"):
			lines.append("B·T %.2f km    B·R %.2f km    方位 %.3f°   余速 %.3f km/s   自然偏转 %.3f°"%[
					e.b_t_m*.001,e.b_r_m*.001,e.b_angle_deg,e.v_inf_m_s*.001,e.turn_deg])
		if e.has("energy_change_m2_s2"):
			lines.append("相对 %s  比能变化 %+.5f km²/s²    离开倾角 %.3f°"%[
					e.reference,e.energy_change_m2_s2*1.e-6,e.departure_inclination_deg])
		if e.has("ship_turns"):
			lines.append("共振 %d∶%d    飞船实际绕行 %.4f 圈"%[e.resonance[0],e.resonance[1],e.ship_turns])
	if not burn_fit.is_empty():
		lines.append("自动拟合 · 按以下推力计划执行" if burn_fit.mode=="auto" else "手动点火 · 按实际船头推进，转向会改变航迹")
		for segment in burn_fit.plan.segments:
			var start: float = epoch+library.delay+segment.start_s
			lines.append("%s    T+%.6f → %.6f s    %.6f s    %s N"%[segment.id,start,start+segment.duration_s,
				segment.duration_s,String.num(segment.thrust_curve[0].thrust_n)])
			if burn_fit.mode=="auto":
				if segment.direction.get("mode","vector")=="curve":
					var keys: Array = segment.direction["keys"]
					lines.append("惯性方向曲线    点火 %s → 关机 %s    比冲 %s s"%[
						str(keys.front().vector),str(keys.back().vector),String.num(segment.isp_s)])
				else:
					lines.append("惯性方向 %s    比冲 %s s"%[str(segment.direction.vector),String.num(segment.isp_s)])
		if port_mm_s.is_empty():
			lines.append("手柄目标 · 理想瞬时变速")
	if not constraint.is_empty():
		lines.append("本船 %s    →    目标 %s     到达 T+ %.3f s" % [pilot,target,constraint.arrival_s])
	if not port_mm_s.is_empty():
		lines.append("接口平移 %s    %s mm/s" % [target,str(port_mm_s)])
	else:
		if not library.revision_of.is_empty():
			lines.append("修订 r%d · T+ %.6f s 起替换剩余计划" % [library.revision_of.revision+1,epoch+library.delay])
		if library.advanced():
			lines.append("生效 T+ %.6f s"%(epoch+library.delay))
			lines.append(JSON.stringify(submitted,"  ",true,true))
		else:
			for node in nodes:
				lines.append(describe(node,epoch+library.delay)+"  "+str(node.direction.vector))
	confirmation.text = "\n".join(lines)
	confirmation.scroll_vertical = 0
	dialog.popup_centered_clamped(Vector2i(700,530 if library.advanced() or not burn_fit.is_empty() or constraint.has("arrival_kind") else 280))


func confirm() -> void:
	if not token.is_empty() and expected == token and feed.clock == epoch and feed.timing.get("paused",false) and controlled_pilot() == pilot:
		commit_id = feed.command("maneuver.commit" if library.revision_of.is_empty() else "maneuver.update",{"body_id":pilot,"preview_token":token})
		_invalidate()
		_note("等待运行时回执" if not commit_id.is_empty() else "连接不可用")
	else:
		_note("预览已失效")
