extends Node
## The game layer owns the catalog, menus, ship selection and proposed plans.
## Only a correlated backend reply can supply a confirmable plan.
const Ui = preload("res://styles/widgets.gd")
const Hangar = preload("res://mods/orbit_game/frontend/hangar.gd")
const Editor = preload("res://mods/orbit_game/frontend/editor.gd")
const Overlay = preload("res://mods/orbit_game/frontend/hud.gd")
const Surfaces = preload("res://mods/orbit_game/frontend/surfaces.gd")
const PREVIEW := "orbit_game.comparison"
const GUIDE := "orbit_game.guide"

var api
var menu = Hangar.new()
var editor = Editor.new()
var dock = preload("res://mods/orbit_game/frontend/docking.gd").new()
var arrival_time := 0.
var _cruise := false
var _arrival: Button
var _next_station: Button
var _route: Array=[]
var _cruise_until:=0.
var hud = Overlay.new()
var levels: Array = []
var ships: Array = []
var level := {}
var pilot := ""
var reference := ""
var draft: Array = []
var preview := {}
var preview_mode := ""
var last_error := ""
var tracks := []
var message := ""
var recent: Array[String] = []
var _pending := ""
var _verb := ""
var _awaiting_roster := false
var _edit_version := 0
var _sent_version := 0
var _basis := {}
var _guide_epoch := -INF
var _practice_complete := false
var _guides := true
var _counter := 0
var _preview_expiry := 0
var _column: VBoxContainer
var _notice: Label
var _readout: Label
var _picker: OptionButton
var _origin: OptionButton
var _edit: Button
var _predict: Button
var _timer: Button
var _forward: Button
var _seconds: LineEdit
var _home: Button
var _events: Label
var _reveal: VBoxContainer
var _exit: ConfirmationDialog
var _journal: AcceptDialog
var _history: RichTextLabel
var _history_pilot := ""
var _history_request: Button
var fleet_button: Button
var fleet_confirm: Button
var fleet_step: Button
var fleet_confirmed := false
var fleet_active := {}
var fleet_consumed := 0.
var _fleet: VBoxContainer
var _fleet_result: Label
var _fleet_actual: Label
var _fleet_progress: ProgressBar
var _fleet_slots := PackedInt32Array()
var _fleet_initial := PackedFloat64Array()
var _fleet_estimate := 0.


func mount(host) -> void:
	api = host
	Surfaces.bind(api.viewport_3d)
	var plane := CanvasLayer.new()
	plane.layer = 9
	add_child(plane)
	plane.add_child(menu)
	menu.setup(self)
	hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	api.viewport_3d.add_child(hud)
	hud.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	hud.setup(self)
	hud.hide()
	_build()
	api.snapshot.connect(_sync)
	api.selection_changed.connect(_select)
	api.timing_changed.connect(_timing)
	api.event_received.connect(_event)
	api.reply.connect(_reply)
	api.step_failed.connect(_failed)
	for kind in ["flight","ferry","ferry-twin"]:
		var path := "res://mods/orbit_game/frontend/ships/%s/model.glb"%kind
		if FileAccess.file_exists(path):
			api.viewport_3d.bind_model(kind,path)
			if kind == "flight":
				api.viewport_3d.bind_model("custom",path)
	api.set_panels_visible(false)
	catalog()


func unmount() -> void:
	Surfaces.unbind(api.viewport_3d)
	for kind in ["flight","ferry","ferry-twin","custom"]:
		api.viewport_3d.bind_model(kind,"")
	api.viewport_3d.set_paths(PREVIEW,[])
	api.viewport_3d.set_paths(GUIDE,[])
	hud.queue_free()
	var card := _column.get_parent()
	api.panels.remove_child(card)
	card.queue_free()
	api.set_panels_visible(true)


func _option(parent: Control, changed: Callable) -> OptionButton:
	var opt := OptionButton.new()
	opt.fit_to_longest_item = false
	opt.clip_text = true
	opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	opt.item_selected.connect(changed)
	parent.add_child(opt)
	return opt


