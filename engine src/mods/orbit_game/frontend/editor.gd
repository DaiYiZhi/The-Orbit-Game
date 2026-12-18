extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
const Ui = preload("res://styles/widgets.gd")

var game
var handles = preload("res://mods/orbit_game/frontend/classic/node_handles.gd").new()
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
var time_unit:OptionButton
var primary_menu:OptionButton
var span_caption:Label
var burn_caption:Label
var _day_units:=false
var end_thrust:LineEdit
var ramp_row:HBoxContainer
var target: OptionButton
var meeting_info:Label
var scan:=CheckButton.new()
var match_speed:=CheckButton.new()
var powered_meeting:=CheckButton.new()
var speed_fields: Array
var earliest_time: LineEdit
var wait_time:LineEdit
var meet_units:=OptionButton.new()
var _meeting_scale:=1.
const Search=preload("res://mods/orbit_game/frontend/search_options.gd")
var search=Search.new()
var alternatives:OptionButton
var search_progress:Label
var plot_button:Button
var automatic:Button
var stop_search:Button
var limits=preload("res://mods/orbit_game/frontend/plan_limits.gd").new()
var circular_limits=preload("res://mods/orbit_game/frontend/plan_limits.gd").new()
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
	mode = _option(self,["手动节点","转移至圆轨道","轨道与近距交会","终止已确认计划","远航与引力借力"],_mode)
	primary_menu=_option(self,[],_primary_selected)
	primary_menu.tooltip_text="为本船的新机动指定主星。已确认的输入保留原参考体，地图原点独立。"
	var title_index:=get_child_count()
	var times := Ui.fields(self,"生效延迟 s   /   预测跨度 s",[1,300],["相对当前仿真时间，至少 0.05 秒","从当前时刻起算"])
	span_caption=get_child(title_index) as Label
	delay = times[0]
	horizon = times[1]
	horizon.text_changed.connect(func(_value): default_span=false)
	manual = _group()
	var unit_row:=Ui.row(manual)
	Ui.label(unit_row,"节点和跨度单位",Ui.MUTED,13)
	time_unit=_option(unit_row,["秒","天"],_change_unit)
	Ui.button(unit_row,"覆盖全计划",_cover_all)
	var line := Ui.row(manual)
	nodes = _option(line,[],_choose)
	Ui.button(line,"＋",_add).size_flags_horizontal = Control.SIZE_SHRINK_END
	remove = Ui.button(line,"−",_remove)
	remove.size_flags_horizontal = Control.SIZE_SHRINK_END
	var type_line := Ui.row(manual)
	kind = _option(type_line,["瞬时脉冲","持续推力"],_kind)
	frame = _option(type_line,["惯性系","RTN","VNB","船体系"],_kind)
	var time_index:=manual.get_child_count()
	var clocks := Ui.fields(manual,"相对生效偏移 s   /   持续时间 s",[0,2],["节点相对生效时刻的偏移","持续推力时长"])
	burn_caption=manual.get_child(time_index) as Label
	at = clocks[0]
	duration = clocks[1]
	units = Ui.label(manual,"",Ui.MUTED,13)
	var components := Ui.row(manual,5)
	for axis in ["X","Y","Z"]:
		vector.append(Ui.edit(components,"0",axis))
	manual.add_child(handles)
	handles.setup(self)
	ramp_row=Ui.row(manual)
	Ui.label(ramp_row,"末推力 N",Ui.MUTED,13)
	end_thrust=Ui.edit(ramp_row,"","留空恒推，填写后线性调节")
	end_thrust.text_changed.connect(_discard)
	var storage := Ui.row(manual,5)
	save_slot = _option(storage,["草稿 1","草稿 2","草稿 3"])
	Ui.button(storage,"保存",func(): game.save_slot(save_slot.selected+1)).size_flags_horizontal = Control.SIZE_SHRINK_END
	Ui.button(storage,"读取",func(): game.load_slot(save_slot.selected+1)).size_flags_horizontal = Control.SIZE_SHRINK_END
	fit = Ui.button(manual,"拟合推力   ·   脉冲转持续点火",func(): game.preview_plan("fit"))
	transfer = _group()
	altitude = Ui.fields(transfer,"目标圆轨道高度  ·  km",[800],["高度，单位 km"])[0]
	transfer.add_child(circular_limits)
	circular_limits.setup(game)
	circular_limits.objective.get_parent().hide()
	Ui.label(transfer,"以当前主星为中心，估算两次变轨所需的速度增量。",Ui.MUTED,13).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	meeting = _group()
	target = _option(meeting,[],_meeting_target)
	target.auto_translate_mode=Node.AUTO_TRANSLATE_MODE_DISABLED
	meeting_info=Ui.label(meeting,"",Ui.CYAN,13)
	meeting_info.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	var unit_choice:=Ui.row(meeting)
	Ui.label(unit_choice,"交会时间单位",Ui.MUTED,13)
	for text in ["秒","小时","天"]:
		meet_units.add_item(text)
	meet_units.item_selected.connect(_meeting_unit)
	unit_choice.add_child(meet_units)
	var meet_params := Ui.fields(meeting,"目标净距 m   /   飞行时间上限",[.5,20],["两船碰撞球表面净距","关闭扫描时为固定在途时间"])
	clearance = meet_params[0]
	flight_time = meet_params[1]
	var range_row:=Ui.row(meeting)
	scan.text="扫描窗口   最短在途"
	range_row.add_child(scan)
	earliest_time=Ui.edit(range_row,"1","最短在途时间")
	wait_time=Ui.fields(meeting,"最迟出发   /   相对最早时刻的等待量",[""],["留空按窗口自动选择，填 0 固定出发"])[0]
	wait_time.placeholder_text="自动"
	wait_time.text_changed.connect(_discard)
	earliest_time.text_changed.connect(_discard)
	scan.toggled.connect(_meeting_options)
	match_speed.text="匹配末速"
	match_speed.button_pressed=true
	meeting.add_child(match_speed)
	speed_fields=Ui.fields(meeting,"末端相对速度 XYZ   /   m/s",[0,0,0],["惯性系 X","惯性系 Y","惯性系 Z"])
	for field in speed_fields:
		field.text_changed.connect(_discard)
	match_speed.toggled.connect(_meeting_options)
	powered_meeting.text="按额定推力交会"
	powered_meeting.tooltip_text="将出发和制动分别改成有限时长燃烧，再修正推力方向和时长。"
	powered_meeting.toggled.connect(_discard)
	meeting.add_child(powered_meeting)
	meeting.add_child(limits)
	limits.setup(game)
	var window_buttons:=Ui.row(meeting)
	plot_button=Ui.button(window_buttons,"交会牛排图",func():game.scan_meeting())
	automatic=Ui.button(window_buttons,"自动选窗",func():game.auto_meeting(),true)
	plot_button.tooltip_text="查看出发与到达时刻的 Δv 等值图，点选格点复核。"
	automatic.tooltip_text="按优先目标扫描窗口并复核轨迹，仍需确认才会执行。"
	meeting.add_child(search)
	search.setup(game,true)
	add_child(journey)
	journey.setup(game)
	search_progress=Ui.label(self,"",Ui.AMBER,13)
	search_progress.tooltip_text="尝试计入已启动的航线。同一条航线反复修正和复核时，计数会保持不变。"
	search_progress.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	search_progress.hide()
	stop_search=Ui.button(self,"停止搜索并保留已复核方案",game.stop_search)
	stop_search.hide()
	alternatives=_option(self,[],game.select_candidate)
	alternatives.hide()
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


