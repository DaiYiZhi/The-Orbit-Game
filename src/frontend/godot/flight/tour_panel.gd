extends VBoxContainer
## Multi-encounter planning. Only the normal draft editor can request a preview token.
const MOONS := ["io","europa","ganymede","callisto"]
const PLANETS := ["moon","mercury","venus","earth","mars","jupiter","jupiter_barycenter","saturn",
		"saturn_barycenter","uranus_barycenter","neptune_barycenter","pluto","titan"]
const LABEL := {"moon":"月球","mercury":"水星","venus":"金星","earth":"地球","mars":"火星*",
		"jupiter":"木星","saturn":"土星","jupiter_barycenter":"木星*","saturn_barycenter":"土星*",
		"uranus_barycenter":"天王星*","neptune_barycenter":"海王星*","pluto":"冥王星",
		"io":"木卫一","europa":"木卫二","ganymede":"木卫三","callisto":"木卫四","titan":"土卫六"}
const RATIOS := [[],[1,1],[2,1],[3,2],[4,3],[3,4],[4,5],[5,4],[5,3]]
const DAY := 86400.
var ui
var targets := []
var stages := []
var table := VBoxContainer.new()
var alternatives := VBoxContainer.new()
var orbit := VBoxContainer.new()
var stops := VBoxContainer.new()
var kind := OptionButton.new()
var circular := CheckBox.new()
var search_line: HBoxContainer
var compare: Button
var route_help: Label
var epoch := -1.
var basis := {}
var group := ""
var active_events := []
var automatic := CheckBox.new()
var time_line: HBoxContainer
var floor_line: HBoxContainer
var manual_line: HBoxContainer
var preference := OptionButton.new()
var add_button: Button
var solve_button: Button
var filter_button: Button
var pool := GridContainer.new()
var allowed := {}


func setup(editor) -> void:
	ui = editor
	hide()
	var line = ui._row(self)
	automatic.text = "自动选站"
	line.add_child(automatic)
	automatic.toggled.connect(func(_on): mode_changed())
	ui._button(line,"重置",reset_route)
	add_button = ui._button(line,"＋ 添加相遇",func():
		if stages.size()<6:
			append_leg(targets[0],1. if jovian() else 140.,100.)
			changed())
	ui._button(line,"手动节点",ui._manual)
	add_child(stops)
	route_help = ui._write(self,"",ui.GRAY,13)
	route_help.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(table)
	time_line = ui._row(self)
	field(time_line,"在途天数","earliest",1.)
	field(time_line,"至","latest",100.)
	for label in ["省油","早到","均衡"]:
		preference.add_item(label)
	preference.item_selected.connect(func(_i): changed())
	time_line.add_child(preference)
	search_line = ui._row(self)
	field(search_line,"最少借力","min_count",0.)
	field(search_line,"最多借力","count",3.)
	floor_line = ui._row(self)
	field(floor_line,"最低飞掠 km","floor",100.)
	filter_button = ui._button(floor_line,"候选天体 ▾",func(): pool.visible = not pool.visible)
	pool.columns = 3
	add_child(pool)
	pool.hide()
	manual_line = ui._row(self)
	field(manual_line,"中途日期浮动 ±天","flex",45.)
	line = ui._row(self)
	kind.add_item("末站飞掠")
	kind.add_item("末站捕获")
	kind.item_selected.connect(func(_i): changed())
	line.add_child(ui._fill(kind))
	field(line,"余油 kg","reserve",0.)
	field(line,"Δv m/s","budget",12900.)
	add_child(orbit)
	line = ui._row(orbit)
	circular.text = "圆轨比能"
	circular.toggled.connect(func(_on): changed())
	line.add_child(circular)
	field(line,"比能 km²/s²","energy",-80.)
	line = ui._row(orbit)
	field(line,"黄道倾角 °","inc",0.)
	field(line,"路径角 °","gamma",0.)
	line = ui._row(self)
	field(line,"途中修正 %","tcm",60.)
	solve_button = ui._button(line,"自动规划并拟合",func(): request(false))
	ui._fill(solve_button)
	compare = ui._button(line,"比较候选",func(): request(true))
	ui._button(line,"取消计算",ui._cancel_window)
	add_child(alternatives)