func _build() -> void:
	_column = Ui.card(api.panels,"飞行控制",Ui.CYAN,"orbit_game")
	api.panels.move_child(_column.get_parent(),0)
	var top := Ui.row(_column)
	_timer = Ui.button(top,"运行",_toggle,true)
	_seconds = Ui.edit(top,"10","步进时长，单位秒")
	_forward = Ui.button(top,"步进 s",_step)
	var line := Ui.row(_column)
	_picker = _option(line,_choose)
	Ui.button(line,"近看",close_view).size_flags_horizontal = Control.SIZE_SHRINK_END
	var origin := Ui.row(_column)
	Ui.label(origin,"参考",Ui.MUTED,13)
	_origin = _option(origin,_choose_origin)
	Ui.button(origin,"轨道视角",overview).size_flags_horizontal = Control.SIZE_SHRINK_END
	_readout = Ui.label(_column,"",Ui.INK,13)
	_readout.clip_text = true
	_column.add_child(dock)
	dock.setup(self)
	_arrival = Ui.button(_column,"推进至到达时刻",_toggle_cruise,true)
	_arrival.hide()
	_next_station=Ui.button(_column,"推进至下一站",_go_next)
	_next_station.hide()
	_build_fleet()
	var actions := Ui.row(_column)
	_edit = Ui.button(actions,"机动计划",show_editor,true)
	_predict = Ui.button(actions,"预测轨迹",forecast)
	_notice = Ui.note(_column)
	_column.add_child(editor)
	editor.setup(self)
	editor.hide()
	var lower := Ui.row(_column)
	Ui.button(lower,"图层",_toggle_settings)
	Ui.button(lower,"全景",func(): api.viewport_3d.fit_all())
	_home = Ui.button(lower,"主菜单",_ask_leave)
	_reveal = VBoxContainer.new()
	_column.add_child(_reveal)
	_reveal.hide()
	var guide := CheckButton.new()
	guide.text = "显示瞬时轨道参考线"
	guide.button_pressed = true
	guide.toggled.connect(_set_guide)
	_reveal.add_child(guide)
	Ui.label(_reveal,"面板开关只控制显示。",Ui.MUTED,12)
	for id in api.frontend_choices():
		if id == "orbit_game":
			continue
		var choice := CheckBox.new()
		choice.text = id
		choice.toggled.connect(_toggle_panel.bind(choice))
		_reveal.add_child(choice)
	_events = Ui.label(_reveal,"等待飞行事件",Ui.MUTED,12)
	_events.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_exit = ConfirmationDialog.new()
	_exit.title = "结束本次飞行"
	_exit.ok_button_text = "返回主菜单"
	_exit.cancel_button_text = "继续飞行"
	_exit.dialog_text = "返回后将关闭当前世界。需要保留的机动草稿请先保存。"
	_exit.confirmed.connect(return_menu)
	add_child(_exit)
	_journal = AcceptDialog.new()
	_journal.title = "已确认的机动记录"
	_journal.ok_button_text = "返回飞行"
	_history = RichTextLabel.new()
	_history.custom_minimum_size = Vector2(514.,280.)
	_history.selection_enabled = true
	_journal.add_child(_history)
	add_child(_journal)
	_history_request = Ui.button(editor,"查看执行记录与耗油",read_history)


func read_history() -> String:
	if pilot.is_empty() or not api.paused:
		return problem("请暂停后查看飞船的执行记录。")
	_history_pilot = pilot
	return _send("status",_target())


func _show_history(data: Dictionary) -> void:
	var text := "%s     /     修订 %d     /     T + %.3f s\n"%[_history_pilot,int(data.revision),float(api.time_s)]
	text += "已消耗 %.4f kg     /     剩余 %.4f kg\n\n"%[float(data.consumed_kg),float(data.remaining_kg)]
	if data.nodes.is_empty():
		text += "这艘飞船还没有已确认的机动节点。"
	for n in data.nodes:
		var start := float(n.at_s)
		var stop := start+float(n.duration_s)
		var state := "待执行" if start>api.time_s else ("推进中" if stop>api.time_s else "已执行")
		var operation := "瞬时脉冲" if n.kind == "impulse" else "推力 %.3f s"%float(n.duration_s)
		text += "%s    ·    %s    ·    %.3f s    ·    %s\n"%[state,str(n.id),start,operation]
	_history.text = text
	_history.scroll_to_line(0)
	_journal.popup_centered()
	inform("已读取飞船执行记录。")


func _build_fleet() -> void:
	_fleet = VBoxContainer.new()
	_fleet.add_theme_constant_override("separation",7)
	_column.add_child(_fleet)
	_fleet.hide()
	_fleet.add_child(HSeparator.new())
	Ui.label(_fleet,"千船计划   /   编队变轨",Ui.AMBER,16)
	Ui.label(_fleet,"T + 2 至 302 秒   ·   顺轨 12 kN / 艘",Ui.MUTED,13)
	_fleet_actual = Ui.label(_fleet,"",Ui.INK,14)
	_fleet_progress = ProgressBar.new()
	_fleet_progress.show_percentage = false
	_fleet_progress.custom_minimum_size.y = 5.
	_fleet_progress.max_value = 300.
	_fleet_progress.add_theme_stylebox_override("background",Ui.box(Ui.WELL,Ui.WELL,3,0))
	_fleet_progress.add_theme_stylebox_override("fill",Ui.box(Ui.AMBER,Ui.AMBER,3,0))
	_fleet.add_child(_fleet_progress)
	_fleet_result = Ui.note(_fleet)
	fleet_button = Ui.button(_fleet,"预览千船计划",func(): preview_plan("fleet"),true)
	fleet_confirm = Ui.button(_fleet,"确认全队点火",confirm_plan,true)
	fleet_step = Ui.button(_fleet,"步进至 T + 304 s",func(): step_seconds(304.-float(api.time_s)))