func _primary_selected(index:int) -> void:
	var id:String=primary_menu.get_item_metadata(index)
	if id!=game.ui.model.primary(game.pilot):
		game.choose_primary(id)


func refresh_primaries() -> void:
	primary_menu.clear()
	target.clear()
	var choice := -1
	var primary:String=game.api.body(game.pilot).get("tags",{}).get("primary","")
	var nearest:=INF
	var preferred:String=game.ui.model.partner
	for b in game.api.bodies:
		if not b.tags.get("dynamic",false) and b.m>0.:
			primary_menu.add_item(Catalog.t("机动主星　")+game.ui.model.label(b.body_id))
			primary_menu.set_item_metadata(primary_menu.item_count-1,b.body_id)
			if b.body_id==primary:
				primary_menu.select(primary_menu.item_count-1)
		if game.pilot=="" or b.body_id == game.pilot or not b.tags.get("dynamic",false) or b.tags.get("primary","")!=primary:
			continue
		target.add_item(str(b.id)+"  ·  "+str(b.body_id))
		target.set_item_metadata(target.item_count-1,str(b.body_id))
		var distance:float=game.relative(game.pilot,b.body_id).length()
		if b.body_id==preferred or distance<nearest:
			choice = target.item_count-1
			nearest=-1. if b.body_id==preferred else distance
	mode.set_item_disabled(2,target.item_count==0)
	mode.get_popup().set_item_tooltip(2,Catalog.t("需要同一主星下的另一艘飞船。单船远航请用飞掠或捕获。") if target.item_count==0 else Catalog.t("按目标净距与末速求解"))
	if target.item_count > 0:
		target.select(maxi(0,choice))
	primary_menu.visible=primary_menu.item_count>1 and game.level.get("planning",{}).get("select_primary",false)
	if mode.selected==2 and target.item_count==0:
		mode.select(0)
		_mode(0)