func field(parent, label: String, key: String, initial: float) -> void:
	ui._write(parent,label,ui.GRAY,13)
	ui._numeric_input(parent,"tour_"+key,initial,changed)


func input(parent, initial, hint: String) -> LineEdit:
	var box := LineEdit.new()
	box.custom_minimum_size.x = 62
	box.placeholder_text = hint
	box.tooltip_text = hint
	box.text = str(initial)
	box.select_all_on_focus = true
	box.text_changed.connect(func(_v): changed())
	parent.add_child(ui._fill(box))
	return box


func value(box: LineEdit) -> float:
	var text := box.text.strip_edges()
	return text.to_float() if text.is_valid_float() else NAN


func jovian() -> bool:
	return ui.primary=="jupiter"


func clear(parent) -> void:
	for child in parent.get_children():
		parent.remove_child(child)
		child.queue_free()


func append_leg(key: String, days: float, km: float, ratio := 0, phi := "", boost := 0.) -> void:
	var holder := VBoxContainer.new()
	table.add_child(holder)
	var top = ui._row(holder)
	var title = ui._write(top,"%02d"%(stages.size()+1),ui.BLUE)
	var dest := OptionButton.new()
	for k in targets:
		dest.add_item(LABEL[k])
	dest.select(maxi(0,targets.find(key)))
	dest.item_selected.connect(func(_i): changed())
	top.add_child(ui._fill(dest))
	var time = input(top,days,"本段飞行天数")
	var day_label = ui._write(top,"天",ui.GRAY,13)
	var altitude = input(top,km,"高度，单位 km")
	ui._write(top,"km",ui.GRAY,13)
	var remove = ui._button(top,"移除",func(): remove_leg(holder))
	var line = ui._row(holder)
	ui._write(line,"B 方位 °",ui.GRAY,13)
	var angle = input(line,phi,"自动")
	ui._write(line,"近心点 +m/s",ui.GRAY,13)
	var delta = input(line,boost,"0 为无动力")
	var locked := CheckBox.new()
	locked.text = "锁定日期"
	locked.toggled.connect(func(_on): changed())
	line.add_child(locked)
	locked.visible = not jovian()
	var resonance := OptionButton.new()
	for pair in RATIOS:
		resonance.add_item("自由转移" if pair.is_empty() else "共振 %d∶%d"%pair)
	resonance.select(ratio)
	resonance.item_selected.connect(func(_i): changed())
	line.add_child(resonance)
	resonance.visible = jovian()
	stages.append({"holder":holder,"title":title,"dest":dest,"days":time,"day_label":day_label,"alt":altitude,
			"angle":angle,"boost":delta,"locked":locked,"res":resonance,"remove":remove})


func remove_leg(holder) -> void:
	if stages.size()<2:
		return
	for i in stages.size():
		if holder==stages[i].holder:
			stages.remove_at(i)
			table.remove_child(holder)
			holder.queue_free()
			changed()
			return


func reset_route() -> void:
	clear(table)
	stages = []
	kind.select(0)
	circular.set_pressed_no_signal(true)
	for key in ["inc","gamma","reserve"]:
		ui.fields["tour_"+key].text = "0"
	ui.fields.tour_tcm.text = "60"
	ui.fields.tour_flex.text = "45"
	ui.fields.tour_budget.text = "12900"
	for check in allowed.values():
		check.set_pressed_no_signal(true)
	ui.fields.tour_count.text = "3"
	ui.fields.tour_min_count.text = "0"
	ui.fields.tour_floor.text = "100"
	ui.fields.tour_earliest.text = "0.5" if jovian() else "60"
	var available: float = (float(ui.feed.info.scene.coverage_s)-ui.feed.clock)/DAY
	ui.fields.tour_latest.text = str(minf(30. if jovian() else 1200.,floor(available)))
	preference.select(0)
	automatic.set_pressed_no_signal(true)
	append_leg(targets[0],1. if jovian() else 180.,100. if jovian() else 500.)
	changed()