func _reset_fleet() -> void:
	_fleet.visible = level.get("level") == "stress-burn"
	fleet_active.clear()
	fleet_consumed = 0.
	fleet_confirmed = false
	_fleet_estimate = 0.
	_fleet_slots = PackedInt32Array()
	_fleet_initial = PackedFloat64Array()
	if not _fleet.visible:
		return
	for b in api.bodies:
		if b.tags.get("dynamic",false):
			_fleet_slots.append(int(b.idx))
			_fleet_initial.append(float(b.tags.dry_kg)+float(b.tags.fuel_kg))


func _fleet_metrics(mass: Array) -> void:
	# Read one row per craft per snapshot. The event handler only updates IDs.
	fleet_consumed = 0.
	for i in _fleet_slots.size():
		fleet_consumed += _fleet_initial[i]-float(mass[_fleet_slots[i]])
	_fleet_actual.text = "推进中  %d / %d 艘\n全队消耗  %.3f kg"%[
			fleet_active.size(),_fleet_slots.size(),fleet_consumed]
	_fleet_progress.value = clampf(float(api.time_s)-2.,0.,300.) if fleet_confirmed else 0.


func _fleet_buttons(busy: bool) -> void:
	var armed := preview_mode=="fleet" and not preview.is_empty()
	var start: bool = api.time_s == 0. and not fleet_confirmed
	fleet_button.visible = start and not armed
	fleet_button.disabled = busy or not api.paused
	fleet_confirm.visible = armed
	fleet_confirm.disabled = busy or not api.paused
	fleet_step.visible = fleet_confirmed and api.time_s < 304.
	fleet_step.disabled = busy or not api.paused
	_fleet_result.visible = true
	_fleet_result.add_theme_color_override("font_color",Ui.CYAN if armed or fleet_confirmed else Ui.MUTED)
	if armed:
		_fleet_result.text = "预计全队消耗  %.3f kg\n确认后将安排全部飞船的持续推力。"%float(preview.total_fuel_kg)
	elif fleet_confirmed:
		_fleet_result.text = "预计全队消耗  %.3f kg"%_fleet_estimate
		if api.time_s >= 304.:
			_fleet_result.text += "\nT + 304 s 核对差值  %.6f kg"%(fleet_consumed-_fleet_estimate)
	else:
		_fleet_result.text = "请在初始暂停帧关闭其他控制器后预览。" if start else "请重新进入任务，在起始帧预览全队计划。"


func _toggle_settings() -> void:
	_reveal.visible = not _reveal.visible
	for child in _reveal.get_children():
		if child is CheckBox:
			child.visible=not dock.visible
			child.set_pressed_no_signal(api.frontend_ids().has(child.text))


func _set_guide(enabled: bool) -> void:
	_guides = enabled
	_guide_epoch = -INF
	_sync()


func _toggle_panel(enabled: bool, choice: CheckBox) -> void:
	var ok: bool = api.enable_frontend(choice.text) if enabled else api.disable_frontend(choice.text)
	if not ok:
		choice.set_pressed_no_signal(not enabled)
		problem("无法切换面板，请检查模块是否可用。")


func _ask_leave() -> void:
	if not api.paused:
		problem("请先暂停，再返回主菜单。")
		return
	_exit.popup_centered()


func _event(event: Dictionary) -> void:
	var kind := str(event.get("kind",""))
	if menu.visible or kind in ["body.created","body.removed"]:
		return
	var ids: Array = event.get("bodies",[])
	if _fleet.visible and event.get("channel",{}).get("source","") == "orbit_game":
		for id in ids:
			if kind == "force.begin":
				fleet_active[id] = true
			elif kind in ["force.end","input.revoked"]:
				fleet_active.erase(id)
	if not ids.has(pilot) and kind != "contact.begin":
		return
	var titles := {"contact.begin":"接触","impulse":"脉冲","force.begin":"施力","force.end":"撤力",
		"input.revoked":"载荷已撤销","torque.begin":"力矩开始","torque.end":"力矩结束"}
	var item := "%.2f s   %s  ·  %s"%[float(event.time_s),str(titles.get(kind,kind))," / ".join(ids)]
	recent.push_front(item)
	if recent.size() > 5:
		recent.pop_back()
	_events.text = "\n".join(recent)
	if kind == "contact.begin":
		inform(item)


func inform(text: String) -> void:
	message = text
	last_error = ""
	_notice.text = text
	_notice.visible = not text.is_empty()
	_notice.add_theme_color_override("font_color",Ui.CYAN)
	hud.queue_redraw()


func problem(text: String) -> String:
	inform(text)
	last_error = text
	_notice.add_theme_color_override("font_color",Ui.ERROR)
	if menu.visible:
		menu.error(text,levels.is_empty())
	return ""


func _failed() -> void:
	problem("仿真已暂停。请检查星历范围、控制输入与物体状态。")