func populate() -> void:
	_day_units=false
	time_unit.select(0)
	_update_units()
	journey.populate()
	mode.get_popup().set_item_tooltip(4,"用当前驾驶船和所载星历规划飞掠、捕获、借力或火炬航线。")
	refresh_primaries()
	altitude.text = str(game.level.altitude_km)
	clearance.text = ".5"
	flight_time.text="20"
	earliest_time.text="1"
	wait_time.clear()
	_meeting_scale=1.
	meet_units.select(0)
	search.restore({})
	scan.set_pressed_no_signal(false)
	match_speed.set_pressed_no_signal(true)
	powered_meeting.set_pressed_no_signal(false)
	for field in speed_fields:
		field.text="0"
	limits.restore({})
	circular_limits.restore({})
	_meeting_options()
	horizon.text = str(int(minf(300.,game.max_horizon())))
	default_span=true
	delay.text = "1"
	mode.select(4 if journey.has_preset else 0)
	_mode(mode.selected)
	render_nodes(0)


func _discard(_value = null) -> void:
	if not edit_lock:
		game.invalidate()


func _meeting_options(_value=null) -> void:
	earliest_time.editable=scan.button_pressed
	wait_time.editable=scan.button_pressed
	limits.objective.disabled=false
	for field in speed_fields:
		field.editable=match_speed.button_pressed
	_discard()


func _meeting_unit(index:int) -> void:
	var factor:float=[1.,3600.,86400.][index]
	for field in [flight_time,earliest_time,wait_time]:
		if field.text.is_valid_float():
			field.text=String.num(field.text.to_float()*_meeting_scale/factor,15)
	_meeting_scale=factor
	_discard()


func _meeting_target(i:int) -> void:
	if i<0:
		return
	game.ui.action("target",str(target.get_item_metadata(i)))
	_discard()


func _meeting_readout() -> void:
	if target.selected<0 or game.pilot=="":
		meeting_info.text="请先在名册接管飞船，并选择同一主星下的另一艘飞船。"
		return
	var id:String=target.get_item_metadata(target.selected)
	var ship:Dictionary=game.api.body(game.pilot)
	var other:Dictionary=game.api.body(id)
	if ship.is_empty() or other.is_empty():
		return
	var r:Vector3=game.relative(game.pilot,id)
	var v:Vector3=game.relative(game.pilot,id,true)
	var available:=maxf(0.,game.max_horizon()-delay.text.to_float())
	meeting_info.text=Catalog.t("当前净距 %s  ·  相对速度 %.4f m/s\n闭合 %+.3f mm/s  ·  %s")%[
		game.ui.distance_text(r.length()-float(ship.r)-float(other.r)),v.length(),-1000.*v.dot(r.normalized()),
		Catalog.t("可用 %.2f s")%available if is_finite(available) else Catalog.t("不限时")]
	limits.refresh()


