extends Node
## Session and plan commands share the Viewer's connection with all other Mods.
const Ui = preload("res://styles/widgets.gd")
const Editor = preload("res://mods/orbit_game/frontend/editor.gd")
var api
var ui = preload("res://mods/orbit_game/frontend/classic/flight.gd").new()
var menu = ui.menu
var settings = preload("res://mods/orbit_game/frontend/level_settings.gd").new()
var _finish_step:=false
var _fleet_label:Label
var last_ship := ""
var _viewport_mode: ProcessMode
var _viewport_visible: bool
var _title: String
var editor = Editor.new()
var dock = preload("res://mods/orbit_game/frontend/docking.gd").new()
var arrival_time := 0.
var _cruise := false
var _arrival: Button
var _next_station: Button
var _route: Array=[]
var _cruise_until:=0.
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
var _practice_complete := false
var _counter := 0
var _preview_expiry := 0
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
	api=host
	_viewport_mode=api.viewport_3d.process_mode
	_viewport_visible=api.viewport_3d.visible
	_title=get_window().title
	api.viewport_3d.hide()
	api.viewport_3d.process_mode=Node.PROCESS_MODE_DISABLED
	api.set_panels_visible(false)
	var plane:=CanvasLayer.new()
	plane.layer=9
	add_child(plane)
	ui.game=self
	plane.add_child(ui)
	ui.add_child(settings)
	settings.setup(self)
	ui.plan.add_child(editor)
	editor.setup(self)
	editor.hide()
	_arrival=ui.button(ui.nav.get_child(0),"推进至到达时刻",_toggle_cruise,true)
	_arrival.hide()
	_next_station=ui.button(ui.nav.get_child(0),"推进至下一站",_go_next)
	_next_station.hide()
	_build_fleet()
	_journal = AcceptDialog.new()
	_journal.title = "已确认的机动记录"
	_journal.ok_button_text = "返回飞行"
	_history = RichTextLabel.new()
	_history.custom_minimum_size = Vector2(514.,280.)
	_history.selection_enabled = true
	_journal.add_child(_history)
	add_child(_journal)
	_history_request = Ui.button(editor,"查看执行记录与耗油",read_history)
	api.snapshot.connect(_sync)
	api.timing_changed.connect(_timing)
	api.event_received.connect(_event)
	api.reply.connect(_reply)
	api.step_failed.connect(_failed)
	catalog()


func unmount() -> void:
	get_window().size_changed.disconnect(ui.resize_canvas)
	ui.restore_panels()
	get_window().title=_title
	get_window().content_scale_size=ui._prior_size
	api.viewport_3d.process_mode=_viewport_mode
	api.viewport_3d.visible=_viewport_visible
	api.set_panels_visible(true)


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
	ui.tools.add_child(_fleet)
	_fleet.hide()
	ui.section_title(_fleet,"编队变轨","fleet")

	_fleet_label=Ui.label(_fleet,"",Ui.MUTED,13)
	_fleet_actual = Ui.label(_fleet,"",Ui.INK,14)
	_fleet_progress = ProgressBar.new()
	_fleet_progress.show_percentage = false
	_fleet_progress.custom_minimum_size.y = 5.
	_fleet_progress.add_theme_stylebox_override("background",Ui.box(Ui.WELL,Ui.WELL,3,0))
	_fleet_progress.add_theme_stylebox_override("fill",Ui.box(Ui.AMBER,Ui.AMBER,3,0))
	_fleet.add_child(_fleet_progress)
	_fleet_result = Ui.note(_fleet)
	fleet_button = Ui.button(_fleet,"预览编队计划",func(): preview_plan("fleet"),true)
	fleet_confirm = Ui.button(_fleet,"确认全队点火",confirm_plan,true)
	fleet_step = Ui.button(_fleet,"步进至结束",func(): step_seconds(level.benchmark.stop_s-float(api.time_s)))