func _send(verb: String, args := {}) -> String:
	if not _pending.is_empty():
		return problem("请等待上一次请求完成。")
	if not api.paused and verb != "catalog":
		return problem("请先暂停仿真。")
	_verb = verb
	_sent_version = _edit_version
	_pending = api.send("app.command",{"verb":verb,"args":args})
	if _pending.is_empty():
		return problem("请求未送达，请检查连接。")
	if verb in ["load","catalog"]:
		menu.set_loading(true)
	else:
		inform("正在计算…" if verb in ["forecast","preview","step"] else "等待后端确认…")
	_refresh()
	return _pending


func catalog() -> String:
	return _send("catalog")


func load_level(id: String, ship: String = "", custom: Dictionary = {}) -> String:
	var args := {"level":id}
	if not ship.is_empty():
		args.pilot_ship = ship
	if not custom.is_empty():
		args.custom_ship = custom.duplicate(true)
	return _send("load",args)


func return_menu() -> String:
	return _send("menu")


func _reply(packet: Dictionary) -> void:
	if _pending.is_empty() or _pending != str(packet.get("request_id","")):
		return
	_pending = ""
	var result: Dictionary = packet.get("result",{}) if packet.get("result") is Dictionary else {}
	if _verb in ["load","catalog"]:
		menu.set_loading(false)
	if packet.get("ok",false) != true or result.has("error"):
		_cruise=false
		if _verb == "commit":
			invalidate()
		var reason := str(result.get("error",packet.get("error","后端未接受此操作。")))
		problem("操作失败  ·  " + reason)
		_refresh()
		return
	match _verb:
		"dock.arm","dock.release":
			dock.receive(result.dock)
			inform("已分离，步进查看相对运动。" if _verb=="dock.release" else "已更新锁定许可。")
		"status":
			_show_history(result)
		"catalog":
			levels = result.get("levels",[])
			ships = result.get("ships",[])
			menu.populate()
		"load":
			level = result
			_cruise=false
			_route.clear()
			arrival_time=0.
			_awaiting_roster = true
			menu.set_loading(true)
		"menu":
			_cruise=false
			arrival_time=0.
			_awaiting_roster = false
			level = {}
			pilot = ""
			reference = ""
			recent.clear()
			_events.text = "等待飞行事件"
			invalidate()
			api.viewport_3d.set_paths(GUIDE,[])
			menu.set_loading(false)
			menu.show()
			hud.hide()
			api.set_panels_visible(false)
		"preview","forecast":
			if _sent_version != _edit_version or not api.paused:
				problem("状态或草稿已变化，请重新计算。")
			else:
				_basis = _stamp()
				if _verb == "preview":
					preview = result.duplicate(true)
					_preview_expiry = Time.get_ticks_msec()+119000
					inform("已复核草稿。确认后才会安排执行。")
				else:
					inform("已收到后端轨迹。")
				_paths(result.get("tracks",[]))
				if _verb=="preview" and preview_mode=="journey":
					_frame_route()
		"commit":
			arrival_time=float(preview.end_s) if preview_mode=="journey" else 0.
			_route=preview.get("encounters",[]).duplicate(true)
			if preview_mode == "fleet":
				fleet_confirmed = true
				_fleet_estimate = float(preview.get("total_fuel_kg",0.))
			invalidate()
			_new_draft()
			if preview_mode == "fleet":
				inform("千船计划已确认。运行或步进以观察全队燃烧。")
			else:
				inform("计划已确认   /   修订 %d   ·   生效 T + %.2f s"%[
						int(result.get("revision",0)),float(result.get("effective_s",api.time_s))])
		"step":
			if result.has("dock"):
				dock.receive(result.dock)
			invalidate()
			inform("步进完成，已回到暂停状态。")
	_refresh()


func _arrive() -> void:
	_awaiting_roster = false
	menu.set_loading(false)
	menu.hide()
	hud.show()
	api.set_panels_visible(true)
	_picker.clear()
	_origin.clear()
	_practice_complete = false
	_reset_fleet()
	dock.visible=level.has("dock")
	_timer.visible=not dock.visible
	_readout.visible=not dock.visible
	_edit.visible=not dock.visible
	_predict.visible=not dock.visible
	_reveal.hide()
	for child in api.panels.get_children():
		if child != _column.get_parent():
			child.visible=not dock.visible
	for body in api.bodies:
		var id := str(body.body_id)
		var title := str(body.id) + ("  ·  "+id if id != body.id else "")
		_picker.add_item(title)
		_picker.set_item_metadata(_picker.item_count-1,id)
		_origin.add_item(title)
		_origin.set_item_metadata(_origin.item_count-1,id)
	pilot = str(level.get("pilot",""))
	if pilot.is_empty() or api.body(pilot).is_empty():
		for body in api.bodies:
			if body.tags.get("dynamic",false):
				pilot = body.body_id
				break
	reference = str(level.get("primary",""))
	if reference.is_empty() or api.body(reference).is_empty():
		reference = str(api.bodies[0].body_id)
	_editor_reset()
	var selected := pilot if not pilot.is_empty() else reference
	api.select(selected)
	_select(selected)
	overview()
	if dock.visible:
		dock.receive(level.dock,true)
		close_view()
		inform("步进观察双船接近，或直接推进到第 12 秒。")
	elif level.get("level") == "tutorial":
		var target := str(level.get("target",""))
		if not api.body(target).is_empty():
			_choose_origin(int(api.body(target).idx))
			_origin.select(int(api.body(target).idx))
			close_view()
		inform("练习  ·  选择近距交会，保持正净距并将相对速率降至 1 mm/s 以内。")
	elif editor.mode.selected==4:
		inform("远航任务   /   打开机动计划，选择目标天体与到达方式。")
	else:
		inform("选择飞船后可预览机动或直接运行。" if not pilot.is_empty() else "此场景仅供观测。")


