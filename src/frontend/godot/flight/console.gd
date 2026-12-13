extends Control
## The terminal and data page share versioned observations. Never authorize a
## proposal from terminal text. The only accept action is the review dialog.
const TEXT := Color("#edf0ed")
const MUTED := Color("#9ec3d3")
const HOT := Color("#ff753d")
const OPS := ["describe", "list", "state", "observe", "watch", "help", "result", "point",
		"select", "focus", "reference", "pilot", "target", "maneuver draft", "maneuver preview"]
const FLAGS := ["--ref","--primary","--origin","--fields","--frame","--vector","--quat","--roll",
		"--az","--el","--node","--edge","--offset","--isp","--r","--t","--n","--hz","--at","--side","--preview"]
var sender: Callable
var action: Callable
var replaying: Callable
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
var access := Button.new()
var grant := CheckButton.new()
var give_preview := CheckButton.new()
var grant_button := Button.new()
var attach := Button.new()
var scope := LineEdit.new()
var copy_json := Button.new()
var confirm := ConfirmationDialog.new()
var proposal_id := ""
var connect_line := ""
var raw_json := ""
var snapshot := {}
var locked := {}
var last_query := ""
var requested := ""
var granted := {}
var next_update := 0
var watch_line := ""
var watch_at := 0
var watch_stamp := ""
var last_direction := Vector3.ZERO
var seq := 0


func configure(send: Callable, perform: Callable, in_replay := Callable()) -> void:
	sender = send
	action = perform
	replaying = in_replay


func _read_only() -> bool:
	return replaying.is_valid() and replaying.call()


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
	_text(stack, "本局可读 ID   /   包含原点和主星，留空开放全体")
	_edit(stack,scope,"earth,SC-37,SC-64")
	scope.max_length = 4096
	var access_row := _row(stack)
	_button(access_row, "启用本局只读接入", _access, access)
	_button(access_row, "复制 WSL 连接命令", func(): DisplayServer.clipboard_set(connect_line), attach)
	var rights := _row(stack)
	rights.add_child(grant)
	grant.text = "定向建议"
	rights.add_child(give_preview)
	give_preview.text = "机动预览"
	_button(rights, "授权", _grant, grant_button)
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
	add_child(confirm)
	confirm.title = "审核建议"
	confirm.ok_button_text = "确认执行"
	confirm.cancel_button_text = "拒绝"
	confirm.confirmed.connect(func(): _decide(true))
	confirm.canceled.connect(func(): _decide(false))
	reset()


func reset() -> void:
	active = false
	pro.hide()
	terminal.hide()
	confirm.hide()
	ids = []
	body = ""
	pilot = ""
	reference = ""
	connect_line = ""
	proposal_id = ""
	requested = ""
	last_query = ""
	raw_json = ""
	preview_args.clear()
	snapshot.clear()
	locked.clear()
	granted.clear()
	history.clear()
	history_index = 0
	display.text = ""
	readout.text = "请选择观测对象"
	freeze.text = "固定帧"
	note.text = ""
	primary.clear()
	scope.clear()
	command.clear()
	_clear_input()
	_stop_watch()
	_permissions()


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
			readout.text = "正在读取…" if body else "请选择观测对象"
	if pilot != controlled:
		_clear_input()
		pilot = controlled
		_permissions()
	if reference != ref:
		requested = ""
		next_update = 0
		reference = ref


func preview(request_id: String, t: float, side: String, nodes: Array = []) -> void:
	var data := {}
	if request_id and is_finite(t):
		data = {"preview_id":request_id, "at_s":t, "side":"after" if side in ["right","after"] else "before"}
		# A node ID survives a JSON round trip even when its time moves one ULP.
		for node in nodes:
			if node.get("body_id",pilot)!=pilot or not node.has("node_id") or not node.has("time_s"):
				continue
			var start := float(node.time_s)
			if t==start or t==start+float(node.get("duration_s",0.)):
				data.erase("at_s")
				data.node_id = node.node_id
				data.edge = "start" if t==start else "end"
				break
	if data != preview_args:
		preview_args = data
		requested = ""
		# Coalesce pointer motion. This query only samples an existing prediction.
		next_update = mini(next_update,Time.get_ticks_msec()+100)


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
	if owner not in [command,az,el,roll,primary,scope]:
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
	if confirm.visible:
		_decide(false)
		return true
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


func _send(op: String, args: Dictionary, prefix := "P") -> String:
	if not active or not sender.is_valid():
		return ""
	seq += 1
	var key := "%s-%d-%d"%[prefix,Time.get_ticks_usec(),seq]
	sender.call({"request":{"v":1,"op":op,"request_id":key,"args":args}})
	return key


func _process(_delta: float) -> void:
	if not active:
		return
	apply.disabled = pilot.is_empty() or _read_only()
	var now := Time.get_ticks_msec()
	if pro.visible and now >= next_update and not body.is_empty() and requested.is_empty():
		_request_readout()
	if not watch_line.is_empty() and now >= watch_at:
		watch_at = now + 1000
		_send("text",{"line":watch_line},"W")