func _reset_fleet() -> void:
	_fleet.visible = level.has("benchmark")
	fleet_active.clear()
	fleet_consumed = 0.
	fleet_confirmed = false
	_fleet_estimate = 0.
	_fleet_slots = PackedInt32Array()
	_fleet_initial = PackedFloat64Array()
	if not _fleet.visible:
		return
	var f:Dictionary=level.benchmark
	_fleet_progress.max_value=f.duration_s
	_fleet_label.text="T + %s 至 %s 秒   ·   顺轨 %s kN / 艘"%[f.at_s,f.at_s+f.duration_s,f.thrust_n/1000.]
	fleet_step.text="步进至 T + %s s"%f.stop_s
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
	_fleet_progress.value = clampf(float(api.time_s)-level.benchmark.at_s,0.,_fleet_progress.max_value) if fleet_confirmed else 0.


func _fleet_buttons(busy: bool) -> void:
	var armed := preview_mode=="fleet" and not preview.is_empty()
	var start: bool = api.time_s == 0. and not fleet_confirmed
	fleet_button.visible = start and not armed
	fleet_button.disabled = busy or not api.paused
	fleet_confirm.visible = armed
	fleet_confirm.disabled = busy or not api.paused
	fleet_step.visible = fleet_confirmed and api.time_s < level.benchmark.stop_s
	fleet_step.disabled = busy or not api.paused
	_fleet_result.visible = true
	_fleet_result.add_theme_color_override("font_color",Ui.CYAN if armed or fleet_confirmed else Ui.MUTED)
	if armed:
		_fleet_result.text = "预计全队消耗  %.3f kg\n确认后将安排全部飞船的持续推力。"%float(preview.total_fuel_kg)
	elif fleet_confirmed:
		_fleet_result.text = "预计全队消耗  %.3f kg"%_fleet_estimate
		if api.time_s >= level.benchmark.stop_s:
			_fleet_result.text += "\nT + %s s 核对差值  %.6f kg"%[level.benchmark.stop_s,fleet_consumed-_fleet_estimate]
	else:
		_fleet_result.text = "请在初始暂停帧关闭其他控制器后预览。" if start else "请重新进入任务，在起始帧预览全队计划。"


func _event(event: Dictionary) -> void:
	var kind := str(event.get("kind",""))
	if menu.visible or kind in ["body.created","body.removed"]:
		return
	var ids: Array = event.get("bodies",[])
	if not _fleet_slots.is_empty() and event.get("channel",{}).get("source","") == "orbit_game":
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
	if recent.size() > 64:
		recent.pop_back()

	if kind == "contact.begin":
		inform(item)


func inform(text: String) -> void:
	message = text
	last_error = ""
	ui.notify(text)


func problem(text: String) -> String:
	inform(text)
	last_error = text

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
	return _send("catalog",settings.options)


func load_level(id: String, ship: String = "") -> String:
	var args := {"level":id}
	args.merge(settings.options)
	if not ship.is_empty():
		args.pilot_ship = ship
	var key:=_send("load",args)
	if not key.is_empty():
		last_ship=ship
	return key


func return_menu() -> String:
	return _send("menu")


func _reply(packet: Dictionary) -> void:
	ui.model.reply(packet)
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
			_finish_step=false
			level = result
			_cruise=false
			_route.clear()
			arrival_time=0.
			_awaiting_roster = true
			menu.set_loading(true)
		"menu":
			_finish_step=false
			_fleet.hide()
			dock.hide()
			_cruise=false
			arrival_time=0.
			_awaiting_roster = false
			level = {}
			pilot = ""
			reference = ""
			recent.clear()
			ui.close_session()
			_fleet_slots.clear()
			invalidate()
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
				tracks=result.get("tracks",[])
				ui.model.bind_prediction(result)
				ui.setup_prediction()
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
				inform("编队计划已确认。运行或步进以观察全队燃烧。")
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
	_awaiting_roster=false
	menu.set_loading(false)
	recent.clear()
	_practice_complete=false
	ui.arrive()
	_refresh()
	if level.get("hint","")!="":
		inform(level.hint)