func _editor_reset() -> void:
	invalidate()
	_new_draft()
	editor.populate()
	editor.hide()
	_edit.text = "机动计划"


func _choose(i: int) -> void:
	api.select(_picker.get_item_metadata(i))


func _choose_origin(i: int) -> void:
	reference = str(_origin.get_item_metadata(i))
	_guide_epoch = -INF
	_sync()


func _select(id: String) -> void:
	if menu.visible or id.is_empty():
		return
	var selected: Dictionary = api.body(id)
	if selected.is_empty():
		return
	_picker.select(int(selected.idx))
	if selected.tags.get("dynamic",false) and pilot != id and not dock.visible:
		pilot = id
		reference = str(selected.tags.get("primary",reference))
		_editor_reset()
		inform("已接管 "+str(selected.id))
	_origin.select(int(api.body(reference).get("idx",-1)))
	_guide_epoch = -INF
	_sync()


func _toggle() -> void:
	api.send("runtime_timing",{"paused":not api.paused})


func _timing() -> void:
	if not api.paused:
		invalidate()
	_refresh()


func _step() -> void:
	if not _seconds.text.is_valid_float():
		problem("请输入步进时长。")
		return
	step_seconds(_seconds.text.to_float())


func _toggle_cruise() -> void:
	_cruise=not _cruise
	if _cruise:
		_cruise_until=arrival_time
	else:
		inform("当前步进结束后将停下。")
	_refresh()


func _go_next() -> void:
	for station in _route:
		if station.time_s>api.time_s:
			_cruise_until=float(station.time_s)
			_cruise=true
			_refresh()
			return


func _at_station() -> void:
	for station in _route:
		if absf(float(station.time_s)-float(api.time_s))<1.e-5:
			reference=station.id
			_origin.select(int(api.body(reference).idx))
			var radius:=float(api.body(reference).r)
			var altitude:=relative(pilot,reference).length()-radius
			var v=api.viewport_3d
			v.anchor=reference
			v.distance=(radius+altitude)*4.6
			v.goal=v.distance
			v.pan=Vector3.ZERO
			v.destination=Vector3.ZERO
			v.dirty=true
			inform("已到达 %s   /   高度 %.3f km"%[reference,altitude/1000.])
			return


func _frame_route() -> void:
	var span:=0.
	for row in tracks:
		if row.kind!="draft":
			continue
		for p in row.points_m:
			span=maxf(span,Vector3(p[0],p[1],p[2]).length())
	if span>0. and is_finite(span):
		overview()
		var view=api.viewport_3d
		view.distance=span*4.5
		view.goal=view.distance
		view.dirty=true


func step_seconds(seconds: float) -> String:
	if dock.visible and seconds>60.:
		return problem("双船练习每次最多推进 60 秒。")
	if not is_finite(seconds) or seconds <= 0. or seconds > 86400.:
		return problem("步进时长必须在 0 到 86,400 秒之间。")
	return _send("step",{"duration_s":seconds})


func next_id() -> String:
	_counter += 1
	return "M%04d"%_counter


func _new_draft() -> void:
	draft = [{"id":next_id(),"kind":"impulse","frame":"inertial","at_s":0.,"duration_s":0.,"vector":[.1,0.,0.]}]
	editor.render_nodes(0)


func show_editor() -> void:
	editor.visible = not editor.visible
	_edit.text = "收起计划" if editor.visible else "机动计划"
	if editor.visible and not api.paused:
		problem("暂停后可编辑并预览。")
	_refresh()


func _stamp() -> Dictionary:
	return {"pilot":pilot,"generation":api.body(pilot).get("generation",-1),"t":api.time_s,
			"revision":api.header.get("context_revision",-1),"origin":api.header.get("origin_revision",-1)}


func invalidate() -> void:
	_edit_version += 1
	_basis = {}
	preview = {}
	tracks = []
	api.viewport_3d.set_paths(PREVIEW,[])
	inform("")
	_refresh()


func _process(_delta: float) -> void:
	if _cruise and api.idle() and _pending.is_empty():
		var remaining:=_cruise_until-float(api.time_s)
		if remaining<=0. or not api.paused or menu.visible:
			_cruise=false
			if remaining<=0. and not menu.visible:
				_at_station()
			_refresh()
		elif step_seconds(minf(remaining,86400.)).is_empty():
			_cruise=false
	if not preview.is_empty() and _pending.is_empty() and Time.get_ticks_msec() >= _preview_expiry:
		invalidate()
		problem("预览已过期，请重新计算。")


