extends RefCounted
var ui
var model
var feed
var slider: HSlider
var slider_epoch := 0.
var dragging := false
var pause: Button
var instant: LineEdit
var edge: Button
var choices: OptionButton
var pair_status: Label
var corrections := []
var lock: Button
var preview: Button
var compatible := false
var prior := []
var forecast_panel: CenterContainer
var apply_button: Button


func setup(parent) -> void:
	ui = parent
	model = ui.model
	feed = ui.feed


func build(footer) -> void:
	pause = ui.button(footer,"继续",ui.pause_flight)
	var speeds := [1,2,5,10] if model.local() else [1,10,100,3600]
	var speed := OptionButton.new()
	for rate in speeds:
		speed.add_item(str(rate)+"×")
	speed.focus_mode = Control.FOCUS_NONE
	speed.item_selected.connect(func(i): feed.command("runtime_timing",{"time_scale":speeds[i]}))
	speed.select(maxi(0,speeds.find(int(feed.timing.get("time_scale",1)))))
	footer.add_child(speed)
	if model.local():
		ui.button(footer,"步进…",ui.steps.open,true)
	slider = HSlider.new()
	slider.tooltip_text = "沿时间轴选择预览时刻。主图按住 Shift 悬停轨迹，Shift + 单击固定，松开取消临时预览。"
	slider.step = .01
	slider.custom_minimum_size.y = 29.
	slider.draw.connect(draw_ruler)
	slider.focus_mode = Control.FOCUS_NONE
	slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ui.expand(slider)
	footer.add_child(slider)
	dragging = false
	slider_epoch = feed.clock
	slider.drag_started.connect(func(): dragging = true)
	slider.drag_ended.connect(func(_changed): dragging = false)
	slider.value_changed.connect(func(dt): pin(slider_epoch+dt,"left","draft" if model.review.draft else "base"))
	instant = LineEdit.new()
	instant.custom_minimum_size.x = 110
	instant.placeholder_text = "T+ 秒"
	instant.text_submitted.connect(func(value):
		instant.release_focus()
		var raw: String = value.trim_prefix("T+")
		var parts := raw.split(":")
		var t := 0.
		for field in parts:
			if not field.is_valid_float():
				ui.notify("请输入相对秒或 T+时:分:秒")
				return
			t = t*60.+field.to_float()
		pin(t,"left","draft" if model.review.draft else "base"))
	footer.add_child(instant)
	edge = ui.button(footer,"点火前",func():
		pin(model.review.time(),"right" if model.review.side=="left" else "left",model.review.branch))
	choices = OptionButton.new()
	choices.custom_minimum_size.x = 165
	choices.fit_to_longest_item = false
	choices.item_selected.connect(func(i):
		var hits := prior.duplicate()
		var hit: Dictionary = hits[i]
		pin(hit.time,"left",hit.branch)
		model.review.candidates = hits
		model.review.sticky = hit)
	footer.add_child(choices)
	prior = []
	ui.button(footer,"返回当前",current)
	ui.button(footer,"预测",forecast)


func draw_ruler() -> void:
	var min_x := 8.
	var width := slider.size.x-16.
	var ticks := maxi(2,floori(width/82.))
	var y := slider.size.y*.5
	for i in range(ticks*5+1):
		var x := min_x+width*i/(ticks*5.)
		var length := 7. if i%5==0 else 3.5
		slider.draw_line(Vector2(x,y-length),Vector2(x,y+length),Color(ui.DIM,.54),1.)