func _mode(i: int) -> void:
	if i!=0 and _day_units:
		_change_unit(0)
	manual.visible = i == 0
	transfer.visible = i == 1
	meeting.visible = i == 2
	journey.visible = i == 4
	delay.editable = true
	if i == 2:
		delay.text = "0.05"
		if target.selected>=0:
			_meeting_target(target.selected)
		_meeting_readout()
	if i==4:
		journey.describe()
		journey.limits.refresh()
	_mode_labels(i)
	_discard()


func _kind(_i: int) -> void:
	var burn := kind.selected == 1
	handles.visible=not burn
	ramp_row.visible=burn
	duration.editable = burn
	frame.disabled = not burn
	if not burn:
		frame.select(0)
	_axis_label(burn)
	_discard()


func _mode_labels(i: int) -> void:
	span_caption.text=Catalog.t("最早出发延迟 s   ·   相对当前时刻") if i in [2,4] else Catalog.t("生效延迟 s   /   预测跨度 ")+(Catalog.t("天") if _day_units else "s")
	horizon.visible=i not in [2,4]
	horizon.editable = i == 0
	submit.text = [Catalog.t("预览计划"),Catalog.t("规划并预览"),Catalog.t("规划并预览"),Catalog.t("预览终止"),Catalog.t("搜索并复核")][i]


func _axis_label(burn: bool) -> void:
	var axes: String = ["X / Y / Z","R / T / N","V / N / B",Catalog.t("船体 X / Y / Z  ·  −Z 向前")][frame.selected]
	units.text = (Catalog.t("推力  N   ·   ") if burn else "Δv  m/s   ·   ")+axes


func localize() -> void:
	# A language change is a view update, never an edit or a new proposal.
	_update_units()
	_mode_labels(mode.selected)
	_axis_label(kind.selected==1)
	for i in primary_menu.item_count:
		primary_menu.set_item_text(i,Catalog.t("机动主星　")+game.ui.model.label(primary_menu.get_item_metadata(i)))
	for i in mini(nodes.item_count,game.draft.size()):
		update_node_caption(i)
	handles.localize()
	search.localize()
	search.caption()
	journey.localize()


func time_scale() -> float:
	return 86400. if _day_units else 1.


func set_horizon_seconds(seconds:float) -> void:
	horizon.text=String.num(seconds/time_scale(),14)
	default_span=false


func _update_units() -> void:
	var suffix:=Catalog.t("天") if _day_units else "s"
	span_caption.text=Catalog.t("生效延迟 s   /   预测跨度 ")+suffix
	burn_caption.text=Catalog.t("相对生效偏移 ")+suffix+Catalog.t("   /   持续时间 ")+suffix


func _change_unit(i:int) -> void:
	var before:=time_scale()
	_day_units=i==1
	time_unit.select(i)
	for field in [horizon,at,duration]:
		if field.text.is_valid_float():
			field.text=String.num(field.text.to_float()*before/time_scale(),14)
	_update_units()
	default_span=false
	_discard()


func _cover_all() -> void:
	if not flush() or not delay.text.is_valid_float():
		return
	var seconds:=0.
	for n in game.draft:
		seconds=maxf(seconds,n.at_s+n.duration_s)
	seconds+=delay.text.to_float()
	if seconds>game.manual_horizon():
		game.problem(Catalog.t("计划结束超过本关可用的模拟时间。"))
		return
	horizon.text=String.num(minf(ceilf(seconds+1.),game.manual_horizon())/time_scale(),14)
	default_span=false
	_discard()