func max_horizon() -> float:
	var limit := 120. if api.bodies.size() > 512 else (7200. if api.bodies.size() > 32 else 43200.)
	for id in ["attitude","sunlight","propulsion"]:
		var status: Array = api.status(id)
		if not status.is_empty() and status[0] == 1:
			limit = minf(60.,limit)
	var coverage := float(level.get("coverage_s",0.))
	return minf(limit,maxf(0.,coverage-float(api.time_s))) if coverage > 0 else limit


func _target() -> Dictionary:
	return {"body_id":pilot,"generation":int(api.body(pilot).generation)}


func preview_plan(mode: String = "manual", altitude_m: float = -1.) -> String:
	if not _pending.is_empty() or not api.ready_state or not api.paused or api.body(pilot).is_empty():
		return problem("请等待当前操作结束，并在暂停时选择飞船。")
	invalidate()
	if mode == "fleet":
		if not _fleet.visible or api.time_s != 0. or fleet_confirmed:
			return problem("千船计划需要尚未点火的任务初始帧。")
		if editor.visible:
			show_editor()
		preview_mode = mode
		var fleet := _target()
		fleet.mode = mode
		fleet.effective_s = 2.
		fleet.horizon_s = 304.
		return _send("preview",fleet)
	var delay := 0.05 if mode == "rendezvous" else float(editor.delay.text.to_float())
	if not is_finite(delay) or delay < .05 or (mode != "rendezvous" and not editor.delay.text.is_valid_float()):
		return problem("生效延迟不得小于 0.05 秒。")
	var args := _target()
	preview_mode = mode
	args.mode = mode
	args.effective_s = float(api.time_s)+delay
	match mode:
		"journey":
			var mission: Dictionary=editor.journey.arguments()
			if mission.is_empty():
				return ""
			args.merge(mission)
		"manual","fit":
			if not editor.flush():
				return ""
			var horizon := float(editor.horizon.text.to_float())
			var max_s := max_horizon()
			if not editor.horizon.text.is_valid_float() or not is_finite(horizon) or horizon <= 0. or horizon > max_s:
				return problem("预测跨度须为正，当前最多 %.2f 秒。"%max_s)
			var rating := float(api.body(pilot).tags.get("thrust_n",0.))
			var ordered := draft.duplicate()
			ordered.sort_custom(func(a,b):
				return a.at_s < b.at_s if a.at_s != b.at_s else a.duration_s < b.duration_s)
			var previous_end := -1.
			var last_impulse := -1.
			for node in ordered:
				if mode == "fit" and (node.kind != "impulse" or draft.size() > 8):
					return problem("推力拟合仅支持 1 至 8 个脉冲节点。")
				var magnitude := sqrt(pow(float(node.vector[0]),2.) + pow(float(node.vector[1]),2.) + pow(float(node.vector[2]),2.))
				if node.kind == "burn" and (magnitude <= 0. or magnitude > rating):
					return problem("节点 %s 的推力须大于零且不超过 %.2f N。"%[node.id,rating])
				if mode == "fit" and magnitude <= 0.:
					return problem("节点 %s 的速度增量为零，无法拟合。"%node.id)
				if node.at_s < previous_end or (node.kind == "impulse" and node.at_s == last_impulse):
					return problem("节点 %s 与前一节点重叠，请修改偏移时间。"%node.id)
				previous_end = float(node.at_s) + float(node.duration_s)
				if node.kind == "impulse":
					last_impulse = node.at_s
				if delay+float(node.at_s)+float(node.duration_s) > horizon:
					return problem("预测跨度至少需要 %.3f 秒才能覆盖节点 %s。"%[delay+previous_end,node.id])
			args.nodes = draft.duplicate(true)
			args.horizon_s = horizon
		"circularize":
			if not is_finite(altitude_m) or altitude_m <= 0.:
				return problem("圆轨道目标高度须为正。")
			args.altitude_m = altitude_m
		"rendezvous":
			if editor.target.selected < 0:
				return problem("没有可用的交会目标。")
			var reach := Ui.values([editor.clearance,editor.flight_time])
			if reach.is_empty() or reach[0] <= 0. or reach[1] < 1. or reach[1] > 600.:
				return problem("净距必须为正，交会时长为 1 至 600 秒。")
			args.target_id = editor.target.get_item_metadata(editor.target.selected)
			args.clearance_m = reach[0]
			args.flight_s = reach[1]
		"abort":
			pass
		_:
			return problem("未知规划方式。")
	return _send("preview",args)


func confirm_plan() -> String:
	if not _pending.is_empty():
		return ""
	if preview.is_empty() or not preview.has("token") or _stamp() != _basis or not api.paused:
		invalidate()
		return problem("预览与当前状态不匹配。")
	return _send("commit",{"token":preview.token,"confirmed":true})


