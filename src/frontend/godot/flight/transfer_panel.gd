extends VBoxContainer
## An independent window scan and an editable finite-burn transfer in the local long scene.
const TARGETS := ["moon","mars","venus","mercury","jupiter_barycenter"]
const NAMES := ["月球","火星 · 质心近似","金星","水星","木星 · 质心近似"]
const KINDS := ["capture","flyby","return"]
const DAY := 86400.
var ui
var body := OptionButton.new()
var kind := OptionButton.new()
var correction := CheckBox.new()
var auto_energy := CheckBox.new()
var orbital := VBoxContainer.new()
var back_row: HBoxContainer
var plot = preload("res://flight/window_plot.gd").new()
var info: Label
var selected: Label
var mode: Label
var wait_button: Button
var recalc: Button
var axes := [[],[]]
var source_time := -1.
var basis := {}
var chosen := {}
var last_target := ""
var remaining_at := 0.
var to_event: Button
var to_correction: Button
var correction_at := 0.


func setup(editor) -> void:
	ui = editor
	hide()
	var line = ui._row(self)
	for label in NAMES:
		body.add_item(label)
	for label in ["进入轨道","无动力飞掠","绕月自由返回"]:
		kind.add_item(label)
	line.add_child(ui._fill(body))
	line.add_child(ui._fill(kind))
	ui._button(line,"手动节点",ui._manual)
	ui._button(line,"多站借力",ui.tour.display)
	body.item_selected.connect(func(_i): preset())
	kind.item_selected.connect(func(_i): preset())
	mode = ui._write(self,"",ui.BLUE)
	mode.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	line = ui._row(self)
	field(line,"到达高度 km","alt",100.)
	field(line,"保留 kg","fuel",0.)
	field(line,"Δv m/s","dv",12900.)
	add_child(orbital)
	line = ui._row(orbital)
	auto_energy.text = "圆轨比能"
	auto_energy.button_pressed = true
	line.add_child(auto_energy)
	field(line,"比能 km²/s²","energy",0.)
	ui._button(line,"重置圆轨",circular)
	auto_energy.toggled.connect(func(_on): changed())
	line = ui._row(orbital)
	field(line,"轨道倾角 °","inc",0.)
	field(line,"路径角 °","gamma",0.)
	var note = ui._write(orbital,"倾角相对黄道 J2000，0° 顺行、180° 逆行。路径角相对当地水平面，向外为正。",ui.GRAY,13)
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	back_row = ui._row(self)
	field(back_row,"地球返回近地点 km","back",400.)
	line = ui._row(self)
	correction.text = "中途修正"
	line.add_child(correction)
	field(line,"在途 %","fraction",60.)
	field(line,"飞行天数","tof",4.)
	correction.toggled.connect(func(_on): changed())
	line = ui._row(self)
	ui._fill(ui._button(line,"求解当前出发",func(): request(false)))
	recalc = ui._button(line,"途中重算",func(): request(false,true))
	ui._button(line,"停止",ui._cancel_window)
	line = ui._row(self)
	to_correction = ui._button(line,"步进至修正前 10 分钟",func(): ui.step_requested.emit((correction_at-ui.feed.clock-600.)/DAY))
	to_event = ui._button(line,"步进至到达时刻",func(): ui.step_requested.emit((remaining_at-ui.feed.clock)/DAY))
	line = ui._row(self)
	field(line,"最迟出发 +天","delay",15.)
	field(line,"在途天数","lo",2.)
	field(line,"至","hi",6.)
	line = ui._row(self)
	ui._fill(ui._button(line,"扫描出发窗口",func(): request(true)))
	ui._button(line,"省油",func(): pick_best(false))
	ui._button(line,"早到",func(): pick_best(true))
	wait_button = ui._button(line,"步进到出发日",advance)
	plot.days = true
	add_child(plot)
	plot.hide()
	plot.choose.connect(pick)
	plot.inspect.connect(inspect)
	info = ui._write(self,"",ui.BLUE)
	info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	selected = ui._write(self,"",ui.ORANGE)
	selected.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART


func field(line, text: String, key: String, value: float) -> void:
	ui._write(line,text,ui.GRAY,13)
	ui._numeric_input(line,"journey_"+key,value,changed)


func set_field(key: String, value: float) -> void:
	ui.fields["journey_"+key].text = String.num(value,10)


func value(key: String) -> float:
	return ui._num("journey_"+key)


func circular() -> void:
	auto_energy.set_pressed_no_signal(true)
	set_field("gamma",0.)
	changed()