func update_node_caption(index: int) -> void:
	var node: Dictionary = game.draft[index]
	nodes.set_item_text(index,str(node.id)+(Catalog.t("   +%.5f 天")%(float(node.at_s)/86400.) if _day_units else "   +%.3f s"%float(node.at_s)))


func render_nodes(index: int) -> void:
	handles.reset()
	edit_lock = true
	nodes.clear()
	for k in game.draft.size():
		nodes.add_item("")
		update_node_caption(k)
	if not game.draft.is_empty():
		index = clampi(index,0,game.draft.size()-1)
		nodes.select(index)
		var entry: Dictionary = game.draft[index]
		kind.select(1 if entry.kind == "burn" else 0)
		frame.select(maxi(0,["inertial","RTN","VNB","body"].find(entry.get("frame","inertial"))))
		at.text = String.num(float(entry.at_s)/time_scale(),14)
		duration.text = String.num(float(entry.duration_s)/time_scale(),14) if kind.selected == 1 else "2"
		end_thrust.text=String.num(float(entry.end_thrust_n),14) if entry.has("end_thrust_n") else ""
		for j in 3:
			vector[j].text = String.num(float(entry.vector[j]),14)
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
		game.problem(Catalog.t("请检查节点偏移与三个矢量分量。"))
		return false
	if burn and (not duration.text.is_valid_float() or duration.text.to_float() <= 0. or not is_finite(duration.text.to_float())):
		game.problem(Catalog.t("持续推力需要正的持续时间。"))
		return false
	var node:={"id":game.draft[i].id,"kind":"burn" if burn else "impulse",
		"at_s":at.text.to_float()*time_scale(),"duration_s":duration.text.to_float()*time_scale() if burn else 0.,
		"frame":["inertial","RTN","VNB","body"][frame.selected],"vector":values}
	if burn and not end_thrust.text.strip_edges().is_empty():
		var final:=Ui.values([end_thrust])
		if final.is_empty() or final[0]<0.:
			game.problem(Catalog.t("末推力须为非负数，留空使用恒定推力。"))
			return false
		node.end_thrust_n=final[0]
	game.draft[i]=node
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
		game.problem(Catalog.t("最多编辑 128 个节点。"))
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
		game.problem(Catalog.t("目标高度必须大于零。"))
		return
	game.preview_plan(type,altitude.text.to_float()*1000. if type == "circularize" else -1.)


func _adopt() -> void:
	var nodes_in: Array = game.preview.get("nodes",[])
	if nodes_in.is_empty():
		return
	var horizon_s := float(game.preview.end_s)-float(game.api.time_s)
	game.draft = nodes_in.duplicate(true)
	set_horizon_seconds(minf(game.manual_horizon(),ceilf(horizon_s+1.)))
	mode.select(0)
	_mode(0)
	render_nodes(0)
	if horizon_s>=86400. and not _day_units:
		_change_unit(1)
	game.inform(Catalog.t("已复制为可编辑草稿，请重新预览。"))