func forecast() -> void:
	if is_instance_valid(forecast_panel):
		return
	forecast_panel = CenterContainer.new()
	ui.add_child(forecast_panel)
	forecast_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	forecast_panel.mouse_filter = Control.MOUSE_FILTER_STOP
	forecast_panel.gui_input.connect(func(e):
		if e is InputEventMouseButton and e.pressed and e.button_index==MOUSE_BUTTON_LEFT:
			dismiss_forecast())
	var panel = ui.surface(forecast_panel,18,true)
	panel.mouse_filter = Control.MOUSE_FILTER_STOP
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation",10)
	panel.add_child(box)
	var heading = ui.row(box)
	ui.expand(ui.label(heading,"积分轨迹   /   预测范围",ui.TEXT,18))
	ui.button(heading,"×",dismiss_forecast)
	var scope := "本局所有对象" if model.local() else "更改会影响所有实况订阅者"
	if model.fleet:
		scope = "天体、最多 16 艘关注船"
		if feed.info.scene.has("pair"):
			scope += "和预设双船"
	ui.label(box,scope,ui.DIM,13)
	ui.divider(box)
	var id: String = model.selected
	if not feed.slots.has(id) or model.parent_body(id)=="":
		id = model.pilot if model.pilot!="" else model.orbit_window.body
	var window = model.orbit_window
	var period: float = window.period(model,id)
	var valid := is_finite(period) and period>0.
	var mode = ui.options(box,"forecast_mode",["自定秒数","按周期 · "+model.label(id) if valid else "按周期 · 请先选择对象"],1 if valid and window.turns and window.body==id else 0,func(_i): pass)
	mode.set_item_disabled(1,not valid)
	var value = ui.spin(box,"forecast_s",model.horizon,1,maxf(1.,horizon_limit()),1,func(_x): pass)
	value.suffix = "s"
	if "transfer" in feed.info.get("scene",{}).get("capabilities",[]):
		var days = ui.row(box)
		for n in [5,30,180,365,730]:
			ui.expand(ui.button(days,str(n)+" 天",func():
				value.value = minf(n*86400.,horizon_limit())
				mode.select(0)
				mode.item_selected.emit(0)))
	var cycles = ui.spin(box,"forecast_turns",maxi(window.turns,1),1,20,1,func(_x): pass)
	cycles.suffix = "圈"
	var shortcuts = ui.row(box)
	shortcuts.visible = valid
	for count in [1,2,3,5,10]:
		ui.expand(ui.button(shortcuts,str(count)+" 圈",func():
			mode.select(1)
			cycles.value = count
			mode.item_selected.emit(1)))
	var note = ui.label(box,"",ui.DIM,13)
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	note.custom_minimum_size = Vector2(374,54)
	var explain := func():
		cycles.visible = mode.selected==1
		value.visible = mode.selected==0
		if not valid:
			note.text = "选中有主星的束缚轨道对象后可按周期显示。无周期或逃逸轨道请用秒数。"
		elif mode.selected==1:
			var limit := horizon_limit()
			note.text = "%s 绕 %s   ·   估计每圈 %.1f 秒\n主图按积分轨迹实际转角截取。"%[id,model.label(model.parent_body(id)),period]
			if period*cycles.value>limit:
				note.text += " 预计超过可用的 %.0f 秒，仅显示已覆盖部分。"%limit
		else:
			note.text = "也可按 "+id+" 的轨道周期显示。只改变预测范围，保留机动草稿。"
	mode.item_selected.connect(func(_i): explain.call())
	cycles.value_changed.connect(func(_x): explain.call())
	explain.call()
	var row = ui.row(box)
	ui.expand(ui.button(row,"取消",dismiss_forecast))
	apply_button = ui.expand(ui.button(row,"应用到本局" if model.local() else "更改共享预测",func():
		if mode.selected==1:
			cycles.apply()
			apply_forecast(id,int(cycles.value),period)
		else:
			value.apply()
			apply_forecast("",0,value.value)
		dismiss_forecast(),true))


func dismiss_forecast() -> void:
	if is_instance_valid(forecast_panel):
		forecast_panel.queue_free()
		forecast_panel = null
		apply_button = null
		for key in ["forecast_mode","forecast_s","forecast_turns"]:
			ui.parts.erase(key)


func horizon_limit() -> float:
	var maximum := 604800. if feed.info.has("sim_core_protocol") else 86400.
	if model.local():
		if "transfer" in feed.info.get("scene",{}).get("capabilities",[]):
			return float(feed.info.scene.coverage_s)-feed.clock
		maximum = minf(maximum,float(feed.info.get("scene",{}).get("coverage_s",INF))-feed.clock)
	return maximum


func apply_forecast(id: String, turns: int, seconds: float) -> void:
	if not feed.ready or not is_finite(seconds) or seconds<=0. or horizon_limit()<1.:
		ui.notify("当前场景没有可用的预测时长")
		return
	var parent: String = model.parent_body(id) if turns else ""
	if turns and (not feed.slots.has(id) or parent==""):
		ui.notify("选中的周期参考对象已离开")
		return
	# Reserve a little extra integration time for secular changes and the
	# interval before the next forecast packet. Never fabricate a closed arc.
	var requested := seconds*turns*1.08+60. if turns else seconds
	model.horizon = clampf(requested,1.,horizon_limit())
	model.orbit_window.configure(id,parent,turns)
	if turns:
		model._watch(id)
		model.tracks_dirty = true
		model.refresh_track()
	if model.local():
		feed.command("future_settings",{"future_horizon":model.horizon})
	else:
		ui.forecast()
	ui.field.refresh()
	update()


func pin(t: float, side: String, path: String) -> void:
	if is_finite(t):
		model.review.pin(t,side,path)
		ui.cursor_changed()


func nudge(dt: float) -> void:
	var r = model.review
	pin(maxf(feed.clock,(r.time() if is_finite(r.time()) else feed.clock)+dt),r.side,r.branch)


func current() -> void:
	model.review.current()
	ui.cursor_changed()
	ui.field.refresh()


func display_name(id: String) -> String:
	return model.label(id) if feed.lagrange.points.has(id) else id