func mode_changed() -> void:
	if automatic.button_pressed:
		while stages.size()>1:
			var previous: Dictionary = stages.pop_front()
			table.remove_child(previous.holder)
			previous.holder.queue_free()
	changed()


func changed() -> void:
	if not visible or stages.is_empty():
		return
	ui._cancel_window()
	ui._invalidate()
	clear(alternatives)
	orbit.visible = kind.selected==1
	ui.fields.tour_energy.editable = not circular.button_pressed
	var last: Dictionary = stages.back()
	var key: String = targets[last.dest.selected]
	var moon := key=="moon"
	if circular.button_pressed and is_finite(value(last.alt)):
		var dest: Dictionary = ui.feed.bodies[key]
		var radius := float(dest.r)+1000.*value(last.alt)
		if radius>0.:
			ui.fields.tour_energy.text = String.num(-float(dest.m)*float(ui.feed.info.G)/(2.*radius)*1.e-6,9)
	var auto := automatic.button_pressed and not moon
	add_button.visible = not automatic.button_pressed
	add_button.disabled = stages.size()>=6
	search_line.visible = auto
	time_line.visible = auto
	floor_line.visible = auto
	if not auto:
		pool.hide()
	manual_line.visible = not auto and not jovian() and not moon
	compare.visible = auto or jovian()
	compare.text = "比较候选" if auto else "比较共振"
	solve_button.text = "自动规划并拟合" if auto else "求解指定航线"
	for i in stages.size():
		var s: Dictionary = stages[i]
		s.title.text = "目的地" if auto else "%02d"%(i+1)
		s.remove.visible = not auto and stages.size()>1
		s.days.visible = not auto
		s.day_label.visible = not auto
		s.angle.get_parent().visible = not auto
		s.locked.visible = not jovian() and i<stages.size()-1
		var linked: bool = jovian() and i>0 and s.dest.selected==stages[i-1].dest.selected
		s.res.visible = linked
		if not linked:
			s.res.select(0)
		s.days.editable = s.res.selected==0
		s.angle.editable = not (s==last and orbit.visible)
		s.boost.editable = s.angle.editable
		if not s.angle.editable:
			s.angle.text = ""
			s.boost.text = "0"
	if auto:
		route_help.text = "选择目的地和到达高度。系统从本船当前轨道出发，联合搜索借力天体、顺序和相遇日期。"
		if jovian():
			route_help.text += " 可重复近飞同一颗卫星。"
		else:
			route_help.text += " * 表示系统质心近似。"
	elif moon:
		route_help.text = "月球飞掠 · 选择高度、B 平面方位和近心点加速，查看地轨变化。"
	elif jovian():
		route_help.text = "重复相遇可设周期比。3∶2 表示卫星绕木星 3 圈、飞船 2 圈。"
	else:
		route_help.text = "每行填本段天数。中间行高度为最低值，末站为目标值。锁定日期保持累计到达时间。* 为质心近似。"
	if not auto:
		route_help.text += " 方位留空自动选侧，近心点加速填 0 表示无动力。"
	ui._note("最少借力设为 0 时会比较直达方案。时间按出发至末站的天数计算。" if auto else "指定路线将在完整预览中逐站复核。")