func forecast() -> String:
	if not _pending.is_empty() or api.body(pilot).is_empty():
		return ""
	invalidate()
	var args := _target()
	var horizon := float(editor.horizon.text.to_float())
	args.horizon_s = minf(max_horizon(),horizon if is_finite(horizon) and horizon > 0. else 300.)
	return _send("forecast",args)


func _paths(rows: Array) -> void:
	tracks = rows
	var curves := []
	for path in rows:
		var points := PackedVector3Array()
		for xyz in path.points_m:
			points.append(Vector3(xyz[0],xyz[1],xyz[2]))
		var color := Ui.AMBER if path.kind == "draft" else (Ui.BLUE if path.kind == "ideal" else Ui.CYAN)
		curves.append({"origin":path.origin,"points_m":points,"color":color})
	api.viewport_3d.set_paths(PREVIEW,curves)
	hud.compare(rows)
	hud.queue_redraw()


func _draft_location(slot: int) -> String:
	if slot == 0:
		return "user://orbit_test_draft_%s.json"%OS.get_process_id()
	return "user://orbit_game_draft_%d.json"%slot


func save_slot(slot: int) -> bool:
	if slot < 0 or slot > 3 or not editor.flush():
		return false
	var out := FileAccess.open(_draft_location(slot),FileAccess.WRITE)
	if out == null:
		problem("无法写入本地草稿。")
		return false
	var payload := {"schema":"orbit_game.nodes.v1","nodes":draft,"delay_s":editor.delay.text,
			"horizon_s":editor.horizon.text}
	out.store_string(JSON.stringify(payload,"",true,true))
	out.flush()
	var ok := out.get_error() == OK
	out.close()
	if not ok:
		problem("草稿写入失败。")
		return false
	inform("草稿 %d 已保存。"%slot)
	return true


func _valid_nodes(value) -> bool:
	if not value is Array or value.is_empty() or value.size() > 128:
		return false
	var ids := {}
	for n in value:
		if not n is Dictionary or not n.get("id") is String or n.id.is_empty() or ids.has(n.id):
			return false
		ids[n.id] = true
		if not n.get("kind") in ["impulse","burn"] or not n.get("frame","inertial") in ["inertial","RTN","VNB"]:
			return false
		if not n.get("vector") is Array or n.vector.size() != 3:
			return false
		for x in n.vector+[n.get("at_s"),n.get("duration_s")]:
			if not (x is float or x is int) or not is_finite(x):
				return false
		if n.at_s < 0. or n.duration_s < 0. or (n.kind == "burn") != (n.duration_s > 0.):
			return false
	return true


func load_slot(slot: int) -> bool:
	if slot < 0 or slot > 3:
		return false
	var file := FileAccess.open(_draft_location(slot),FileAccess.READ)
	if file == null or file.get_length() > 1048576:
		problem("没有可读取的本地草稿。")
		return false
	var data = JSON.parse_string(file.get_as_text())
	file.close()
	if not data is Dictionary or data.get("schema") != "orbit_game.nodes.v1" or not _valid_nodes(data.get("nodes")):
		problem("草稿内容无效。")
		return false
	invalidate()
	draft = data.nodes.duplicate(true)
	editor.delay.text = str(data.get("delay_s","1"))
	editor.horizon.text = str(data.get("horizon_s","300"))
	editor.mode.select(0)
	editor._mode(0)
	editor.render_nodes(0)
	inform("已载入草稿 %d。需重新预览并确认。"%slot)
	return true


func _refresh() -> void:
	if not is_instance_valid(_history_request):
		return
	var busy := not _pending.is_empty() or not bool(api.ready_state)
	_timer.text = "运行" if api.paused else "暂停"
	_timer.disabled = busy or dock.visible or _cruise
	dock.refresh(busy)
	_arrival.visible=_cruise or arrival_time>api.time_s
	_arrival.disabled=not _cruise and (busy or not api.paused)
	_arrival.text="停止连续步进" if _cruise else "推进至到达时刻"
	_next_station.visible=not _cruise and _route.size()>1 and float(_route[-2].time_s)>api.time_s
	_next_station.disabled=busy or not api.paused
	_forward.disabled = busy or not api.paused or _cruise
	_picker.disabled = busy
	_origin.disabled = busy
	_home.disabled = busy
	_edit.disabled = busy or pilot.is_empty() or dock.visible
	_history_request.disabled = busy or pilot.is_empty() or not api.paused
	_predict.disabled = busy or not api.paused or pilot.is_empty()
	if _fleet.visible:
		_fleet_buttons(busy)
	editor.refresh({} if preview_mode == "fleet" else preview,busy or _cruise)
	hud.queue_redraw()