func _editor_reset() -> void:
	invalidate()
	_new_draft()
	editor.populate()
	editor.hide()


func _toggle() -> void:
	if api.paused and (at_limit() or _finish_step):
		return
	if api.paused and end_time()>0. and end_time()-api.time_s<=.05:
		step_seconds(end_time()-api.time_s)
		return
	api.send("runtime_timing",{"paused":not api.paused})


func _timing() -> void:
	if not api.paused:
		invalidate()
	_refresh()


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
			ui.action("reference",station.id)
			var r:=relative(pilot,reference).length()
			ui.field.fly(r*4.6,reference)
			inform("已到达 %s   /   高度 %.3f km"%[reference,(r-float(api.body(reference).r))/1000.])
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
		ui.field.fly(span*2.5,reference)


func end_time() -> float:
	var duration:=float(level.get("duration_s",0.))
	return duration if duration>0. else float(level.get("coverage_s",0.))


func at_limit() -> bool:
	return end_time()>0. and api.time_s>=end_time()


func step_seconds(seconds: float) -> String:
	if at_limit():
		return problem("已到达本关模拟时长。")
	if end_time()>0. and is_finite(seconds):
		seconds=minf(seconds,end_time()-api.time_s)
	if dock.visible and seconds>level.contact_pair.step_limit_s:
		return problem("本关每次最多推进 %s 秒。"%level.contact_pair.step_limit_s)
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
	ui.set_layer("plan",not editor.visible)
	_refresh()


func _stamp() -> Dictionary:
	return {"pilot":pilot,"generation":api.body(pilot).get("generation",-1),"t":api.time_s,
			"revision":api.header.get("context_revision",-1),"origin":api.header.get("origin_revision",-1)}


func invalidate() -> void:
	_edit_version += 1
	_basis = {}
	preview = {}
	tracks = []
	if ui.feed.ready and not ui.model.times.is_empty():
		ui.model.clear_prediction()
		ui.setup_prediction()
	inform("")
	_refresh()


func _process(_delta: float) -> void:
	if _finish_step and api.paused and api.idle() and _pending.is_empty():
		_finish_step=false
		if not at_limit() and not menu.visible:
			step_seconds(end_time()-api.time_s)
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
	if api.header.get("controllers_active",false):
		limit=minf(60.,limit)
	for id in ["attitude","sunlight","propulsion"]:
		var status: Array = api.status(id)
		if not status.is_empty() and status[0] == 1:
			limit = minf(60.,limit)
	var coverage := end_time()
	return minf(limit,maxf(0.,coverage-float(api.time_s))) if coverage > 0 else limit


func _target() -> Dictionary:
	var watch: Array=[]
	var m=ui.model
	for id in [m.partner,m.reference,m.selected]+m.review.watched.keys():
		if id!=pilot and m.is_ship(id) and not watch.has(id):
			watch.append(id)
		if watch.size()==16:
			break
	return {"body_id":pilot,"generation":int(api.body(pilot).generation),"watch":watch}