func preset() -> void:
	var moon := body.selected == 0
	kind.set_item_disabled(2,not moon)
	if not moon and kind.selected == 2:
		kind.select(0)
	orbital.visible = kind.selected == 0
	back_row.visible = kind.selected == 2
	correction.disabled = kind.selected == 2
	correction.set_pressed_no_signal(not moon)
	set_field("alt",[100.,300.,500.,300.,5000.][body.selected])
	set_field("tof",2.5 if kind.selected == 2 else [4.,310.,190. if kind.selected==0 else 150.,110.,580.][body.selected])
	set_field("delay",[10.,300.,300.,200.,120.][body.selected])
	set_field("lo",[2.,160.,80.,60.,300.][body.selected])
	set_field("hi",[6.,360.,220.,220.,700.][body.selected])
	set_field("inc",0.)
	circular()


func show_panel() -> void:
	ui.plate.hide()
	ui.quick_actions.hide()
	ui.ships.hide()
	ui.draft.hide()
	ui.confirm_button.get_parent().hide()
	ui.heading.text = "远航规划    /    "+ui.pilot+"    ·    T+%.3f 天"%(ui.feed.clock/DAY)
	ui.scroll.scroll_vertical = 0
	show()
	if last_target.is_empty():
		preset()
	else:
		changed()
	last_target = TARGETS[body.selected]
	if not ui.library.active().is_empty() and remaining_at > ui.feed.clock+30. and kind.selected!=2:
		set_field("tof",(remaining_at-ui.feed.clock-30.)/DAY)
		correction.set_pressed_no_signal(true)
		changed()
	if ui.primary!="earth":
		ui._note("已进入目标天体轨道。直达规划从地球出发，当前可用手动节点。")
	else:
		ui._note("请先暂停并接管 SC-01" if ui.controlled_pilot()!=ui.pilot else "选择目标与约束。求解后可编辑点火，完整预览通过后再确认。")


func changed() -> void:
	if not visible:
		return
	ui._cancel_window()
	ui._invalidate()
	plot.hide()
	chosen = {}
	info.text = ""
	selected.text = ""
	wait_button.disabled = true
	ui.fields.journey_energy.editable = not auto_energy.button_pressed
	ui.fields.journey_fraction.editable = correction.button_pressed
	var is_active: bool = not ui.library.active().is_empty()
	to_correction.visible = is_active and correction_at>ui.feed.clock+600.
	to_event.visible = remaining_at>ui.feed.clock
	recalc.disabled = not is_active or not correction.button_pressed or kind.selected == 2
	if auto_energy.button_pressed and is_finite(value("alt")):
		var dest: Dictionary = ui.feed.bodies.get(TARGETS[body.selected],{})
		var r := float(dest.get("r",0.))+value("alt")*1000.
		if r>0.:
			set_field("energy",-float(dest.get("m",0.))*float(ui.feed.info.G)/(2.*r)*1.e-6)
	mode.text = "滑行时重算会替换未来 30 秒后的全部剩余节点。飞行天数从新边界起算。" if is_active else "窗口只估算代价。选中格点后先步进到出发日，再从当时的轨道求解。"


func request(scan: bool, replan := false) -> void:
	var feed = ui.feed
	if not feed.ready or not feed.timing.get("paused",false) or ui.controlled_pilot()!=ui.pilot:
		ui._note("请暂停并接管本船")
		return
	ui._cancel_window()
	source_time = feed.clock
	basis = feed.request_basis()
	if correction.button_pressed and (not is_finite(value("fraction")) or value("fraction")<10. or value("fraction")>90.):
		ui._note("请将修正时机设在航程的 10% 至 90% 之间")
		return
	var params := {"body_id":ui.pilot,"target_body_id":TARGETS[body.selected],"arrival_kind":KINDS[kind.selected],
			"altitude_m":value("alt")*1000.,"reserve_kg":value("fuel"),"budget_m_s":value("dv"),
			"correction_fraction":value("fraction")*.01 if correction.button_pressed else 0.,
			"wait_days":0.,"flight_days":value("tof"),"replan":replan}
	if kind.selected==0:
		params.inclination_deg = value("inc")
		params.path_angle_deg = value("gamma")
		if not auto_energy.button_pressed:
			params.energy_m2_s2 = value("energy")*1.e6
	elif kind.selected==2:
		params.earth_altitude_m = value("back")*1000.
	for entry in params.values():
		if entry is float and not is_finite(entry):
			ui._note("请核对输入数值")
			return
	if scan:
		if not (is_finite(value("delay")) and is_finite(value("lo")) and is_finite(value("hi"))
				and value("delay")>=0. and value("lo")>0. and value("hi")>=value("lo")):
			ui._note("请核对出发范围及飞行天数")
			return
		axes = [axis(0.,value("delay")),axis(value("lo"),value("hi"))]
		params.wait_days = axes[0]
		params.flight_days = axes[1]
	ui.window_id = feed.command("flight.transfer_windows" if scan else "flight.transfer",params)
	ui._note("正在扫描窗口 · 理想脉冲估算" if scan else "正在隔离求解 · IAS15 持续推力修正")


