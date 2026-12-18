extends Control
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Read-only observations use the same committed or sampled state as the flight plot.
const TEXT := Color("#edf0ed")
const MUTED := Color("#9ec3d3")
const HOT := Color("#ff753d")
const OPS := ["describe","list","state","observe","watch","help","point","select","focus","reference","pilot","target","current"]
const FLAGS := ["--origin","--primary","--frame","--ref","--az","--el","--roll","--hz"]
var ui
var interval_ms:=500
var requested := ""
var last_query := ""

var last_direction := Vector3.ZERO
var ids := []
var body := ""
var pilot := ""
var reference := ""
var preview_args := {}
var active := false
var pro := PanelContainer.new()
var terminal := PanelContainer.new()
var readout := Label.new()
var note := Label.new()
var history := PackedStringArray()
var history_index := 0
var display := RichTextLabel.new()
var command := LineEdit.new()
var primary := LineEdit.new()
var az := LineEdit.new()
var el := LineEdit.new()
var roll := LineEdit.new()
var axes := OptionButton.new()
var apply := Button.new()
var freeze := Button.new()
var copy_json := Button.new()
var raw_json := ""
var snapshot := {}
var locked := {}
var next_update := 0
var watch_line := ""
var watch_at := 0
var watch_stamp:=""


func _read_only() -> bool:
	return is_finite(ui.model.review.time())


func _surface(panel: PanelContainer) -> VBoxContainer:
	add_child(panel)
	var style := StyleBoxFlat.new()
	style.bg_color = Color("#090c0efc")
	style.border_color = Color("#748188")
	style.set_border_width_all(1)
	style.set_content_margin_all(11)
	panel.add_theme_stylebox_override("panel", style)
	var stack := VBoxContainer.new()
	panel.add_child(stack)
	panel.hide()
	return stack


func _row(parent: Node) -> HBoxContainer:
	var row := HBoxContainer.new()
	parent.add_child(row)
	return row


func _text(parent: Node, text: String, label := Label.new(), color := MUTED) -> Label:
	parent.add_child(label)
	label.text = text
	label.add_theme_color_override("font_color",color)
	label.add_theme_font_size_override("font_size",14)
	return label


func _button(parent: Node, text: String, callback: Callable, item := Button.new()) -> Button:
	parent.add_child(item)
	item.text = text
	item.focus_mode = Control.FOCUS_NONE
	item.pressed.connect(callback)
	return item


func _edit(parent: Node, field: LineEdit, placeholder: String) -> void:
	parent.add_child(field)
	field.placeholder_text = placeholder
	field.custom_minimum_size.x = 62
	field.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	field.max_length = 128