func refresh(review: Dictionary, busy: bool) -> void:
	var armed := not review.is_empty()
	primary_menu.disabled=busy or not game.api.paused or game.pilot.is_empty()
	var grouped:bool=mode.selected==4 and journey.formation.button_pressed
	if mode.selected==4:
		submit.text=Catalog.t("复核选中飞船") if grouped else Catalog.t("搜索并复核")
	stop_search.text=Catalog.t("取消编队搜索") if grouped else Catalog.t("停止搜索并保留已复核方案")
	stop_search.visible=game.searching
	stop_search.disabled=game.stopping
	search_progress.visible=game.searching or not game.choices.is_empty()
	search_progress.text=game.search_text
	alternatives.visible=not game.searching and game.choices.size()>1
	alternatives.disabled=busy or not game.api.paused
	confirm.visible = armed
	confirm.disabled = busy or not game.api.paused
	plot_button.disabled=busy or not game.api.paused or target.selected<0 or game.pilot.is_empty()
	automatic.disabled=plot_button.disabled
	plot_button.text=Catalog.t("返回牛排图") if not game.window_id.is_empty() else Catalog.t("交会牛排图")
	submit.disabled = busy or not game.api.paused or (not grouped and game.pilot.is_empty()) or game.at_limit() or (meeting.visible and target.selected<0)
	if visible and meeting.visible:
		_meeting_readout()
	if visible and transfer.visible:
		circular_limits.refresh()
	if visible and journey.visible:
		journey.describe()
		journey.limits.refresh()
		if grouped:
			journey.limits.remaining.text=Catalog.t("每艘船按自己的载荷、比冲与余油独立核算。")
		submit.disabled=submit.disabled or journey.unavailable_reason()!=""
	fit.disabled = submit.disabled or kind.selected == 1 or game.draft.size() > 8
	result.visible = armed or not game.last_error.is_empty() or game._verb=="preview" and not game._pending.is_empty() and not game.searching
	if not armed and result.visible:
		result.text=game.last_error if not game.last_error.is_empty() else Catalog.t("正在筛选并复核候选轨迹…")
		result.add_theme_color_override("font_color",Ui.AMBER)
	adopt.visible = armed and (mode.selected in [1,2] or game.preview_mode == "fit" or review.get("torch",false)) and not review.get("nodes",[]).is_empty()
	if armed:
		var summary := Catalog.t("%d 个节点   /   Δv %.3f m/s\n结束质量 %.3f kg   /   T + %.1f s")%[
				review.get("nodes",[]).size(),float(review.delta_v_m_s),float(review.mass_after_kg),float(review.end_s)]
		if game.preview_mode in ["journey","rendezvous"]:
			match review.get("contact_mode","all"):
				"surfaces": summary+=Catalog.t("\n只避天体 · 未检查沿途船间碰撞")
				"off": summary+=Catalog.t("\n规划避碰已关闭 · 未检查沿途碰撞")
				"all": summary+=Catalog.t("\n已检查本船与天体及其他船的接触")
		if game.preview_mode in ["rendezvous","fit","circularize"]:
			var titles := {"rendezvous":Catalog.t("交会目标"),"fit":Catalog.t("理想脉冲"),"circularize":Catalog.t("目标圆轨道")}
			summary += Catalog.t("\n对比%s  ·  位置偏差 / 相对速率\n%.4f m   /   %.4f mm/s")%[
					titles[game.preview_mode],float(review.get("miss_m",0.)),1000.*float(review.get("relative_speed_m_s",0.))]
			if game.preview_mode == "circularize":
				summary += Catalog.t("\n复核高度  %.3f km")%(float(review.get("altitude_m",0.))/1000.)
				summary += Catalog.t("\n预计用油 %.3f kg   ·   余油 %.3f kg")%[review.fuel_kg,review.remaining_kg]
		if game.preview_mode=="journey":
			if int(review.get("omitted_ships",0))>0:
				summary+=Catalog.t("\n本船单独复核，实飞仍推进全部飞船。")
			summary += "\n"+journey.summary(review)
		if review.get("method","")!="":
			summary+="\n"+Search.describe(review)
		if game.preview_mode=="rendezvous":
			var departure:float=float(review.effective_s)+float(review.nodes[0].at_s)
			if powered_meeting.button_pressed:
				summary+=Catalog.t("\n有限推力   ·   %d 段燃烧")%review.nodes.size()
			if departure>float(review.effective_s):
				summary+=Catalog.t("\n从 T + %.3f s 起替换本船原计划，等待至点火。")%float(review.effective_s)
			summary+=Catalog.t("\n出发 T + %.3f s\n净距 %.4f m  ·  在途 %.3f s")%[departure,review.clearance_m,review.end_s-departure]
			if match_speed.button_pressed:
				summary+=Catalog.t("\n末速误差 %.4f mm/s")%(review.velocity_error_m_s*1000.)
			summary+=limits.report(review)
		result.text = summary
		result.add_theme_color_override("font_color",Ui.CYAN)