func _request_readout() -> void:
	if body.is_empty():
		return
	var ref := reference if reference else primary.text.strip_edges()
	if not ref:
		ref = body
	var args := {"body_ids":[body],"origin_id":ref}
	if primary.text.strip_edges():
		args.primary_id = primary.text.strip_edges()
	args.merge(preview_args)
	requested = _send("observe",args,"Q")
	next_update = Time.get_ticks_msec()+400


func _freeze() -> void:
	if not locked.is_empty():
		locked.clear()
		freeze.text = "固定帧"
	elif not raw_json.is_empty():
		locked = {"raw":raw_json,"query":last_query,"data":snapshot.duplicate(true)}
		freeze.text = "解除固定"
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
		readout.text = "暂无同帧数据"
		return
	var item: Dictionary = data.bodies[0]
	var lines := PackedStringArray()
	var stamp := "固定帧" if not locked.is_empty() else ("预测" if data.source=="preview" else "当前")
	lines.append("%s   ·   %s #%d   ·   T+%.3f s"%[item.body_id,stamp,data.frame_seq,data.t_s])
	lines.append("%s   /   原点 %s   /   主星 %s"%[data.axes,data.origin_id,data.primary_id])
	if item.state:
		lines.append("位置 km    "+_values(item.state.position_m,.001))
		lines.append("速度 km/s   "+_values(item.state.velocity_m_s,.001))
	if item.elements:
		var e: Dictionary = item.elements
		lines.append("a  %s km     e  %s     i  %s°"%[_number(e.a_m,.001,2),_number(e.e,1,6),_number(e.i_rad,180/PI,3)])
		lines.append("Ω  %s°     ω  %s°     ν  %s°"%[_number(e.node_longitude_rad,180/PI),_number(e.argp_rad,180/PI),_number(e.true_anomaly_rad,180/PI)])
		lines.append("近 / 远心距   %s / %s km"%[_number(e.periapsis_radius_m,.001,2),_number(e.apoapsis_radius_m,.001,2)])
		lines.append("周期   %s s"%_number(e.period_s,1,2))
	if item.mass:
		lines.append("干重  %s kg    燃料  %s kg"%[_number(item.mass.dry_kg),_number(item.mass.fuel_kg)])
	if item.energy:
		var energy: Dictionary = item.energy
		lines.append("比动能 / 比势能   %s / %s MJ/kg"%[_number(energy.specific_kinetic_j_kg,1e-6),_number(energy.specific_potential_j_kg,1e-6)])
		lines.append("比能  %s MJ/kg    总能  %s GJ"%[_number(energy.specific_orbital_j_kg,1e-6,6),_number(energy.orbital_j,1e-9)])
		if not locked.is_empty() and not snapshot.is_empty() and snapshot.primary_id == data.primary_id and snapshot.bodies[0].body_id == item.body_id and snapshot.source == data.source:
			var live = snapshot.bodies[0].energy
			if live and live.orbital_j != null and energy.orbital_j != null:
				lines.append("至 #%d   ΔE   %s J"%[snapshot.frame_seq,_number(live.orbital_j-energy.orbital_j)])
	if item.attitude:
		var a: Dictionary = item.attitude
		lines.append("舰体 → %s   /   x  y  z  w"%data.axes)
		lines.append("当前   "+_values(a.q_xyzw))
		lines.append("目标   "+_values(a.target_q_xyzw))
		lines.append("角速度 rad/s   "+_values(a.angular_velocity_body_rad_s))
		lines.append("余角  %s°   %s"%[_number(a.remaining_angle_rad,180/PI),a.status])
	for issue in item.issues:
		lines.append("%s   —   %s"%[issue.field,issue.code])
	readout.text = "\n".join(lines)


func _point_line() -> String:
	var frame := "--frame inertial" if axes.selected == 0 else "--frame RTN --ref "+primary.text.strip_edges()
	var extra := "" if roll.text.is_empty() else " --roll "+roll.text+"deg"
	return "point %s %s --az %sdeg --el %sdeg%s"%[pilot,frame,az.text,el.text,extra]


func _point() -> void:
	if _read_only():
		note.text = "事件回看中，只可观察"
		return
	if pilot.is_empty() or not az.text.is_valid_float() or not el.text.is_valid_float() or (not roll.text.is_empty() and not roll.text.is_valid_float()):
		note.text = "请先接管并输入有效角度"
		return
	_send("text",{"line":_point_line()})