func _ready() -> void:
	mouse_filter = MOUSE_FILTER_IGNORE
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var box := _surface(pro)
	pro.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	pro.offset_left = -406
	pro.offset_right = -12
	pro.offset_top = 68
	pro.offset_bottom = -70
	var title := _row(box)
	_text(title, "PRO   /   状态数据", Label.new(), TEXT).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(title, "关闭  F2", toggle_pro)
	var scroller := ScrollContainer.new()
	scroller.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroller.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	box.add_child(scroller)
	var stack := VBoxContainer.new()
	stack.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroller.add_child(stack)
	var controls := _row(stack)
	_text(controls, "主星  ID")
	_edit(controls, primary, "earth")
	primary.text_submitted.connect(func(_line): _request_readout())
	_button(controls, "读取", _request_readout)
	_button(controls, "固定帧", _freeze, freeze)
	_text(stack, "请选择观测对象", readout, TEXT)
	readout.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	readout.add_theme_constant_override("line_spacing",1)
	var copy_row := _row(stack)
	_button(copy_row, "复制 JSON", func(): DisplayServer.clipboard_set(locked.get("raw",raw_json)), copy_json)
	_button(copy_row, "复制查询", func(): DisplayServer.clipboard_set(locked.get("query",last_query)))
	_button(copy_row, "终端  F3", toggle_terminal)
	stack.add_child(HSeparator.new())
	_text(stack, "定向   /   方位角、仰角、滚转角  °")
	var angles := _row(stack)
	axes.add_item("惯性")
	axes.add_item("RTN")
	axes.focus_mode = Control.FOCUS_NONE
	angles.add_child(axes)
	_edit(angles, az, "方位")
	_edit(angles, el, "仰角")
	_edit(angles, roll, "自动")
	for item in [az,el,roll]:
		item.text_submitted.connect(func(_line): _point())
	var apply_row := _row(stack)
	_button(apply_row, "应用方向", _point, apply)
	_button(apply_row, "复制为命令", func(): DisplayServer.clipboard_set(_point_line()))
	stack.add_child(HSeparator.new())
	_text(box, "", note, HOT)
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var tty := _surface(terminal)
	terminal.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	terminal.offset_left = 12
	terminal.offset_right = -12
	terminal.offset_top = -306
	terminal.offset_bottom = -68
	var tty_head := _row(tty)
	_text(tty_head, "会话终端   /   Tab 补全    ↑ ↓ 历史    help point    Ctrl+C 停止订阅").size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_button(tty_head, "关闭  F3", toggle_terminal)
	tty.add_child(display)
	display.scroll_following = true
	display.size_flags_vertical = Control.SIZE_EXPAND_FILL
	display.add_theme_font_size_override("normal_font_size",14)
	display.selection_enabled = true
	_edit(tty, command, "observe SC-37 --origin earth --primary earth")
	command.max_length = 2048
	command.text_submitted.connect(_submit)
	reset()


func reset() -> void:
	active = false
	pro.hide()
	terminal.hide()
	ids = []
	body = ""
	pilot = ""
	reference = ""
	requested = ""
	last_query = ""
	raw_json = ""
	preview_args.clear()
	snapshot.clear()
	locked.clear()
	history.clear()
	history_index = 0
	display.text = ""
	readout.text = Catalog.t("请选择观测对象")
	freeze.text = Catalog.t("固定帧")
	note.text = ""
	primary.clear()
	command.clear()
	_clear_input()
	_stop_watch()



func _clear_input() -> void:
	az.clear()
	el.clear()
	roll.clear()
	last_direction = Vector3.ZERO
	axes.select(0)


func context(keys: Array, selected: String, controlled: String, ref: String, default_primary: String, online := true) -> void:
	if not online:
		if active:
			reset()
		return
	active = true
	ids = keys
	var chosen := selected if selected else controlled
	if body != chosen:
		primary.text = default_primary
		body = chosen
		requested = ""
		raw_json = ""
		snapshot.clear()
		next_update = 0
		if locked.is_empty():
			readout.text = Catalog.t("正在读取…") if body else Catalog.t("请选择观测对象")
	if pilot != controlled:
		_clear_input()
		pilot = controlled

	if reference != ref:
		requested = ""
		next_update = 0
		reference = ref


func point_direction(v: Vector3) -> void:
	if v.is_zero_approx():
		return
	last_direction = v.normalized()
	axes.select(0)
	az.text = "%.6f"%rad_to_deg(atan2(last_direction.x,last_direction.y))
	el.text = "%.6f"%rad_to_deg(asin(clampf(last_direction.z,-1,1)))
	roll.clear()


func toggle_pro() -> void:
	if not active:
		return
	pro.visible = not pro.visible
	if pro.visible:
		next_update = 0
		if size.x < 1200:
			terminal.hide()
	terminal.offset_right = -418 if pro.visible else -12


func toggle_terminal() -> void:
	if not active:
		return
	terminal.visible = not terminal.visible
	if terminal.visible:
		if size.x < 1200:
			pro.hide()
		terminal.offset_right = -418 if pro.visible else -12
		command.grab_focus()


func _input(event: InputEvent) -> void:
	if not active or not event is InputEventKey or not event.pressed or event.echo:
		return
	var owner := get_viewport().gui_get_focus_owner()
	if owner not in [command,az,el,roll,primary]:
		return
	if owner == command and event.keycode in [KEY_TAB,KEY_UP,KEY_DOWN,KEY_C]:
		_line_input(event)
		return
	if event.keycode == KEY_F3:
		toggle_terminal()
	elif event.keycode == KEY_F2:
		toggle_pro()
	else:
		return
	get_viewport().set_input_as_handled()


