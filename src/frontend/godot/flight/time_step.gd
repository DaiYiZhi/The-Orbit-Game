extends Control
## The preview advances a private world. Only an explicit stop-time choice
## advances live physics from the original paused command basis.
const Motion = preload("res://flight/motion.gd")
const Coordinates = preload("res://flight/coordinates.gd")
const UNITS := [60.,3600.,86400.]
const REASONS := {"completed":"步进完成","contact":"已到达对接锁定时刻",
	"coverage_end":"已到星历终点","canceled":"步进已停止，保留已算进度"}
var ui
var feed
var dialog := CenterContainer.new()
var begin_button: Button
var amount := LineEdit.new()
var units := OptionButton.new()
var range_text := Label.new()
var preset: HBoxContainer
var progress := ProgressBar.new()
var seek := HSlider.new()
var line: Label
var play: Button
var skip: Button
var rate := OptionButton.new()
var samples := []
var state := ""
var request := ""
var start_s := 0.
var end_s := 0.
var cursor := 0.
var running := false
var summary := ""
var remaining := false
var choose_stop := CheckBox.new()
var mode_note: Label
var picking := false
var applying := false
var basis := {}
var targets: HBoxContainer
var target_time := LineEdit.new()
var apply_stop: Button
var editing := false


func setup(parent) -> void:
	ui = parent
	feed = ui.feed
	hide()
	set_anchors_and_offsets_preset(PRESET_FULL_RECT)
	mouse_filter = MOUSE_FILTER_STOP
	ui.add_child(dialog)
	dialog.hide()
	dialog.set_anchors_and_offsets_preset(PRESET_FULL_RECT)
	dialog.mouse_filter = MOUSE_FILTER_STOP
	dialog.z_index = 3
	var card = ui.surface(dialog,18,true)
	card.mouse_filter = MOUSE_FILTER_STOP
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation",9)
	card.add_child(box)
	var heading = ui.row(box)
	ui.expand(ui.label(heading,"步进   /   选择时刻",ui.TEXT,18))
	ui.button(heading,"×",dialog.hide)
	ui.divider(box)
	var row = ui.row(box)
	ui.label(row,"向前推进",ui.CYAN)
	row.add_child(ui.expand(amount))
	amount.select_all_on_focus = true
	amount.text = "10"
	amount.text_changed.connect(func(_s): remaining = false; validate())
	for unit in ["分钟","小时","天"]:
		units.add_item(unit)
	units.item_selected.connect(func(_i): remaining = false; validate())
	row.add_child(units)
	preset = ui.row(box)
	for option in [[1,0,"1 分钟"],[10,0,"10 分钟"],[1,1,"1 小时"],[6,1,"6 小时"],[1,2,"1 天"]]:
		ui.expand(ui.button(preset,option[2],choose.bind(option[0],option[1])))
	ui.expand(ui.button(preset,"到终点",to_end))
	range_text.add_theme_color_override("font_color",ui.CYAN)
	box.add_child(range_text)
	choose_stop.text = "先计算，再选停点"
	choose_stop.button_pressed = true
	box.add_child(choose_stop)
	choose_stop.toggled.connect(func(_active): update_mode())
	mode_note = ui.label(box,"",ui.TEXT,14)
	ui.label(box,"实际推进会执行已确认机动并扣除燃料，对接锁定时提前停止。",ui.DIM,14)
	ui.label(box,"实际推进保留手动草稿的相对偏移，选窗候选和旧预览失效。",ui.DIM,14)
	ui.divider(box)
	var actions = ui.row(box)
	ui.expand(ui.button(actions,"取消",dialog.hide))
	begin_button = ui.expand(ui.button(actions,"计算预演",begin,true))
	update_mode()
	var panel = ui.surface(self,10,true)
	panel.set_anchors_preset(PRESET_CENTER_BOTTOM)
	panel.offset_left = -401
	panel.offset_right = 401
	panel.offset_top = -144
	panel.offset_bottom = -8
	var stack := VBoxContainer.new()
	panel.add_child(stack)
	line = ui.label(stack,"",ui.CYAN,16)
	line.clip_text = true
	row = ui.row(stack)
	play = ui.button(row,"暂停回放",toggle_playback)
	seek.step = 0.
	seek.focus_mode = FOCUS_NONE
	seek.size_flags_vertical = SIZE_SHRINK_CENTER
	seek.value_changed.connect(seek_to)
	row.add_child(ui.expand(seek))
	for speed in [.25,.5,1.,2.,4.]:
		rate.add_item(String.num(speed)+"×")
	rate.select(2)
	rate.focus_mode = FOCUS_NONE
	row.add_child(rate)
	progress.max_value = 1.
	progress.size_flags_vertical = SIZE_SHRINK_CENTER
	progress.custom_minimum_size.y = 22
	row.add_child(ui.expand(progress))
	skip = ui.button(row,"停止计算",stop)
	targets = ui.row(stack)
	ui.label(targets,"停在 T+",ui.TEXT,14)
	target_time.custom_minimum_size.x = 122
	target_time.select_all_on_focus = true
	target_time.placeholder_text = "秒"
	target_time.focus_entered.connect(func(): running = false; editing = true; show_time(cursor))
	target_time.text_changed.connect(func(_s): editing = true; running = false; validate_target())
	target_time.text_submitted.connect(func(_s): inspect_target())
	targets.add_child(target_time)
	ui.label(targets,"秒",ui.DIM,14)
	ui.button(targets,"查看",inspect_target)
	ui.button(targets,"−1 s",nudge.bind(-1.))
	ui.button(targets,"+1 s",nudge.bind(1.))
	ui.button(targets,"中点",func(): seek_to((end_s-start_s)*.5))
	ui.button(targets,"终点",func(): seek_to(end_s-start_s))
	apply_stop = ui.expand(ui.button(targets,"推进并停在此处",accept_target,true))
	apply_stop.tooltip_text = "从本局暂停帧实际推进到所选时刻，并保持暂停。已确认的机动会照常执行。"
	feed.step_sample.connect(collect)
	feed.snapshot.connect(func():
		if dialog.visible:
			validate())
	feed.message.connect(receive)
	feed.lost.connect(reset)