func _permissions() -> void:
	scope.editable = connect_line.is_empty()
	access.text = "关闭外部接入" if connect_line else "启用本局只读接入"
	attach.disabled = connect_line.is_empty()
	var rights: Array = granted.get(pilot,[])
	grant.button_pressed = "propose.point" in rights
	give_preview.button_pressed = "maneuver.preview" in rights
	grant_button.disabled = connect_line.is_empty() or pilot.is_empty()
	grant_button.text = "更新 "+pilot if pilot else "未接管"
	apply.disabled = pilot.is_empty()
	apply.text = "应用方向  "+pilot if pilot else "未接管"


func _access() -> void:
	var args := {"enabled":connect_line.is_empty()}
	if args.enabled and not scope.text.strip_edges().is_empty():
		var readable := []
		for id in scope.text.split(",",false):
			readable.append(id.strip_edges())
		args.body_ids = readable
	_send("access",args)


func _grant() -> void:
	var rights := []
	if grant.button_pressed:
		rights.append("propose.point")
	if give_preview.button_pressed:
		rights.append("maneuver.preview")
	_send("access",{"enabled":true,"body_id":pilot,"grant":rights})


func _review(data: Dictionary) -> void:
	proposal_id = data.proposal_id
	if _read_only():
		_decide(false)
		return
	var text := "%s   /   %s   /   依据帧 #%d\n"%["外部建议" if data.source=="external" else "终端预览",data.body_id,data.basis_frame_seq]
	if data.has("dv_m_s"):
		text += "节点 %s    T+%.3f s    参考体 %s\n"%[data.node_id,data.t_s,data.reference_body_id]
		text += "RTN Δv  %s m/s    比冲 %.2f s\n"%[_values(data.dv_m_s),data.isp_s]
		if data.has("ignition_s"):
			text += "自动拟合    T+%.5f s 点火    %.3f N × %.5f s\n"%[data.ignition_s,data.thrust_n,data.duration_s]
			text += "拟合偏差 %.5f m    %.6f m/s\n"%[data.position_error_m,data.velocity_error_m_s]
		text += "预计耗油 %s kg\n确认后提交整份机动计划。"%_number(data.fuel_used_kg)
	else:
		text += "场景惯性系   "+("指向 "+_values(data.direction) if data.has("direction") else "四元数 "+_values(data.q))
		text += "\n确认后改变目标姿态。"
	confirm.dialog_text = text
	confirm.popup_centered()


func _decide(accept: bool) -> void:
	if proposal_id:
		_send("proposal.accept" if accept and not _read_only() else "proposal.reject",{"proposal_id":proposal_id})
	proposal_id = ""
	confirm.hide()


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
	if _read_only() and line.get_slice(" ",0) not in ["describe","list","state","observe","watch","result","help"]:
		_log("事件回看中，只可观察")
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
	_send("text",{"line":line})


func _log(line: String) -> void:
	display.text = (display.text + line + "\n").right(16000)


func receive(reply: Dictionary) -> void:
	if not active:
		return
	var op: String = reply.get("op","")
	var key: String = reply.get("request_id","")
	var data = reply.get("data")
	if op == "proposal.closed":
		if proposal_id == reply.get("proposal_id"):
			proposal_id = ""
			confirm.hide()
	if op == "observe" and key.begins_with("Q-"):
		if key != requested:
			return
		requested = ""
		if not reply.ok:
			raw_json = ""
			snapshot.clear()
			if locked.is_empty():
				readout.text = "暂无同帧数据   /   "+reply.error.code
			return
		raw_json = reply.raw_json
		snapshot = data
		last_query = "observe %s --origin %s"%[data.bodies[0].body_id,data.origin_id]
		if data.primary_id:
			last_query += " --primary "+str(data.primary_id)
		if reply.has("preview_id"):
			last_query += " --preview %s"%reply.preview_id
			if reply.get("node_id"):
				last_query += " --node %s --edge %s"%[reply.node_id,reply.edge]
			else:
				last_query += " --at %.9fs"%data.t_s
			last_query += " --side %s"%reply.side
		_render()
		return
	if not reply.ok:
		if op == "watch":
			_stop_watch()
		note.text = "未生效   /   "+reply.error.code
		_log(note.text)
		return
	if op == "access":
		connect_line = data.get("command","")
		granted = data.get("grants",{})
		_permissions()
		note.text = "外部接入已关闭" if not connect_line else "已开放所选名册与观测。复制命令在 WSL 终端连接。"
		return
	if op == "proposal":
		_review(data)
		return
	if data is Dictionary and data.has("action"):
		action.call(data.action,data.body_id)
	if op == "watch":
		watch_at = Time.get_ticks_msec()+ceili(1000.0/float(reply.hz))
		var stamp := str([data.frame_seq,data.paused,data.context_revision])
		if stamp == watch_stamp:
			return
		watch_stamp = stamp
	if op == "point" or op.begins_with("proposal."):
		note.text = "%s   /   %s"%[key,reply.status]
		next_update = 0
	_log("%s   %s   %s"%[key,reply.status,reply.get("raw_json",JSON.stringify(data,"",false,true))])