func _sync() -> void:
	if not api.ready_state or api.rows.size() != api.bodies.size()*6:
		return
	if _awaiting_roster and not api.bodies.is_empty():
		_arrive()
		return
	if menu.visible or level.is_empty():
		return
	if dock.visible:
		if api.selected.is_empty():
			api.select(pilot)
		if api.selected==pilot and api.viewport_3d.anchor==pilot:
			var mid:=relative(str(level.target),pilot)*.5
			api.viewport_3d.pan=mid
			api.viewport_3d.destination=mid
		_refresh()
		return
	if not _basis.is_empty() and _stamp() != _basis:
		var armed := not preview.is_empty()
		invalidate()
		if armed:
			problem("时间或物理输入已变化，请重新预览。")
	var body: Dictionary = api.body(pilot)
	var mass: Array = api.header.get("mass_kg",[])
	if _fleet.visible and mass.size() == api.bodies.size():
		_fleet_metrics(mass)
	if not body.is_empty() and int(body.idx) < mass.size():
		var total := float(mass[body.idx])
		var dry := float(body.tags.get("dry_kg",0.))
		var fuel := maxf(0.,total-dry)
		var dv := 0.
		if dry > 0. and total > dry:
			dv = float(body.tags.get("isp_s",0.))*9.80665*log(total/dry)
		_readout.text = "驾驶  %s    /    %.1f kg 余量\n可用 Δv  %.2f m/s"%[pilot,fuel,dv]
	else:
		_readout.text = "尚未接管飞船"
	if float(api.time_s)-_guide_epoch >= 2.:
		_guide_epoch = api.time_s
		hud.guides()
	if not _practice_complete and level.get("level") == "tutorial" and api.time_s > 0.:
		var key := str(level.get("target",""))
		var other: Dictionary = api.body(key)
		if pilot == level.get("pilot") and not other.is_empty() and not body.is_empty():
			var gap := relative(pilot,key).length()-float(body.r)-float(other.r)
			if gap > 0. and gap <= 5.01 and relative(pilot,key,true).length() < .001:
				_practice_complete = true
				inform("练习完成   /   相对速率低于 1 mm/s，净距 %.3f m。"%gap)
	_refresh()


func relative(a: String, b: String, velocity := false) -> Vector3:
	var x: Dictionary = api.body(a)
	var y: Dictionary = api.body(b)
	if x.is_empty() or y.is_empty():
		return Vector3.ZERO
	var offset := 3 if velocity else 0
	var i := int(x.idx)*6+offset
	var j := int(y.idx)*6+offset
	var r: PackedFloat64Array = api.rows
	if maxi(i,j)+2 >= r.size():
		return Vector3.ZERO
	return Vector3(r[i]-r[j],r[i+1]-r[j+1],r[i+2]-r[j+2])


func overview() -> void:
	if not api.ready_state or level.is_empty():
		return
	var origin: String = api.body(pilot).get("tags",{}).get("primary",level.get("primary",""))
	if origin.is_empty() or api.body(origin).is_empty():
		api.viewport_3d.fit_all()
		return
	var reach := maxf(float(api.body(origin).r),relative(pilot,origin).length())
	if not is_finite(reach) or reach <= 0.:
		api.viewport_3d.fit_all()
		return
	# A system-wide fit can span several AU. Scale to local orbital motion
	# and look along the orbit normal so foreground bodies remain pickable.
	var v = api.viewport_3d
	v.anchor = origin
	v.distance = reach*4.8
	v.goal = v.distance
	v.destination = Vector3.ZERO
	v.pan = Vector3.ZERO
	var normal := relative(pilot,origin).cross(relative(pilot,origin,true)).normalized()
	if normal.is_finite() and normal.length_squared() > .8:
		if normal.z < 0.:
			normal *= -1.
		v.pitch = clampf(asin(clampf(normal.z,-1.,1.)),-1.54,1.54)
		v.yaw = atan2(normal.x,-normal.y)
	v.dirty = true


func close_view() -> void:
	# Follow the current center of mass. Use a close, balanced two-object
	# framing only when the nearby target is within an observable distance.
	var selected := str(api.selected)
	var b: Dictionary = api.body(selected)
	if b.is_empty():
		return
	if not b.tags.get("dynamic",false):
		api.viewport_3d.focus(selected)
		return
	var v = api.viewport_3d
	v.anchor = selected
	v.pan = Vector3.ZERO
	var radius := maxf(.5,float(b.r))
	var span := 7.*radius
	var target := str(level.get("target",""))
	if selected == pilot and target != selected and not api.body(target).is_empty():
		var offset := relative(target,selected)
		if offset.length() > 0. and offset.length() < 30.*radius:
			v.pan = offset*.5
			span = (offset.length()*.5 + maxf(radius,float(api.body(target).r)))*5.
			v.yaw = atan2(offset.y,offset.x)
			v.pitch = .39
	v.destination = v.pan
	v.distance = span
	v.goal = span
	v.dirty = true


func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo or menu.visible:
		return
	if get_viewport().gui_get_focus_owner() is LineEdit:
		return
	match event.keycode:
		KEY_SPACE:
			if not _timer.disabled:
				_toggle()
		KEY_F:
			api.viewport_3d.focus(api.selected)
		KEY_HOME:
			overview()
		KEY_M:
			if not _edit.disabled:
				show_editor()
		_:
			return
	get_viewport().set_input_as_handled()