func update_mode() -> void:
	if choose_stop.button_pressed:
		begin_button.text = "计算预演"
		mode_note.text = "先在副本计算，拖动或输入时间后再推进本局。取消预演不会推进。"
	else:
		begin_button.text = "直接推进"
		mode_note.text = "直接推进到终点，之后只读回放。中途停止会保留已算进度。"


func open() -> void:
	if not ui.model.local() or not feed.ready or visible or ui.benchmark.visible:
		return
	if not ui.model.paused():
		ui.pause_flight()
	ui.field.cancel_pointer()
	validate()
	dialog.show()
	amount.grab_focus()
	amount.select_all()


func choose(value: int, index: int) -> void:
	remaining = false
	amount.text = str(value)
	units.select(index)
	validate()


func to_end() -> void:
	remaining = true
	units.select(1)
	amount.text = String.num(available()/3600.,9)
	validate()


func available() -> float:
	return maxf(0.,float(feed.info.get("scene",{}).get("coverage_s",0.))-feed.clock)


func duration() -> float:
	if remaining:
		return available()
	var raw := amount.text.strip_edges()
	return raw.to_float()*UNITS[units.selected] if raw.is_valid_float() else 0.


func validate() -> bool:
	var dt := duration()
	var left := available()
	var valid: bool = is_finite(dt) and dt>0. and dt<=left and feed.clock+dt>feed.clock
	var text := "当前 T+%.3f s     星历剩余 %.6f 小时\n"%[feed.clock,left/3600.]
	# Timing can arrive ahead of KIN1 while the preceding frame awaits credit.
	if not ui.model.paused() or feed.frame.get("frame_sequence",-1)<feed.timing.get("frame_sequence",-1):
		text += "正在暂停，请稍候…"
		valid = false
	elif left<=0.:
		text += "已到本局星历终点"
	elif not valid:
		text += "请输入正数且不超过剩余时长，或选择「到终点」"
	else:
		text += "预计到达 T+%.3f s"%(feed.clock+dt)
	range_text.text = text
	begin_button.disabled = not valid
	return valid


func begin() -> void:
	if visible or not ui.model.local() or not feed.ready or not validate() or ui.benchmark.visible:
		return
	dialog.hide()
	picking = choose_stop.button_pressed
	applying = false
	basis = feed.request_basis()
	var params: Dictionary = basis.duplicate()
	params.duration_s = duration()
	if not picking:
		ui.planner.before_step()
	request = feed.command("flight.step_preview" if picking else "flight.step",params)
	if request.is_empty():
		ui.notify("未连接到本机仿真")
		return
	start_s = feed.clock
	end_s = start_s+params.duration_s
	state = "compute"
	summary = ""
	collect(feed.frame,feed.rows)
	ui.roster.hide()
	ui.timeline.current()
	ui.rail.hide()
	ui.lanes.hide()
	ui.read_line.hide()
	ui.toast.hide()
	ui.nav.hide()
	ui.field.guide_switch.hide()
	ui.field.integrated_switch.hide()
	ui.field.release_hover()
	ui.field.show_guide_switch = false
	ui.footer.get_parent().hide()
	ui.status.text = "预演中 · 本局暂停" if picking else "正在计算"
	_show_controls(false)
	show()
	_progress(start_s)


func _show_controls(replaying: bool) -> void:
	progress.visible = not replaying
	for control in [seek,rate,play]:
		control.visible = replaying
	targets.visible = replaying and picking
	skip.text = "取消预演" if picking else "跳到结果" if replaying else "停止推进"
	skip.disabled = false


