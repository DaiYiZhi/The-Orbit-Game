extends VBoxContainer
const Ui = preload("res://styles/widgets.gd")

var game
var mode: OptionButton
var delay: LineEdit
var horizon: LineEdit
var default_span := true
var manual: VBoxContainer
var transfer: VBoxContainer
var meeting: VBoxContainer
var nodes: OptionButton
var kind: OptionButton
var frame: OptionButton
var at: LineEdit
var duration: LineEdit
var vector := []
var units: Label
var remove: Button
var altitude: LineEdit
var clearance: LineEdit
var flight_time: LineEdit
var target: OptionButton
var save_slot: OptionButton
var submit: Button
var fit: Button
var confirm: Button
var result: Label
var adopt: Button
var edit_lock := false
var journey = preload("res://mods/orbit_game/frontend/journey.gd").new()


func _option(parent: Control, options: Array, choose: Callable = Callable()) -> OptionButton:
	var picker := OptionButton.new()
	picker.clip_text = true
	picker.fit_to_longest_item = false
	picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for text in options:
		picker.add_item(text)
	if choose.is_valid():
		picker.item_selected.connect(choose)
	parent.add_child(picker)
	return picker


func _group() -> VBoxContainer:
	var area := VBoxContainer.new()
	area.add_theme_constant_override("separation",7)
	add_child(area)
	return area


func setup(root) -> void:
	game = root
	add_theme_constant_override("separation",8)
	mode = _option(self,["手动节点","转移至圆轨道","近距交会","终止已确认计划","远航与引力借力"],_mode)
	var times := Ui.fields(self,"生效延迟 s   /   预测跨度 s",[1,300],["相对当前仿真时间，至少 0.05 秒","从当前时刻起算"])
	delay = times[0]
	horizon = times[1]
	horizon.text_changed.connect(func(_value): default_span=false)
	manual = _group()
	var line := Ui.row(manual)
	nodes = _option(line,[],_choose)
	Ui.button(line,"＋",_add).size_flags_horizontal = Control.SIZE_SHRINK_END
	remove = Ui.button(line,"−",_remove)
	remove.size_flags_horizontal = Control.SIZE_SHRINK_END
	var type_line := Ui.row(manual)
	kind = _option(type_line,["瞬时脉冲","持续推力"],_kind)
	frame = _option(type_line,["惯性系","RTN","VNB","船体系"],_kind)
	var clocks := Ui.fields(manual,"相对生效偏移 s   /   持续时间 s",[0,2],["节点相对生效时刻的偏移","持续推力时长"])
	at = clocks[0]
	duration = clocks[1]
	units = Ui.label(manual,"",Ui.MUTED,13)
	var components := Ui.row(manual,5)
	for axis in ["X","Y","Z"]:
		vector.append(Ui.edit(components,"0",axis))
	var storage := Ui.row(manual,5)
	save_slot = _option(storage,["草稿 1","草稿 2","草稿 3"])
	Ui.button(storage,"保存",func(): game.save_slot(save_slot.selected+1)).size_flags_horizontal = Control.SIZE_SHRINK_END
	Ui.button(storage,"读取",func(): game.load_slot(save_slot.selected+1)).size_flags_horizontal = Control.SIZE_SHRINK_END
	fit = Ui.button(manual,"拟合推力   ·   脉冲转持续点火",func(): game.preview_plan("fit"))
	transfer = _group()
	altitude = Ui.fields(transfer,"目标圆轨道高度  ·  km",[800],["高度，单位 km"])[0]
	Ui.label(transfer,"以当前主星为中心，估算两次变轨所需的速度增量。",Ui.MUTED,13).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	meeting = _group()
	target = _option(meeting,[],_discard)
	var meet_params := Ui.fields(meeting,"目标净距 m   /   飞行时间 s",[5,20],["表面之间的距离","1 至 600 秒"])
	clearance = meet_params[0]
	flight_time = meet_params[1]
	add_child(journey)
	journey.setup(game)
	var line2 := Ui.row(self)
	submit = Ui.button(line2,"预览计划",_preview,true)
	confirm = Ui.button(line2,"确认执行",func(): game.confirm_plan(),true)
	confirm.visible = false
	result = Ui.note(self)
	adopt = Ui.button(self,"复制到手动节点",_adopt)
	adopt.visible = false
	for field in vector+[at,duration,delay,horizon,altitude,clearance,flight_time]:
		field.text_changed.connect(_discard)
	_mode(0)