func axis(a: float, b: float) -> Array:
	if a==b:
		return [a]
	var samples := []
	for i in 21:
		samples.append(lerpf(a,b,i/20.))
	return samples


func inspect(cell: Dictionary) -> void:
	if cell.is_empty():
		info.text = ""
		return
	var detail := "超出覆盖或无解"
	if cell.has("delta_v_m_s"):
		detail = "Δv %.2f m/s   余速 %.2f km/s   耗油 %.1f kg"%[cell.delta_v_m_s,cell.arrival_v_inf_m_s*.001,cell.fuel_kg]
		if cell.status=="budget":
			detail += " · 超预算"
	info.text = "+%.2f 天出发   飞行 %.2f 天\n%s"%[cell.wait_days,cell.flight_days,detail]


func pick_best(early: bool) -> void:
	if not plot.visible:
		ui._note("请先扫描当前条件的窗口")
		return
	var choice := {}
	for row in plot.cells:
		for c in row:
			if c.status!="estimate":
				continue
			var arrival: float = c.wait_days+c.flight_days
			if choice.is_empty() or (early and arrival<choice.wait_days+choice.flight_days) or (
					(not early or arrival==choice.wait_days+choice.flight_days) and c.delta_v_m_s<choice.delta_v_m_s):
				choice = c
	if choice.is_empty():
		ui._note("搜索范围内无可用粗估，请检查燃料、时间和覆盖")
	else:
		pick(choice)


func pick(cell: Dictionary) -> void:
	inspect(cell)
	if cell.get("status")!="estimate":
		return
	chosen = cell
	plot.chosen = cell
	plot.queue_redraw()
	set_field("tof",cell.flight_days)
	wait_button.disabled = cell.wait_days<=0.
	selected.text = "已选  +%.2f 天出发    飞行 %.2f 天    预计 Δv %.2f km/s"%[cell.wait_days,cell.flight_days,cell.delta_v_m_s*.001]


func advance() -> void:
	if chosen.is_empty() or basis!=ui.feed.request_basis() or source_time!=ui.feed.clock:
		ui._note("时钟已变，请重新选窗")
		return
	ui.step_requested.emit(chosen.wait_days)


func remember_commit(goal: Dictionary, nodes: Array, start: float) -> void:
	remaining_at = goal.get("return_s",goal.arrival_s)
	correction_at = 0.
	for n in nodes:
		if n.id=="correction":
			correction_at = start+n.start_s


func receive(packet: Dictionary) -> void:
	ui.window_id = ""
	if basis!=ui.feed.request_basis() or source_time!=ui.feed.clock or not ui.feed.timing.get("paused",false):
		ui._note("出发状态已改变，请重新计算")
		return
	if not packet.get("ok",false):
		ui._note(str(packet.get("error","未找到候选")))
		return
	if packet.has("rows"):
		plot.configure(axes[0],axes[1])
		for row in packet.rows:
			plot.add_cells(row)
		plot.show()
		ui._note("亮色格点为低 Δv，斜线格点为超预算或无解。实际点火仍需复核。")
		pick_best(false)
		return
	ui._invalidate()
	ui.target = packet.constraint.target_body_id
	ui.window_epoch = source_time
	ui.window_basis = basis
	ui.nodes = packet.segments.duplicate(true)
	ui.constraint = packet.constraint.duplicate(true)
	ui.constraint.merge(basis,true)
	ui.constraint.context_revision = int(ui.constraint.context_revision)
	if ui.constraint.replan:
		ui.library.revision_of = ui.library.identity()
		ui.library.delay = 30.
	ui.horizon = ui.constraint.review_end_s-source_time
	ui.focus_index = 0
	ui.selected_cell = {}
	ui._show_draft()
	ui._note("求解完成 · %d 段点火，预计耗油 %.2f kg。请完整预览并核对实际轨道。"%[ui.nodes.size(),packet.fuel_kg])