func _progress(t: float) -> void:
	progress.value = (t-start_s)/(end_s-start_s)
	line.text = "%s     T+%.3f → %.3f s     %.1f%%"%["预演 · 本局未推进" if picking else "本局推进中",start_s,end_s,progress.value*100.]


func collect(header: Dictionary, rows: PackedFloat64Array) -> void:
	if state!="compute" or header.get("step_id",request)!=request:
		return
	var t := float(header.t)
	if applying:
		_progress(t)
		return
	if not samples.is_empty() and t<=samples.back().t:
		return
	var pair: Dictionary = header.get("pair_delta",{})
	var shift := Coordinates.transform(feed.info.get("inertial_origin",{}),header.get("inertial_origin",{}))
	var poses: Dictionary = header.get("attitudes",{})
	if not header.get("centers",{}).is_empty():
		# Bake sparse COM updates into the initial replay sample only.
		poses = poses.duplicate()
		for id in header.centers:
			poses[id] = poses[id].merged({"com_body_m":header.centers[id]},true)
	if header.get("metadata_delta",false) and not samples.is_empty():
		var previous: Dictionary = samples.back().attitudes
		poses = previous if poses.is_empty() else previous.merged(poses,true)
	samples.append({"t":t,"rows":rows,"ids":pair.get("ids",[]),"delta":PackedFloat64Array(pair.get("state",[])),
		"shift":shift,"attitudes":poses,"origin":header.get("origin_revision"),"motion":header.get("motion_revision")})
	_progress(t)


func receive(packet: Dictionary) -> void:
	var kind: String = packet.get("type","")
	if dialog.visible and kind=="runtime_timing":
		validate()
	if picking and visible and (feed.request_basis()!=basis or not ui.model.paused()):
		summary = "本局状态已变，预演失效"
		finish()
		return
	if state!="compute" or packet.get("request_id")!=request or packet.get("stream_instance_id",ui.model.instance)!=ui.model.instance:
		return
	if not packet.get("ok",true):
		summary = str(packet.get("error","步进失败"))
		finish()
	elif kind=="flight.step_progress":
		_progress(packet.time_s)
	elif kind=="flight.step_preview_done" and picking:
		if packet.reason=="canceled" or samples.size()<2 or skip.disabled:
			summary = "已取消预演，本局未推进"
			finish()
			return
		end_s = samples.back().t
		summary = "已取消预演，本局未推进"
		state = "play"
		ui.status.text = "选择停点 · 本局仍在 T+%.3f s"%start_s
		_show_controls(true)
		seek.max_value = end_s-start_s
		running = false
		seek.tooltip_text = "拖动选择时刻，左右键微调一秒。回车只查看，点击推进后本局才会前进。"
		show_time(end_s-start_s)
	elif kind=="flight.step_done" and not picking:
		collect(feed.frame,feed.rows)
		end_s = feed.clock
		summary = "%s    T+%.3f s   ·   已推进 %.3f s"%[REASONS.get(packet.reason,"步进结束"),end_s,end_s-start_s]
		if applying or samples.size()<2 or packet.reason=="canceled":
			finish()
			return
		state = "play"
		ui.status.text = "回放中 · 仿真已暂停"
		_show_controls(true)
		seek.tooltip_text = "只读回放，拖动不会改变本局时钟。"
		seek.max_value = end_s-start_s
		running = true
		show_time(0.)


func seek_to(offset: float) -> void:
	if state!="play":
		return
	target_time.release_focus()
	editing = false
	running = false
	show_time(offset)


func nudge(delta: float) -> void:
	if editing and not inspect_target():
		return
	seek_to(cursor+delta)


func validate_target() -> bool:
	var raw := target_time.text.strip_edges().trim_prefix("T+")
	var value := raw.to_float()
	var ok := raw.is_valid_float() and is_finite(value) and value>=start_s and value<=end_s
	apply_stop.disabled = not ok or value<=start_s
	if not ok:
		line.text = "请输入 T+%.6f 到 %.6f 之间的秒数"%[start_s,end_s]
	elif editing:
		line.text = "目标 T+%.6f s   ·   回车查看，确认推进后本局会停在选定时间"%value
	return ok


func inspect_target() -> bool:
	if not editing:
		return true
	if not validate_target():
		return false
	seek_to(target_time.text.strip_edges().trim_prefix("T+").to_float()-start_s)
	return true