func populate() -> void:
	var long_rail := float(game.level.get("coverage_s",0.))>86400. and int(game.level.get("count",0))==1
	mode.set_item_disabled(4,not long_rail)
	if long_rail:
		journey.populate()
	target.clear()
	var choice := -1
	for b in game.api.bodies:
		if b.body_id == game.pilot or not b.tags.get("dynamic",false):
			continue
		target.add_item(str(b.id)+"  ·  "+str(b.body_id))
		target.set_item_metadata(target.item_count-1,str(b.body_id))
		if b.body_id == game.level.get("target",""):
			choice = target.item_count-1
	if target.item_count > 0:
		target.select(maxi(0,choice))
	var body: Dictionary = game.api.body(game.pilot)
	var primary: String = body.get("tags",{}).get("primary","")
	altitude.text = "200" if primary == "moon" else ("300" if game.level.get("level") == "solar" and game.pilot == "SC-01" else "800")
	clearance.text = ".5"
	horizon.text = str(int(minf(300.,game.max_horizon())))
	default_span=true
	delay.text = "1"
	mode.select(4 if long_rail else 0)
	_mode(mode.selected)
	render_nodes(0)


func _discard(_value = null) -> void:
	if not edit_lock:
		game.invalidate()


func _mode(i: int) -> void:
	manual.visible = i == 0
	transfer.visible = i == 1
	meeting.visible = i == 2
	journey.visible = i == 4
	delay.editable = i != 2
	if i == 2:
		delay.text = "0.05"
	horizon.editable = i == 0
	submit.text = ["预览计划","规划并预览","规划并预览","预览终止","搜索并复核"][i]
	_discard()


func _kind(_i: int) -> void:
	var burn := kind.selected == 1
	duration.editable = burn
	frame.disabled = not burn
	if not burn:
		frame.select(0)
	var axes: String = ["X / Y / Z","R / T / N","V / N / B","船体 X / Y / Z  ·  −Z 向前"][frame.selected]
	units.text = ("推力  N   ·   " if burn else "Δv  m/s   ·   ")+axes
	_discard()


func render_nodes(index: int) -> void:
	edit_lock = true
	nodes.clear()
	for node in game.draft:
		nodes.add_item(str(node.id)+"   +%.3f s"%float(node.at_s))
	if not game.draft.is_empty():
		index = clampi(index,0,game.draft.size()-1)
		nodes.select(index)
		var entry: Dictionary = game.draft[index]
		kind.select(1 if entry.kind == "burn" else 0)
		frame.select(maxi(0,["inertial","RTN","VNB","body"].find(entry.get("frame","inertial"))))
		at.text = str(entry.at_s)
		duration.text = str(entry.duration_s) if kind.selected == 1 else "2"
		for j in 3:
			vector[j].text = str(entry.vector[j])
		_kind(kind.selected)
	remove.disabled = game.draft.size() < 2
	edit_lock = false
	set_meta("editing",index)