func dismiss() -> bool:
	var focus := get_viewport().gui_get_focus_owner()
	if focus in [az,el,roll]:
		focus.release_focus()
		if last_direction.is_zero_approx():
			_clear_input()
		else:
			point_direction(last_direction)
		return true
	if terminal.visible:
		terminal.hide()
		return true
	if pro.visible:
		pro.hide()
		return true
	return false


func _freeze() -> void:
	if not locked.is_empty():
		locked.clear()
		freeze.text = Catalog.t("固定帧")
	elif not raw_json.is_empty():
		locked = {"raw":raw_json,"query":last_query,"data":snapshot.duplicate(true)}
		freeze.text = Catalog.t("解除固定")
	_render()


func _number(value, scale := 1.0, decimals := 4) -> String:
	if value == null:
		return "—"
	return String.num(float(value)*scale,decimals)


func _values(values, scale := 1.0) -> String:
	if values == null:
		return "—"
	var numbers := PackedStringArray()
	for value in values:
		numbers.append(_number(value,scale,6))
	return "   ".join(numbers)


func _render() -> void:
	var data: Dictionary = locked.get("data",snapshot)
	if data.is_empty():
		readout.text = Catalog.t("暂无同帧数据")
		return
	var item: Dictionary = data.bodies[0]
	var lines := PackedStringArray()
	var stamp := Catalog.t("固定帧") if not locked.is_empty() else (Catalog.t("预测") if data.source=="preview" else Catalog.t("当前"))
	lines.append("%s   ·   %s #%d   ·   T+%.3f s"%[item.body_id,stamp,data.frame_seq,data.t_s])
	lines.append(Catalog.t("%s   /   原点 %s   /   主星 %s")%[data.axes,data.origin_id,data.primary_id])
	if item.state:
		lines.append(Catalog.t("位置 km    ")+_values(item.state.position_m,.001))
		lines.append(Catalog.t("速度 km/s   ")+_values(item.state.velocity_m_s,.001))
	if item.elements:
		var e: Dictionary = item.elements
		lines.append("a  %s km     e  %s     i  %s°"%[_number(e.a_m,.001,2),_number(e.e,1,6),_number(e.i_rad,180/PI,3)])
		lines.append("Ω  %s°     ω  %s°     ν  %s°"%[_number(e.node_longitude_rad,180/PI),_number(e.argp_rad,180/PI),_number(e.true_anomaly_rad,180/PI)])
		lines.append(Catalog.t("近 / 远心距   %s / %s km")%[_number(e.periapsis_radius_m,.001,2),_number(e.apoapsis_radius_m,.001,2)])
		lines.append(Catalog.t("周期   %s s")%_number(e.period_s,1,2))
	if item.mass:
		lines.append(Catalog.t("干重  %s kg    燃料  %s kg")%[_number(item.mass.dry_kg),_number(item.mass.fuel_kg)])
	if item.energy:
		var energy: Dictionary = item.energy
		lines.append(Catalog.t("比动能 / 比势能   %s / %s MJ/kg")%[_number(energy.specific_kinetic_j_kg,1e-6),_number(energy.specific_potential_j_kg,1e-6)])
		lines.append(Catalog.t("比能  %s MJ/kg    总能  %s GJ")%[_number(energy.specific_orbital_j_kg,1e-6,6),_number(energy.orbital_j,1e-9)])
		if not locked.is_empty() and not snapshot.is_empty() and snapshot.primary_id == data.primary_id and snapshot.bodies[0].body_id == item.body_id and snapshot.source == data.source:
			var live = snapshot.bodies[0].energy
			if live and live.orbital_j != null and energy.orbital_j != null:
				lines.append(Catalog.t("至 #%d   ΔE   %s J")%[snapshot.frame_seq,_number(live.orbital_j-energy.orbital_j)])
	if item.attitude:
		var a: Dictionary = item.attitude
		lines.append(Catalog.t("舰体 → %s   /   x  y  z  w")%data.axes)
		lines.append(Catalog.t("当前   ")+_values(a.q_xyzw))
		lines.append(Catalog.t("目标   ")+_values(a.target_q_xyzw))
		lines.append(Catalog.t("角速度 rad/s   ")+_values(a.angular_velocity_body_rad_s))
		lines.append(Catalog.t("余角  %s°   %s")%[_number(a.remaining_angle_rad,180/PI),Catalog.t(a.status)])
	if item.has("rtn"):
		lines.append(Catalog.t("RTN 位置 m    ")+_values(item.rtn.position_m))
		lines.append(Catalog.t("速度投影 m/s    ")+_values(item.rtn.projected_velocity_m_s))
	if item.has("port"):
		lines.append(Catalog.t("接口间隙 %.3f mm    闭合 %.3f mm/s")%[item.port.gap_m*1000.,item.port.closing_m_s*1000.])
	for issue in item.issues:
		lines.append("%s   —   %s"%[Catalog.t(issue.field),Catalog.t(issue.code)])
	readout.text = "\n".join(lines)