func readout(id: String,anchor: String) -> String:
	if not id or not feed.ready:
		return ""
	var review = model.review
	var parts := []
	var paths := ["base","draft"] if is_finite(review.time()) and not review.draft.is_empty() else ["base"]
	if paths.size()>1 and review.ideal.has(id):
		paths = ["base","ideal","draft"]
	if model.engagement and is_finite(review.time()) and paths.has(review.branch):
		# The comparison drawer and mark use this branch. Keep the active
		# prediction visible even beside the manual editor on a narrow map.
		paths = [review.branch]
	for path in paths:
		var row: Dictionary = review.relative(model,id,anchor,path)
		var name := "草稿" if path=="draft" else "原轨迹" if is_finite(review.time()) else "当前"
		if path=="ideal":
			name = "理想"
		elif path=="draft" and review.ideal.has(id):
			name = "实烧预览"
		if not row:
			parts.append(name+" 缺样")
			continue
		var speed := "速度未知"
		if row.has("v"):
			speed = ui.distance_text(row.v.length())+"/s"
			if row.p.dot(row.v)!=0:
				speed += " 接近" if row.p.dot(row.v)<0 else " 远离"
		parts.append(name+"  "+ui.distance_text(row.p.length())+"  "+speed)
	return "%s / %s    "%[display_name(id),display_name(anchor) if anchor!="" else "惯性系"]+"    ".join(parts)


func update() -> void:
	if not model.live or (not ui.benchmark.visible and not is_instance_valid(slider)):
		return
	ui.role_line.text = "聚焦  %s      参考  %s      %s      比较  %s"%[display_name(ui.field.focus) if ui.field.focus!="" else "—",display_name(model.reference) if model.reference!="" else "惯性系","接管  "+model.pilot if model.pilot!="" else "观察",model.partner if model.partner!="" else "—"]
	var id: String = model.subject()
	var other: String = model.partner if model.partner!="" else model.reference
	ui.read_line.text = readout(id,other)
	if not model.review.event_frame.is_empty():
		ui.read_line.text = "事件姿态回看   T+%.3f s   /   返回当前退出"%model.review.event_frame.time_s
	if ui.benchmark.visible:
		return
	pause.disabled = not feed.ready
	pause.text = "继续" if model.paused() else "暂停"
	var r = model.review
	var t: float = r.time()
	# Range compares its endpoints with a relative tolerance. Keep the slider
	# in window seconds and hold the same time origin for the whole drag.
	if not dragging:
		slider_epoch = feed.clock
		slider.set_block_signals(true)
		var stop: float = model.orbit_window.end if not model.plot.active() and r.draft.is_empty() else INF
		slider.max_value = maxf(1.,minf(model.horizon,stop-feed.clock))
		slider.value = t-slider_epoch if is_finite(t) else 0.
		slider.set_block_signals(false)
	if not instant.has_focus():
		instant.text = "%.3f"%t if is_finite(t) else ""
	edge.disabled = not is_finite(t)
	edge.text = "点火前" if r.side=="left" else "点火后"
	choices.visible = r.candidates.size()>1
	if choices.visible and prior!=r.candidates:
		prior = r.candidates.duplicate()
		choices.clear()
		for hit in prior:
			choices.add_item("%s · %d · %.2f s"%[hit.id,hit.lap,hit.time])


func dock(box) -> void:
	if ui.benchmark.fleet_burn:
		ui.label(box,"船队遥测",ui.TEXT,18)
	elif ui.benchmark.visible:
		ui.label(box,"双船遥测",ui.TEXT,18)
	else:
		ui.button(box,"双船取景",func(): ui.field.go_to("pair"))
	pair_status = ui.label(box,"",ui.TEXT,15)
	pair_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	corrections.clear()
	compatible = false
	if not model.local():
		return
	if ui.benchmark.visible:
		var plan: Dictionary = ui.benchmark.plan
		ui.divider(box)
		ui.label(box,"全队点火    /    1×" if ui.benchmark.fleet_burn else "交会计划    /    1×",ui.TEXT,18)
		for line in ui.benchmark.burn_lines():
			ui.label(box,line,ui.DIM).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		ui.label(box,"T+%s s    暂停并生成报告"%String.num(plan.stop_s),ui.DIM)
		ui.divider(box)
		if ui.benchmark.fleet_burn:
			ui.label(box,"全部天区持续参与仿真，镜头只切换显示区域。",ui.DIM,14).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
			return
		ui.label(box,"锁定条件    /    "+plan.port_id,ui.TEXT,18)
		var limit: Dictionary = ui.benchmark.level.capture
		ui.label(box,"闭合    0 – %s mm/s"%String.num(limit.closing_m_s*1000),ui.DIM)
		ui.label(box,"横移    ≤ %s mm/s"%String.num(limit.drift_m_s*1000),ui.DIM)
		ui.label(box,"偏心    ≤ %s mm"%String.num(limit.offset_m*1000),ui.DIM)
		ui.label(box,"轴线    ≤ %s°    滚转    ≤ %s°"%[String.num(limit.angle_deg),String.num(limit.roll_deg)],ui.DIM)
		ui.divider(box)
		ui.label(box,"淡线为瞬时轨道，亮线为数值预测。",ui.DIM,13).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		return
	ui.label(box,"接口平移修正  /  mm/s",ui.DIM,14)
	for key in ["横向","垂直","接近"]:
		var row = ui.row(box)
		ui.expand(ui.label(row,key))
		corrections.append(ui.spin(row,key,0,-1000,1000,.001,func(_x): pass))
	ui.button(box,"填入当前建议",suggest)
	preview = ui.button(box,"预览平移修正…",func():
		var values: Array = corrections.map(func(c): return c.value)
		ui.planner.open_translation(model.pilot,model.partner,model.primary(model.pilot),model.physical_ref(),values))
	lock = ui.button(box,"允许锁定",func():
		feed.command("flight.lock",{"body_id":model.pilot,"target_id":model.partner,
			"allowed":not feed.frame.get("proximity",{}).get("allowed",false)}))
	ui.button(box,"打开主图天球   2",ui.set_layer.bind("sky",true))