func display() -> void:
	ui._cancel_window()
	ui._invalidate()
	ui.journey.hide()
	ui.ships.hide()
	ui.draft.hide()
	ui.plate.hide()
	ui.quick_actions.hide()
	ui.confirm_button.get_parent().hide()
	ui.scroll.scroll_vertical = 0
	show()
	ui.heading.text = "木卫巡游   /   "+ui.pilot if jovian() else "借力与多站远航   /   "+ui.pilot
	var context: String = ui.feed.scene+"@"+ui.primary
	if group!=context:
		group = context
		targets = []
		for key in (MOONS if jovian() else PLANETS):
			if ui.feed.bodies.has(key):
				targets.append(key)
		clear(pool)
		allowed = {}
		for key in targets:
			if key in ["moon","titan"]:
				continue
			var check := CheckBox.new()
			check.text = LABEL[key]
			check.button_pressed = true
			check.toggled.connect(func(_on): changed())
			pool.add_child(check)
			allowed[key] = check
		if not jovian():
			targets.erase(ui.primary)
			targets.erase("moon")
			if ui.primary=="earth":
				targets.push_back("moon")
			if ui.primary in PLANETS:
				targets.push_back(ui.primary)
		reset_route()
	else:
		changed()
	clear(stops)
	var line = ui._row(stops)
	if ui.feed.scene=="journey":
		ui._button(line,"返回直达规划",func():
			hide()
			ui.journey.show_panel())
	for event in active_events:
		if event.time_s>ui.feed.clock+.001:
			ui._button(line,"步进至下一站 · "+LABEL[event.id],func():
				ui.step_requested.emit((event.time_s-ui.feed.clock)/DAY))
			break
	if not active_events.is_empty() and active_events.back().time_s>ui.feed.clock+.001:
		line = ui._row(stops)
		ui._button(line,"步进至末站",func():
			ui.step_requested.emit((active_events.back().time_s-ui.feed.clock)/DAY))
		ui._note("航线已确认。建议按相遇时刻步进，避免改变多年积分的停步时刻。")
		if not ui.library.active().is_empty():
			ui._button(line,"重算剩余航段",resume)


func resume() -> void:
	if not ui.feed.timing.get("paused",false) or ui.controlled_pilot()!=ui.pilot:
		ui._note("请先暂停并接管本船")
		return
	ui._cancel_window()
	epoch = ui.feed.clock
	basis = ui.feed.request_basis()
	ui.window_id = ui.feed.command("flight.transfer",{"body_id":ui.pilot,"resume_tour":true,
			"correction_fraction":ui._num("tour_tcm")*.01})
	ui._note("保留已确认的各站条件和日期，从 30 秒后的状态重新计算剩余点火")


func request(scan: bool) -> void:
	var feed = ui.feed
	if not feed.ready or not feed.timing.get("paused",false) or ui.controlled_pilot()!=ui.pilot:
		ui._note("请暂停并接管本船")
		return
	var auto: bool = automatic.button_pressed and targets[stages.back().dest.selected]!="moon"
	var route := []
	for s in stages:
		var leg := {"id":targets[s.dest.selected],"days":value(s.days),"altitude_m":value(s.alt)*1000.,
				"locked":s.locked.visible and s.locked.button_pressed,"boost_m_s":value(s.boost)}
		if auto:
			leg = {"id":leg.id,"altitude_m":leg.altitude_m}
		elif not s.angle.text.strip_edges().is_empty():
			leg.b_angle_deg = value(s.angle)
		if s.res.selected:
			leg.resonance = RATIOS[s.res.selected]
		for v in leg.values():
			if v is float and not is_finite(v):
				ui._note("请核对各站的天数、高度、方位与推进量")
				return
		route.append(leg)
	var params := {"body_id":ui.pilot,"target_body_id":route.back().id,"route":route,
			"arrival_kind":"capture" if orbit.visible else "flyby","altitude_m":route.back().altitude_m,
			"reserve_kg":ui._num("tour_reserve"),"budget_m_s":ui._num("tour_budget"),
			"correction_fraction":ui._num("tour_tcm")*.01,"auto_route":auto,
			"flex_days":ui._num("tour_flex"),"max_assists":ui._num("tour_count")}
	if auto:
		params.erase("route")
		params.min_days = ui._num("tour_earliest")
		params.max_days = ui._num("tour_latest")
		params.min_assists = ui._num("tour_min_count")
		params.min_altitude_m = ui._num("tour_floor")*1000.
		params.allowed_bodies = allowed.keys().filter(func(k): return allowed[k].button_pressed)
		params.preference = ["fuel","time","balanced"][preference.selected]
		params.erase("flex_days")
	if orbit.visible:
		params.inclination_deg = ui._num("tour_inc")
		params.path_angle_deg = ui._num("tour_gamma")
		if not circular.button_pressed:
			params.energy_m2_s2 = ui._num("tour_energy")*1.e6
	for v in params.values():
		if v is float and not is_finite(v):
			ui._note("请核对燃料、角度和窗口参数")
			return
	ui._cancel_window()
	epoch = feed.clock
	basis = feed.request_basis()
	ui.window_id = feed.command("flight.transfer_windows" if scan else "flight.transfer",params)
	ui._note("搜索中 · 比较直达和不同途经顺序" if scan else "正在逐段拟合 · 复算真实推力、转向和多体引力，可随时取消")