func accept_target() -> void:
	if state!="play" or not picking or not inspect_target() or cursor<=0.:
		return
	if not feed.ready or not ui.model.paused() or feed.request_basis()!=basis or feed.clock!=start_s:
		summary = "本局状态已变，请重新计算"
		finish()
		return
	var params: Dictionary = basis.duplicate()
	params.duration_s = cursor
	ui.planner.before_step()
	request = feed.command("flight.step",params)
	if request.is_empty():
		summary = "未连接到本机仿真"
		finish()
		return
	picking = false
	applying = true
	running = false
	end_s = start_s+cursor
	state = "compute"
	feed.replay = {}
	samples.clear()
	ui.field.refresh()
	ui.status.text = "正在推进到停点"
	_show_controls(false)
	_progress(start_s)


func show_time(offset: float) -> void:
	if state!="play":
		return
	cursor = clampf(offset,0.,end_s-start_s)
	var t := start_s+cursor
	var i := 0
	while i+1<samples.size()-1 and samples[i+1].t<=t:
		i += 1
	var a: Dictionary = samples[i]
	var b: Dictionary = samples[i+1]
	# Never smooth an impulse, rebase or docking discontinuity into a fictitious curve.
	if t>=b.t:
		feed.replay = b
	elif a.origin!=b.origin or a.motion!=b.motion or a.ids!=b.ids:
		feed.replay = a
	else:
		var dt: float = b.t-a.t
		var u: float = (t-a.t)/dt
		var result := a.duplicate()
		result.t = t
		result.rows = Motion.hermite(a.rows,b.rows,dt,u)
		if a.delta.size()==6 and b.delta.size()==6:
			result.delta = Motion.hermite(a.delta,b.delta,dt,u)
		# Untouched attitudes share the same dictionary. Only interpolate
		# rotating ships, leaving the simulation's original samples immutable.
		if not is_same(a.attitudes,b.attitudes):
			result.attitudes = a.attitudes.duplicate()
			for id in b.attitudes:
				var left: Dictionary = a.attitudes.get(id,{})
				var right: Dictionary = b.attitudes[id]
				if is_same(left,right) or not left.has("q") or not right.has("q"):
					continue
				if left.has("com_body_m") and right.has("com_body_m"):
					var c := []
					for j in 3:
						c.append(lerpf(left.com_body_m[j],right.com_body_m[j],u))
					result.attitudes[id] = left.merged({"com_body_m":c},true)
				if left.q==right.q:
					continue
				var q0 := Quaternion(left.q[0],left.q[1],left.q[2],left.q[3]).normalized()
				var q1 := Quaternion(right.q[0],right.q[1],right.q[2],right.q[3]).normalized()
				var q := q0.slerp(q1,u)
				result.attitudes[id] = result.attitudes[id].merged({"q":[q.x,q.y,q.z,q.w]},true)
		feed.replay = result
	seek.set_value_no_signal(cursor)
	play.text = ("暂停预演" if running else "播放预演") if picking else ("暂停回放" if running else "继续回放")
	line.text = "回放    T+%.2f s    /    结果 T+%.2f s     ·     空格暂停，拖动查看"%[feed.display_clock,end_s]
	if picking:
		line.text = "预演    T+%.3f s     /     %.3f s     ·     将推进 %.3f s     ·     本局未推进"%[start_s+cursor,end_s,cursor]
		if absf(feed.display_clock-(start_s+cursor))>.000001:
			line.text = "目标 T+%.3f s    ·    跨越状态变化，显示前一采样 T+%.3f s"%[start_s+cursor,feed.display_clock]
		if not editing:
			target_time.text = String.num(start_s+cursor,9)
			apply_stop.disabled = cursor<=0.
	ui.field.refresh()
	ui.field.guide_switch.hide()
	ui.field.integrated_switch.hide()


func advance(delta: float) -> void:
	if state=="play" and running:
		var factor: float = [.25,.5,1.,2.,4.][rate.selected]
		var length := end_s-start_s
		var seconds := clampf(3.+log(1.+length/60.),3.,12.)
		var next := cursor+delta*factor*length/seconds
		if next>=length:
			if picking:
				seek_to(length)
			else:
				finish()
		else:
			show_time(next)


func toggle_playback() -> void:
	if state=="play":
		if editing and not inspect_target():
			return
		running = not running
		show_time(0. if running and cursor>=end_s-start_s else cursor)


func stop() -> void:
	if state=="play":
		finish()
	elif state=="compute" and not skip.disabled:
		if not feed.command("flight.cancel_step",{"step_id":request}).is_empty():
			skip.disabled = true
			skip.text = "正在停止…"


func finish() -> void:
	reset()
	ui.field.refresh()
	ui.update_values()
	ui.notify(summary)


func reset() -> void:
	dialog.hide()
	if visible:
		ui.field.show_guide_switch = true
		ui.read_line.show()
		ui.nav.show()
		ui.footer.get_parent().show()
		ui.update_layers()
	hide()
	feed.replay = {}
	state = ""
	request = ""
	running = false
	samples.clear()
	picking = false
	applying = false
	editing = false
	basis = {}