func preview_plan(mode: String = "manual", altitude_m: float = -1.) -> String:
	if not _pending.is_empty() or not api.ready_state or not api.paused or api.body(pilot).is_empty():
		return problem("请等待当前操作结束，并在暂停时选择飞船。")
	invalidate()
	if mode == "fleet":
		if not _fleet.visible or api.time_s != 0. or fleet_confirmed:
			return problem("编队计划需要尚未点火的任务初始帧。")
		if editor.visible:
			show_editor()
		preview_mode = mode
		var fleet := _target()
		fleet.mode = mode
		fleet.effective_s = level.benchmark.at_s
		fleet.horizon_s = level.benchmark.stop_s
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
	if not api.paused or dock.visible or not _pending.is_empty() or api.body(pilot).is_empty():
		return ""
	invalidate()
	var args := _target()
	var horizon := float(editor.horizon.text.to_float())
	args.horizon_s = minf(max_horizon(),horizon if is_finite(horizon) and horizon > 0. else 300.)
	return _send("forecast",args)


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
		if not n.get("kind") in ["impulse","burn"] or not n.get("frame","inertial") in ["inertial","RTN","VNB","body"]:
			return false
		if n.kind=="impulse" and n.get("frame","inertial")!="inertial":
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
	editor.default_span=false
	editor.mode.select(0)
	editor._mode(0)
	editor.render_nodes(0)
	inform("已载入草稿 %d。需重新预览并确认。"%slot)
	return true


func _refresh() -> void:
	if not is_instance_valid(_history_request):
		return
	var busy := not _pending.is_empty() or not bool(api.ready_state)
	dock.refresh(busy)
	_arrival.visible=_cruise or arrival_time>api.time_s
	_arrival.disabled=not _cruise and (busy or not api.paused)
	_arrival.text="停止连续步进" if _cruise else "推进至到达时刻"
	_next_station.visible=not _cruise and _route.size()>1 and float(_route[-2].time_s)>api.time_s
	_next_station.disabled=busy or not api.paused
	_history_request.disabled = busy or pilot.is_empty() or not api.paused
	if _fleet.visible and level.has("benchmark"):
		_fleet_buttons(busy)
	editor.refresh({} if preview_mode == "fleet" else preview,busy or _cruise)
	ui.update_values()


func _sync() -> void:
	if not api.ready_state or api.rows.size() != api.bodies.size()*6:
		return
	if _awaiting_roster and not api.bodies.is_empty():
		_arrive()
		return
	if menu.visible or level.is_empty():
		return
	if not api.paused and not _finish_step and level.get("duration_s",0.)>0. and end_time()-api.time_s<=.050000001:
		_finish_step=not api.send("runtime_timing",{"paused":true}).is_empty()
	if at_limit():
		_cruise=false
		inform("已到达本关模拟时长。")
	ui.model.sync()
	# Keep the default preview usable when a controller on any ship starts.
	if editor.default_span and not editor.horizon.has_focus():
		var default_seconds:="60" if api.header.get("controllers_active",false) else "300"
		if editor.horizon.text in ["60","300"] and editor.horizon.text!=default_seconds:
			editor.horizon.text=default_seconds
	if not _basis.is_empty() and _stamp() != _basis:
		var armed := not preview.is_empty()
		invalidate()
		if armed:
			problem("时间或物理输入已变化，请重新预览。")
	var body: Dictionary = api.body(pilot)
	var mass: Array = api.header.get("mass_kg",[])
	if not _fleet_slots.is_empty() and mass.size() == api.bodies.size():
		_fleet_metrics(mass)
	if not _practice_complete and level.has("rendezvous") and api.time_s > 0.:
		var key := str(level.get("target",""))
		var other: Dictionary = api.body(key)
		if pilot == level.get("pilot") and not other.is_empty() and not body.is_empty():
			var gap := relative(pilot,key).length()-float(body.r)-float(other.r)
			if gap > 0. and gap <= level.rendezvous.max_gap_m and relative(pilot,key,true).length() < level.rendezvous.max_speed_m_s:
				_practice_complete = true
				inform("交会完成   /   相对速率低于 %s mm/s，净距 %.3f m。"%[level.rendezvous.max_speed_m_s*1000.,gap])
	_refresh()
	ui.field.refresh()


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
	ui.field.frame_orbit(pilot)
	ui.field.span=ui.field.goal
	ui.field.refresh()


func close_view() -> void:
	ui.field.focus_on(pilot)
	ui.field.span=ui.field.goal
	ui.field.refresh()