func flush() -> bool:
	if game.draft.is_empty():
		return false
	var i := int(get_meta("editing",0))
	if i < 0 or i >= game.draft.size():
		return false
	var values := Ui.values(vector)
	var burn := kind.selected == 1
	if values.is_empty() or not at.text.is_valid_float() or at.text.to_float() < 0. or not is_finite(at.text.to_float()):
		game.problem("请检查节点偏移与三个矢量分量。")
		return false
	if burn and (not duration.text.is_valid_float() or duration.text.to_float() <= 0. or not is_finite(duration.text.to_float())):
		game.problem("持续推力需要正的持续时间。")
		return false
	game.draft[i] = {"id":game.draft[i].id,"kind":"burn" if burn else "impulse",
		"at_s":at.text.to_float(),"duration_s":duration.text.to_float() if burn else 0.,
		"frame":["inertial","RTN","VNB","body"][frame.selected],"vector":values}
	return true


func _choose(i: int) -> void:
	if not flush():
		nodes.select(int(get_meta("editing",0)))
		return
	render_nodes(i)


func _add() -> void:
	if not flush():
		return
	if game.draft.size() >= 128:
		game.problem("最多编辑 128 个节点。")
		return
	var next := 0.
	var used := {}
	for n in game.draft:
		next = maxf(next,float(n.at_s)+float(n.duration_s)+1.)
		used[n.id] = true
	var unique: String = game.next_id()
	while used.has(unique):
		unique = game.next_id()
	game.draft.append({"id":unique,"kind":"impulse","at_s":next,"duration_s":0.,
		"frame":"inertial","vector":[0.,.1,0.]})
	game.invalidate()
	render_nodes(game.draft.size()-1)


func _remove() -> void:
	if game.draft.size() > 1:
		var i := nodes.selected
		game.draft.remove_at(i)
		game.invalidate()
		render_nodes(i-1)


func _preview() -> void:
	var type: String = ["manual","circularize","rendezvous","abort","journey"][mode.selected]
	if type == "circularize" and (not altitude.text.is_valid_float() or altitude.text.to_float() <= 0.):
		game.problem("目标高度必须大于零。")
		return
	game.preview_plan(type,altitude.text.to_float()*1000. if type == "circularize" else -1.)


func _adopt() -> void:
	var nodes_in: Array = game.preview.get("nodes",[])
	if nodes_in.is_empty():
		return
	var horizon_s := float(game.preview.end_s)-float(game.api.time_s)
	game.draft = nodes_in.duplicate(true)
	horizon.text = str(minf(game.max_horizon(),ceilf(horizon_s+1.)))
	default_span=false
	mode.select(0)
	_mode(0)
	render_nodes(0)
	game.inform("已复制为可编辑草稿，请重新预览。")


func refresh(review: Dictionary, busy: bool) -> void:
	var armed := not review.is_empty()
	confirm.visible = armed
	confirm.disabled = busy or not game.api.paused
	submit.disabled = busy or not game.api.paused or game.pilot.is_empty()
	fit.disabled = submit.disabled or kind.selected == 1 or game.draft.size() > 8
	result.visible = armed
	adopt.visible = armed and (mode.selected in [1,2] or game.preview_mode == "fit") and not review.get("nodes",[]).is_empty()
	if armed:
		var summary := "%d 个节点   /   Δv %.3f m/s\n结束质量 %.3f kg   /   T + %.1f s"%[
				review.get("nodes",[]).size(),float(review.delta_v_m_s),float(review.mass_after_kg),float(review.end_s)]
		if game.preview_mode in ["rendezvous","fit","circularize"]:
			var titles := {"rendezvous":"交会目标","fit":"理想脉冲","circularize":"目标圆轨道"}
			summary += "\n对比%s  ·  末端偏差\n%.4f m   /   %.4f mm/s"%[
					titles[game.preview_mode],float(review.get("miss_m",0.)),1000.*float(review.get("relative_speed_m_s",0.))]
			if game.preview_mode == "circularize":
				summary += "\n复核高度  %.3f km"%(float(review.get("altitude_m",0.))/1000.)
		if game.preview_mode=="journey":
			summary += "\n"+journey.summary(review)
		result.text = summary
		result.add_theme_color_override("font_color",Ui.CYAN)