func _point_line() -> String:
	var frame := "--frame inertial" if axes.selected == 0 else "--frame RTN --ref "+primary.text.strip_edges()
	var extra := "" if roll.text.is_empty() else " --roll "+roll.text+"deg"
	return "point %s %s --az %sdeg --el %sdeg%s"%[pilot,frame,az.text,el.text,extra]


func _stop_watch() -> void:
	watch_line = ""
	watch_stamp = ""


func _line_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed:
		return
	if event.keycode == KEY_C and event.ctrl_pressed and not watch_line.is_empty():
		_stop_watch()
	elif event.keycode in [KEY_UP,KEY_DOWN]:
		history_index = clampi(history_index+(-1 if event.keycode==KEY_UP else 1),0,history.size())
		command.text = history[history_index] if history_index < history.size() else ""
	elif event.keycode == KEY_TAB:
		var last := command.text.rfind(" ")+1
		var prefix := command.text.substr(last)
		var options: Array = OPS if last == 0 else (FLAGS if prefix.begins_with("-") else ids)
		var matches := PackedStringArray()
		for choice in options:
			if str(choice).begins_with(prefix):
				matches.append(choice)
		if matches.size() == 1:
			command.text = command.text.substr(0,last)+matches[0]+" "
		elif not matches.is_empty():
			_log("   ".join(matches))
	else:
		return
	command.caret_column = command.text.length()
	get_viewport().set_input_as_handled()


func _submit(value: String) -> void:
	var line := value.strip_edges()
	if not line:
		return
	if _read_only() and line.get_slice(" ",0) not in ["describe","list","state","observe","watch","current","help"]:
		_log(Catalog.t("预测回看中，只可观察。输入 current 返回当前。"))
		return
	history.append(line)
	if history.size() > 100:
		history.remove_at(0)
	history_index = history.size()
	_log("> "+line)
	command.clear()
	if line.begins_with("watch "):
		_stop_watch()
		watch_line = line
		watch_at = Time.get_ticks_msec()+1000
	execute(line)


func _log(line: String) -> void:
	display.text = (display.text + line + "\n").right(16000)



const Observation=preload("res://mods/orbit_game/frontend/classic/observation.gd")


func _process(_dt:float) -> void:
	if not active:
		return
	apply.disabled=not ui.model.can_aim()
	var now:=Time.get_ticks_msec()
	if pro.visible and now>=next_update:
		_request_readout()
	if watch_line!="" and now>=watch_at:
		watch_at=now+interval_ms
		execute(watch_line)


func _request_readout() -> void:
	next_update=Time.get_ticks_msec()+250
	var parent:=primary.text.strip_edges()
	snapshot=Observation.read(ui.model,body,reference,parent)
	raw_json=JSON.stringify(snapshot,"  ",false,true) if not snapshot.is_empty() else ""
	last_query="observe "+body+" --origin "+(reference if reference!="" else "inertial")
	if parent!="":
		last_query+=" --primary "+parent
	copy_json.disabled=raw_json=="" and locked.is_empty()
	freeze.disabled=copy_json.disabled
	_render()