func use_option(option: Dictionary) -> void:
	automatic.set_pressed_no_signal(false)
	clear(table)
	stages = []
	if option.has("flex_days"):
		ui.fields.tour_flex.text = str(option.flex_days)
	for item in option.route:
		var idx := 0
		if item.has("resonance"):
			idx = maxi(0,RATIOS.find([int(item.resonance[0]),int(item.resonance[1])]))
		append_leg(item.id,item.days,item.altitude_m*.001,idx,str(item.get("b_angle_deg","")),item.get("boost_m_s",0.))
	changed()
	ui._note("已载入途经顺序，点「求解指定航线」复算实际点火")


func receive(packet: Dictionary) -> void:
	ui.window_id = ""
	if basis!=ui.feed.request_basis() or epoch!=ui.feed.clock or not ui.feed.timing.get("paused",false):
		ui._note("出发状态已改变，请重新计算")
		return
	if not packet.get("ok",false):
		ui._note(str(packet.get("error","求解失败")))
		return
	if packet.has("routes"):
		clear(alternatives)
		for option in packet.routes:
			var names := PackedStringArray()
			for site in option.route:
				var ratio := " %d∶%d"%site.resonance if site.has("resonance") else ""
				names.append(LABEL[site.id]+ratio)
			var text := "%s  ·  %.2f km/s"%[" → ".join(names),option.estimate_m_s*.001]
			if option.has("fuel_kg"):
				text = "%.2f 天 · %.0f kg    "%[option.days,option.fuel_kg]+text
			else:
				text = "%.1f 天    "%option.days.back()+text
			var button = ui._button(alternatives,text,func(): use_option(option))
			button.clip_text = true
			button.tooltip_text = text
			if not option.events.is_empty():
				var detail := PackedStringArray()
				for j in option.events.size():
					var e: Dictionary = option.events[j]
					detail.append("%s %.2f° / %.2f°"%[LABEL[option.route[j].id],e.turn_deg,e.limit_deg])
				var line = ui._write(alternatives,"所需 / 上限    "+"    ".join(detail),ui.GRAY,13)
				line.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		ui.scroll.call_deferred("ensure_control_visible",alternatives)
		ui._note(("比较了 %d 个候选。点击载入后重新求解并核对实际轨迹。" if jovian() else
				"比较了 %d 个候选。点击载入，实际燃料以完整预览为准。")%packet.considered)
		if packet.get("edges_examined",0)>0:
			ui._note("已检查 %d 条转移弧，保留 %d 种顺序。点选后可编辑，实际耗油以复核为准。"%[
					packet.edges_examined,packet.routes.size()])
		return
	ui.journey.basis = basis
	ui.journey.source_time = epoch
	ui.journey.receive(packet)