func suggest() -> void:
	var pair: Dictionary = feed.frame.get("proximity",{})
	if pair.has("suggested_mm_s"):
		for i in corrections.size():
			corrections[i].value = pair.suggested_mm_s[i]


func update_dock() -> void:
	if ui.benchmark.fleet_burn:
		var info: Dictionary = feed.frame.get("fleet_burn",{})
		pair_status.text = "正在燃烧    %d / %d 艘\n全队耗油    %.3f kg"%[
			info.get("active_ships",0),ui.benchmark.level.count,info.get("fuel_kg",0.)]
		return
	var p: Dictionary = feed.frame.get("proximity",{})
	var valid: bool = model.review.event_frame.is_empty() and not is_finite(model.review.time()) and p.get("compatible",false) and model.partner==feed.frame.get("target","") and model.pilot==feed.frame.get("pilot","")
	if not corrections.is_empty():
		lock.disabled = not valid or p.get("locked",false)
		lock.text = "取消允许锁定" if p.get("allowed",false) else "允许锁定"
		preview.disabled = lock.disabled or not model.paused()
		if valid and not compatible:
			suggest()
		compatible = valid
	if not model.pair_ready():
		pair_status.text = "等待双船状态…" if ui.benchmark.visible else "请接管一艘航天器，另选比较对象。"
		return
	if not model.review.event_frame.is_empty() or is_finite(model.review.time()):
		pair_status.text = "回看中 · 返回当前查看接口遥测"
		return
	var reading: String = "船心距离   "+ui.distance_text(feed.relative(model.subject(),model.partner).length())
	if valid:
		var port: Dictionary = feed.bodies[model.pilot].tags.port
		var status: String = "已锁定" if p.locked else "已允许锁定" if p.allowed else "待授权"
		reading += "\n%s 接口  ·  %s\n间隙  %.2f mm\n闭合  %.2f mm/s\n偏心  %.2f / %.2f mm\n横移  %.2f / %.2f mm/s\n轴线  %.3f°   滚转  %.3f°"%[port.id,status,p.gap_m*1000,p.closing_m_s*1000,p.offset_m[0]*1000,p.offset_m[1]*1000,p.drift_m_s[0]*1000,p.drift_m_s[1]*1000,p.angle_deg,p.roll_deg]
	pair_status.text = reading


func recall(item: Dictionary) -> void:
	model.review.recall(item)
	ui.cursor_changed()
	ui.field.refresh()


func events() -> void:
	if model.event_log.is_empty():
		ui.popup("事件记录","暂无事件" if model.events.is_empty() else "\n".join(model.events.slice(0,8)))
		return
	var panel := AcceptDialog.new()
	panel.title = "事件回看  /  仅显示权威记录"
	ui.add_child(panel)
	var scroll := ScrollContainer.new()
	panel.add_child(scroll)
	var box := VBoxContainer.new()
	scroll.add_child(box)
	for item in model.event_log:
		var label: String = item.get("reason","碰撞") if item.kind=="contact" else item.kind
		var title := "T+%.3f s   %s   %s"%[item.time_s,label,str(item.get("bodies",[]))]
		var b = ui.button(box,title,func():
			recall(item)
			ui.popup(title,JSON.stringify(item,"  ").left(520)+"\n缺少事件侧与接触点时，方位未知。返回当前可退出回看。")
			panel.hide())
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
	panel.visibility_changed.connect(func():
		if not panel.visible:
			panel.queue_free())
	panel.popup_centered(Vector2i(600,380))