func _point() -> void:
	execute(_point_line())


func fail(message:String) -> void:
	note.text=message
	if terminal.visible:
		_log(message)


func execute(line:String) -> void:
	var args:=line.split(" ",false)
	if args.is_empty():
		return
	var op:=args[0]
	var id:=args[1] if args.size()>1 else body
	var m=ui.model
	if op=="help" or op=="describe":
		_log(Catalog.t("list [筛选]  /  select、focus、reference、pilot、target ID\nobserve ID --origin earth --primary earth\nwatch ID --hz 2  /  Ctrl+C 取消  /  current 返回当前\npoint SC-01 --frame RTN --ref earth --az 0deg --el 0deg --roll 0deg"))
		return
	if op=="list":
		var names:=PackedStringArray()
		for key in ids:
			if args.size()==1 or id.to_lower() in m.label(key).to_lower():
				names.append(m.label(key))
		_log(Catalog.t("共 %d 项  ")%names.size()+", ".join(names.slice(0,128)))
		return
	if op=="current":
		ui.current()
		return
	if op=="reference" and id=="inertial":
		ui.action("reference","")
		return
	if not m.known(id):
		fail(Catalog.t("未知物体 ")+id)
		return
	if op in ["select","focus","target","reference","pilot"]:
		ui.action(op,id)
		return
	var params:={}
	for i in range(2,args.size(),2):
		if i+1>=args.size() or not FLAGS.has(args[i]):
			fail(Catalog.t("请检查选项。输入 help 查看用法。"))
			return
		params[args[i]]=args[i+1]
	if op in ["observe","watch","state"]:
		var ref:String=params.get("--origin",reference)
		if ref=="inertial":
			ref=""
		var data:=Observation.read(m,id,ref,params.get("--primary",m.primary(id)))
		if data.is_empty():
			_stop_watch()
			fail(Catalog.t("缺少所选对象或参考系在此时刻的数据。"))
			return
		if op=="watch":
			var hz:=str(params.get("--hz","2")).to_float()
			if not (hz>=.1 and hz<=10.):
				_stop_watch()
				fail(Catalog.t("刷新频率范围为 0.1 至 10 Hz。"))
				return
			interval_ms=ceili(1000./hz)
			var stamp:=str([data.frame_seq,data.t_s,data.origin_id,data.branch])
			if watch_stamp==stamp:
				return
			watch_stamp=stamp
		_log(JSON.stringify(data,"",false,true))
		return
	if op!="point" or id!=pilot or not m.can_aim():
		fail(Catalog.t("只能在实况中对已接管且有姿控的飞船定向。"))
		return
	var angles:=Vector3.ZERO
	var index:=0
	for flag in ["--az","--el","--roll"]:
		var text:=str(params.get(flag,"0" if index==2 else "")).trim_suffix("deg")
		if not text.is_valid_float() or not is_finite(text.to_float()):
			fail(Catalog.t("请填写有效的方位角和仰角。"))
			return
		angles[index]=text.to_float()
		index+=1
	var frame:=Basis.IDENTITY
	if params.get("--frame","inertial")=="RTN":
		var parent:String=params.get("--ref",m.primary(id))
		if not m.feed.slots.has(parent):
			fail(Catalog.t("参考天体不可用。"))
			return
		frame=m.Geo.rtn(m.feed.relative(id,parent),m.feed.relative(id,parent,true))
		if frame.determinant()<.5:
			fail(Catalog.t("参考天体无法定义 RTN。"))
			return
	elif params.get("--frame","inertial")!="inertial":
		fail(Catalog.t("可用惯性轴或 RTN。"))
		return
	if absf(angles.y)>90.:
		fail(Catalog.t("仰角范围为 ±90°。"))
		return
	m.hold(m.Geo.pose(frame,angles.x,angles.y,angles.z))
	note.text=Catalog.t("已请求姿态控制，实际转向随物理时钟推进。")
