extends Node
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Session and plan commands share the Viewer's connection with all other Mods.
const Ui = preload("res://styles/widgets.gd")
const Editor = preload("res://mods/orbit_game/frontend/editor.gd")
var api
var ui = preload("res://mods/orbit_game/frontend/classic/flight.gd").new()
var menu = ui.menu
var settings = preload("res://mods/orbit_game/frontend/level_settings.gd").new()
var forecast_seconds:=0.
var _dock_until:=0.
enum ForecastScope { CHECKED, ALL, SKY, SELECTED, COMPARISON, ROUTE }
var forecast_intervals:=0
var sky_paths=preload("res://mods/orbit_game/frontend/classic/sky_paths.gd").new()
var _clock_request:=""
var actual_rate:=0.
var _rate_epoch:=0.
var _rate_started:=0
var _forecast_cancel:=false
var _forecast_data:={}
const ForecastBlock=preload("res://mods/orbit_game/frontend/classic/forecast_block.gd")
var _block_reader:ForecastBlock
var _block_reply:Dictionary={}
var searching:=false
var stopping:=false
var search_text:=""
var window_plot=preload("res://mods/orbit_game/frontend/meeting_window.gd").new()
var window_id:=""
var choices:Array=[]
var _search_id:=""
var _search_next:=0
var _stop_sent:=false
const Search=preload("res://mods/orbit_game/frontend/search_options.gd")
var _fleet_label:Label
var last_ship := ""
var _viewport_mode: ProcessMode
var _viewport_visible: bool
var _title: String
var editor = Editor.new()
var formation=preload("res://mods/orbit_game/frontend/formation_review.gd").new()
var _formation_selection:=-1
var dock = preload("res://mods/orbit_game/frontend/docking.gd").new()
var arrival_time := 0.
var _cruise := false
var _arrival: Button
var _next_station: Button
var _route: Array=[]
var _cruise_until:=0.
var _power_stops:Array=[]
var _long_manual:=false
var _arrivals:Dictionary={}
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
var recent: Array[Array] = []
var _pending := ""
var _verb := ""
var _awaiting_roster := false
var _edit_version := 0
var _sent_version := 0
const PlanReceipts=preload("res://mods/orbit_game/frontend/plan_receipts.gd")
var _plans=PlanReceipts.new()
var _basis := {}
var _practice_complete := false
var _counter := 0
var _preview_expiry := 0
var _journal: AcceptDialog
var _history: RichTextLabel
var _history_pilot := ""
var _history_request: Button
var _plot_plan:Button
var _plan_end:=0.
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
	add_to_group("orbit_game_session")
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
	sky_paths.setup(self)
	ui.plan.add_child(editor)
	editor.setup(self)
	editor.hide()
	ui.add_child(formation)
	formation.setup(self)
	ui.add_child(window_plot)
	window_plot.setup(self)
	_arrival=ui.button(ui.nav.get_child(0),"推进至到达时刻",_toggle_cruise,true)
	_arrival.hide()
	_next_station=ui.button(ui.nav.get_child(0),"推进至下一站",_go_next)
	_next_station.hide()
	_build_fleet()
	_journal = AcceptDialog.new()
	_journal.title = "未来机动路线与执行记录"
	_journal.ok_button_text = "返回飞行"
	_plot_plan=_journal.add_button("显示未来路线",true,"plot")
	_journal.custom_action.connect(_show_plan)
	_history = RichTextLabel.new()
	_history.custom_minimum_size = Vector2(514.,280.)
	_history.selection_enabled = true
	_journal.add_child(_history)
	add_child(_journal)
	_history_request = Ui.button(editor,"查看执行记录与耗油",read_history)
	api.locale.changed.connect(_language_changed)
	api.snapshot.connect(_sync)
	api.timing_changed.connect(_timing)
	api.event_received.connect(_event)
	api.reply.connect(_reply)
	api.step_failed.connect(_failed)
	catalog()


func _language_changed(_locale: String) -> void:
	menu.localize()
	if ui.feed.ready and not level.is_empty():
		ui.localize()
		editor.localize()
		_refresh()


func unmount() -> void:
	remove_from_group("orbit_game_session")
	ui.addon.close()
	if _block_reader:
		_block_reader.finish()
	get_window().size_changed.disconnect(ui.resize_canvas)
	ui.restore_panels()
	get_window().title=_title
	get_window().content_scale_size=ui._prior_size
	api.viewport_3d.process_mode=_viewport_mode
	api.viewport_3d.visible=_viewport_visible
	api.set_panels_visible(true)


func read_history() -> String:
	if pilot.is_empty() or not api.paused:
		return problem(Catalog.t("请暂停后查看飞船的执行记录。"))
	_history_pilot = pilot
	return _send("status",_target())


func choose_primary(id:String) -> void:
	if not pilot.is_empty() and api.paused and _pending.is_empty():
		invalidate()
		var request:=_target()
		request.primary_id=id
		if _send("maneuver.primary",request)!="":
			return
	editor.refresh_primaries()


func set_orbit_only(enabled:bool) -> String:
	if not level.get("supports_orbit_only",false) or not api.paused or _cruise or _pending!="":
		return problem(Catalog.t("请在自由飞行关卡暂停后切换碰撞模式。"))
	if level.get("orbit_only",false)==enabled:
		return ""
	return _send("orbit_only",{"enabled":enabled})


func _show_history(data: Dictionary) -> void:
	_plan_end=arrival_time if _history_pilot==pilot else 0.
	if data.active:
		_plan_end=maxf(_plan_end,ui.model.plan_ends.get(_history_pilot,0.))
	var text := Catalog.t("%s     /     修订 %d     /     T + %.3f s\n")%[_history_pilot,int(data.revision),float(api.time_s)]
	text += Catalog.t("已消耗 %.4f kg     /     剩余 %.4f kg\n\n")%[float(data.consumed_kg),float(data.remaining_kg)]
	if data.nodes.is_empty():
		text += Catalog.t("这艘飞船还没有已确认的机动节点。")
	for n in data.nodes:
		var start := float(n.at_s)
		var stop := start+float(n.duration_s)
		_plan_end=maxf(_plan_end,stop)
		var state := Catalog.t("待执行") if start>api.time_s else (Catalog.t("推进中") if stop>api.time_s else Catalog.t("已执行"))
		var operation := Catalog.t("瞬时脉冲") if n.kind == "impulse" else Catalog.t("持续 %.3f s，T+%.3f s 关机")%[float(n.duration_s),stop]
		text += "%s    ·    %s    ·    %.3f s    ·    %s\n"%[state,str(n.id),start,operation]
	_plot_plan.disabled=_plan_end<=api.time_s or at_limit()
	_history.text = text
	_history.scroll_to_line(0)
	_journal.popup_centered()
	inform(Catalog.t("已读取飞船执行记录。"))


func _show_plan(action:StringName) -> void:
	if action!=&"plot" or _history_pilot!=pilot or _plan_end<=api.time_s or not api.paused:
		return
	_journal.hide()
	if ui.model.future.covers(pilot,_plan_end):
		invalidate()
		# An explicit request may reveal a cached route. Framing a delayed
		# result must never undo visibility changes made while it was pending.
		var review=ui.model.review
		review.requested[pilot]=true
		review.reveal_temporary([pilot],review.line_revision)
		ui.field.set_paths_visible(true)
		ui.frame_plan()
	else:
		# A different pilot or control input may have invalidated the old
		# samples. Request a new branch of the committed world, never a draft.
		forecast(ForecastScope.ROUTE,_plan_end)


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
	_fleet_label.text=Catalog.t("T + %s 至 %s 秒   ·   顺轨 %s kN / 艘")%[f.at_s,f.at_s+f.duration_s,f.thrust_n/1000.]
	fleet_step.text=Catalog.t("步进至 T + %s s")%f.stop_s
	for b in api.bodies:
		if b.tags.get("dynamic",false):
			_fleet_slots.append(int(b.idx))
			_fleet_initial.append(float(b.tags.dry_kg)+float(b.tags.fuel_kg))


func _fleet_metrics(mass: Array) -> void:
	# Read one row per craft per snapshot. The event handler only updates IDs.
	fleet_consumed = 0.
	for i in _fleet_slots.size():
		fleet_consumed += _fleet_initial[i]-float(mass[_fleet_slots[i]])
	_fleet_actual.text = Catalog.t("推进中  %d / %d 艘\n全队消耗  %.3f kg")%[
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
		_fleet_result.text = Catalog.t("预计全队消耗  %.3f kg\n确认后将安排全部飞船的持续推力。")%float(preview.total_fuel_kg)
	elif fleet_confirmed:
		_fleet_result.text = Catalog.t("预计全队消耗  %.3f kg")%_fleet_estimate
		if api.time_s >= level.benchmark.stop_s:
			_fleet_result.text += Catalog.t("\nT + %s s 核对差值  %.6f kg")%[level.benchmark.stop_s,fleet_consumed-_fleet_estimate]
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
	var item := [float(event.time_s),str(titles.get(kind,kind))," / ".join(ids)]
	recent.push_front(item)
	if recent.size() > 64:
		recent.pop_back()

	if kind == "contact.begin":
		inform(event_text(item))


func event_text(item: Array) -> String:
	return "%.2f s   %s  ·  %s"%[item[0],Catalog.t(item[1]),item[2]]


func inform(text: String) -> void:
	message = text
	last_error = ""
	ui.notify(text)


func problem(text: String) -> String:
	inform(text)
	last_error = text

	if menu.visible:
		menu.error(text,levels.is_empty())
	elif is_instance_valid(_history_request):
		_refresh()
	return ""


func _failed() -> void:
	ui.model.steering.cancel_resume()
	_cruise=false
	problem(Catalog.t("仿真已暂停。请检查星历范围、控制输入与物体状态。"))


func _send(verb: String, args := {}) -> String:
	if not _pending.is_empty():
		return problem(Catalog.t("请等待上一次请求完成。"))
	if not api.paused and verb != "catalog":
		return problem(Catalog.t("请先暂停仿真。"))
	_verb = verb
	_sent_version = _edit_version
	var query:bool=verb=="status" and api.get("control_stream")==true
	_pending = api.send("app.query" if query else "app.command",{"verb":verb,"args":args})
	if _pending.is_empty():
		return problem(Catalog.t("请求未送达，请检查连接。"))
	if verb in ["load","catalog"]:
		menu.set_loading(true)
	else:
		inform(Catalog.t("正在计算…") if verb in ["forecast","preview","step"] else Catalog.t("等待后端确认…"))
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
	ui.addon.reply(packet)
	if editor.handles.query.request!="" and editor.handles.query.request==packet.request_id:
		editor.handles.receive(packet)
		return
	ui.model.reply(packet)
	if formation.request!="" and formation.request==packet.request_id:
		formation.receive(packet)
		return
	if sky_paths.request!="" and packet.request_id==sky_paths.request:
		sky_paths.receive(packet)
		return
	if _clock_request!="" and packet.request_id==_clock_request:
		_clock_request=""
		if not packet.ok:
			ui.model.steering.cancel_resume()
			_cruise=false
			problem(Catalog.t("时间指令未被接受，请检查时刻和倍率。"))
		return
	if _pending.is_empty() or _pending != str(packet.get("request_id","")):
		return
	_pending = ""
	var result: Dictionary = packet.get("result",{}) if packet.get("result") is Dictionary else {}
	if _verb in ["load","catalog"]:
		menu.set_loading(false)
	if packet.get("ok",false) != true or result.has("error"):
		if _verb=="forecast":
			_block_reader=null
			_block_reply={}
		if _verb=="maneuver.primary":
			editor.refresh_primaries()
		if _verb=="commit":
			_plans.resolve(packet.request_id,{})
		_cruise=false
		_forecast_data.clear()
		if window_id.is_empty() and window_plot.visible:
			window_plot.reset()
		if searching or _verb=="search.select":
			_clear_search()
		if _verb in ["commit","formation.commit","formation.review"]:
			invalidate()
		var reason := str(result.get("error",packet.get("error",Catalog.t("后端未接受此操作。"))))
		problem(Catalog.t("操作失败  ·  ") + Catalog.reason(reason))
		_refresh()
		return
	match _verb:
		"orbit_only":
			level.orbit_only=result.orbit_only
			invalidate()
			inform(Catalog.t("仅轨道模式已开启，实况不检测碰撞。") if result.orbit_only else Catalog.t("已恢复碰撞检测，从当前时刻开始。"))
		"maneuver.primary":
			var body:String=result.body_id
			api.body(body).tags.primary=result.primary
			ui.feed.bodies[body].tags.primary=result.primary
			ui.model.future=ui.model.FlightForecast.new()
			ui.model.restore_forecast()
			tracks=[]
			editor.refresh_primaries()
			editor.journey.refresh_destinations()
			ui.setup_prediction()
			inform(Catalog.t("新机动主星为 %s。已确认的机动保持原参考体。")%ui.model.label(result.primary))
		"formation.review":
			if _sent_version==_edit_version and _formation_selection==ui.model.fleet_selection.revision and api.paused:
				formation.present(_search_id,result)
				inform(Catalog.t("编队复核完成。确认前不会安排机动。"))
			else:
				invalidate()
				problem(Catalog.t("选择或实况已变化，请重新复核。"))
		"formation.commit":
			formation.committed(result)
		"dock.arm","dock.release":
			dock.receive(result.dock)
			inform(Catalog.t("已分离，步进查看相对运动。") if _verb=="dock.release" else Catalog.t("已更新锁定许可。"))
		"status":
			_show_history(result)
		"catalog":
			levels = result.get("levels",[])
			ships = result.get("ships",[])
			menu.populate()
		"load":
			_plans=PlanReceipts.new()
			_dock_until=0.
			forecast_seconds=0.
			forecast_intervals=0
			sky_paths.reset()
			level = result
			_arrivals.clear()
			_select_arrival()
			_awaiting_roster = true
			menu.set_loading(true)
		"menu":
			_plans=PlanReceipts.new()
			_dock_until=0.
			sky_paths.reset()
			_arrivals.clear()
			_select_arrival()
			_fleet.hide()
			dock.hide()
			_awaiting_roster = false
			level = {}
			pilot = ""
			reference = ""
			recent.clear()
			ui.close_session()
			_fleet_slots.clear()
			invalidate()
		"forecast":
			_receive_forecast(result)
		"search.poll","search.stop":
			_search_progress(result)
		"preview","search.select","search.cell":
			if result.has("search_id"):
				_search_id=result.search_id
				searching=true
				stopping=_sent_version!=_edit_version
				search_text=Catalog.t("正在生成候选…")
				_search_next=0
				_pending="waiting-search"
				_refresh()
				return
			if _sent_version != _edit_version or not api.paused:
				problem(Catalog.t("状态或草稿已变化，请重新计算。"))
			else:
				_basis = _stamp()
				preview = result.duplicate(true)
				_preview_expiry = Time.get_ticks_msec()+119000
				inform(Catalog.t("已复核草稿。确认后才会安排执行。") if preview.get("contact_mode","all")=="all"
					else "请核对轨迹与避碰范围。确认后才会安排执行。")
				tracks=result.get("tracks",[])
				ui.model.bind_prediction(result)
				ui.setup_prediction()
				if preview_mode=="journey":
					_frame_route()
		"commit":
			var sent:Dictionary=_plans.resolve(packet.request_id,result)
			if sent.is_empty():
				invalidate()
				problem(Catalog.t("提交回执与请求不匹配，请查看执行记录。"))
				return
			var edited:bool=sent.version!=_edit_version or sent.pilot!=pilot
			var epoch:=float(api.time_s)
			var long_burn:bool=sent.mode=="manual" and float(sent.end_s)-epoch>43200.
			var stops:Array=[]
			if sent.torch:
				stops.append({"time_s":float(sent.boost_end_s),"name":Catalog.t("加速结束")})
				if float(sent.brake_start_s)>float(sent.boost_end_s):
					stops.append({"time_s":float(sent.brake_start_s),"name":Catalog.t("制动开始")})
				else:
					stops[0].name="推力换向"
			if long_burn or sent.mode in ["journey","rendezvous"]:
				_arrivals[result.body_id]={"end_s":float(sent.end_s),"manual":long_burn,
					"route":sent.encounters,"stops":stops}
			else:
				_arrivals.erase(result.body_id)
			_select_arrival()
			if sent.mode == "fleet":
				fleet_confirmed = true
				_fleet_estimate = float(sent.total_fuel_kg)
			if not edited:
				ui.model.accept_route(packet,sent)
			invalidate()
			ui.setup_prediction()
			if not edited:
				_new_draft()
			if edited:
				inform(Catalog.t("%s 的原计划已确认，后续编辑仍为草稿。")%sent.pilot)
			elif sent.mode == "fleet":
				inform(Catalog.t("编队计划已确认。运行或步进以观察全队燃烧。"))
			else:
				inform(Catalog.t("计划已确认   /   修订 %d   ·   生效 T + %.2f s")%[
						int(result.get("revision",0)),float(result.get("effective_s",api.time_s))])
		"step":
			if result.has("dock"):
				dock.receive(result.dock)
			ui.model.review.current()
			invalidate()
			inform(Catalog.t("步进完成，已回到暂停状态。"))
	_refresh()


func _arrive() -> void:
	_awaiting_roster=false
	menu.set_loading(false)
	recent.clear()
	_practice_complete=false
	ui.arrive()
	_refresh()
	if level.get("hint","")!="":
		inform(Catalog.t(level.hint))


func _editor_reset() -> void:
	_select_arrival()
	if ui.model.update_forecast():
		ui.setup_prediction()
	invalidate()
	_new_draft()
	editor.populate()
	editor.hide()


func _select_arrival() -> void:
	_cruise=false
	var flight:Dictionary=_arrivals.get(pilot,{})
	arrival_time=flight.get("end_s",0.)
	_long_manual=flight.get("manual",false)
	_route=flight.get("route",[])
	_power_stops=flight.get("stops",[])


func _toggle() -> void:
	if ui.model.steering.resume_pending:
		if ui.model.steering.cancel_resume():
			_clock_request=api.send("runtime_timing",{"paused":true})
		_refresh()
		return
	if _cruise:
		_stop_seek()
		return
	if api.paused and at_limit():
		return
	_clock_request=api.send("runtime_timing",{"paused":not api.paused})


func change_rate(rate:float) -> void:
	if not is_finite(rate) or rate<=0. or _cruise or dock.visible:
		problem(Catalog.t("请输入大于零的有限倍率。"))
		return
	_clock_request=api.send("runtime_timing",{"time_scale":rate})


func _timing() -> void:
	ui.model.steering.timing_changed(api.paused)
	actual_rate=0.
	_rate_started=Time.get_ticks_usec()
	_rate_epoch=api.time_s
	if not api.paused:
		ui.model.review.current()
		invalidate()
	else:
		ui.feed.motion.clear()
	_refresh()


func _toggle_cruise() -> void:
	if _cruise:
		_stop_seek()
	else:
		_seek(arrival_time)


func _stop_seek() -> void:
	_cruise=false
	_dock_until=0.
	if not dock.visible:
		_clock_request=api.send("runtime_timing",{"paused":true})
	inform(Catalog.t("正在停止推进。"))
	_refresh()


func _seek(end:float) -> String:
	if not api.paused or _cruise or not _pending.is_empty() or not is_finite(end) or end<=api.time_s:
		return problem(Catalog.t("请先暂停并指定可表示的未来时刻。"))
	_cruise_until=end
	var timing:={"until_s":end}
	if api.get("seek_reports")==true and api.bodies.size()>=256 and end-float(api.time_s)>3600.:
		timing.seek_reports=1
	_clock_request=api.send("runtime_timing",timing)
	_cruise=not _clock_request.is_empty()
	_refresh()
	return _clock_request


func _go_next() -> void:
	for mark in _power_stops:
		if mark.time_s>api.time_s:
			_seek(mark.time_s)
			return
	for station in _route:
		if station.time_s>api.time_s:
			_seek(float(station.time_s))
			return


func _at_station() -> void:
	for mark in _power_stops:
		if absf(float(api.time_s)-float(mark.time_s))<1.e-5:
			inform(Catalog.t("火炬航线  ·  ")+str(mark.name))
			return
	for station in _route:
		if absf(float(station.time_s)-float(api.time_s))<1.e-5:
			ui.action("reference",station.id)
			var r:=relative(pilot,reference).length()
			ui.field.fly(r*4.6,reference)
			inform(Catalog.t("已到达 %s   /   高度 %.3f km")%[reference,(r-float(api.body(reference).r))/1000.])
			return


func _frame_route() -> void:
	var span:=0.
	for row in tracks:
		if row.kind!="draft":
			continue
		for p in row.points_m:
			span=maxf(span,Vector3(p[0],p[1],p[2]).length())
	if span>0. and is_finite(span):
		# Keep framing independent of the piloted ship's instantaneous
		# position. Follow the same primary as points_m.
		var origin:String=ui.model.primary(pilot)
		ui.field.fly(span*2.5,origin)
		ui.field.span=ui.field.goal
		ui.field.refresh()


func end_time() -> float:
	var duration:=float(level.get("duration_s",0.))
	return duration if duration>0. else float(level.get("coverage_s",0.))


func at_limit() -> bool:
	return end_time()>0. and api.time_s>=end_time()


func step_seconds(seconds: float) -> String:
	if not is_finite(seconds) or seconds<=0.:
		return problem(Catalog.t("步进时长须为正数。"))
	if at_limit():
		return problem(Catalog.t("已到达本关模拟时长。"))
	var end:=minf(end_time(),float(api.time_s)+seconds) if end_time()>0. else float(api.time_s)+seconds
	if not is_finite(end) or end<=api.time_s:
		return problem(Catalog.t("输入超出了当前时钟可以表示的范围。"))
	seconds=end-float(api.time_s)
	if dock.visible and seconds>level.contact_pair.step_limit_s:
		_dock_until=end
		_cruise_until=end
		_cruise=true
		return _send("step",{"duration_s":level.contact_pair.step_limit_s})
	if not dock.visible and (seconds>60. or (seconds>10. and ui.addon.active_battle())):
		return _seek(end)
	return _send("step",{"duration_s":seconds})


func next_id() -> String:
	_counter += 1
	while _plans.reserved(pilot,"M%04d"%_counter):
		_counter+=1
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
	_formation_selection=-1
	if _verb!="formation.commit" or _pending=="":
		formation.reset()
	window_id=""
	window_plot.reset()
	if searching:
		stop_search()
	else:
		_clear_search()
	_basis = {}
	preview = {}
	if ui.feed.ready and not ui.model.review.draft.is_empty():
		ui.model.restore_forecast()
		ui.setup_prediction()
	tracks=ui.model.future.paths.keys() if ui.feed.ready else []
	inform("")
	_refresh()


func _process(_delta: float) -> void:
	if _block_reader and _block_reader.ready():
		_block_reader.finish()
		_pending=""
		var received:=_block_reply
		_block_reply={}
		_continue_forecast(received)
		if _pending=="":
			_refresh()
	if searching and _pending=="waiting-search" and api.idle() and Time.get_ticks_msec()>=_search_next:
		_verb="search.stop" if stopping and not _stop_sent else "search.poll"
		_stop_sent=_stop_sent or _verb=="search.stop"
		var command:="app.query" if _verb=="search.poll" else "app.command"
		_pending=api.send(command,{"verb":_verb,"args":{"search_id":_search_id,"mode":preview_mode}})
		if _pending=="":
			_clear_search()
			problem(Catalog.t("搜索状态读取失败，请重新规划。"))
	if _cruise and _dock_until>0. and api.idle() and _pending.is_empty():
		var dt:=minf(_dock_until-float(api.time_s),level.contact_pair.step_limit_s)
		if dt<=0. or _send("step",{"duration_s":dt})=="":
			_dock_until=0.
			_cruise=false
			_refresh()
	if not level.is_empty() and not menu.visible and api.idle() and api.paused and _pending.is_empty() and not _cruise:
		if ui.model.steering.busy():
			ui.model.send_steering()
		else:
			sky_paths.pump()
	if not preview.is_empty() and _pending.is_empty() and Time.get_ticks_msec() >= _preview_expiry:
		invalidate()
		problem(Catalog.t("预览已过期，请重新计算。"))


func max_horizon() -> float:
	var coverage := end_time()
	return maxf(0.,coverage-float(api.time_s)) if coverage>0. else INF


func manual_horizon() -> float:
	return max_horizon()


# Maneuver previews have their own small set of contextual references.
func _target(anchor:="") -> Dictionary:
	var watch: Array=[]
	var m=ui.model
	if anchor=="":
		anchor=pilot
	for id in [m.partner,m.reference]+m.review.watched.keys():
		if id!=anchor and m.is_ship(id) and not watch.has(id):
			watch.append(id)
		if watch.size()==16:
			break
	return {"body_id":anchor,"generation":int(api.body(anchor).generation),"watch":watch}


func _clear_search() -> void:
	searching=false
	stopping=false
	_stop_sent=false
	_search_id=""
	choices=[]
	search_text=""


func stop_search() -> void:
	if searching:
		stopping=true
		_search_next=0
		search_text=Catalog.t("正在停止整队搜索…") if _formation_selection>=0 else Catalog.t("正在结束搜索，保留已复核方案…")
		editor.stop_search.disabled=true


func _search_progress(data:Dictionary) -> void:
	if data.get("members",0)>0:
		search_text=Catalog.t("编队复核 %d / %d 艘  ·  可行 %d 艘  ·  %.1f s")%[
			int(data.completed),int(data.members),int(data.reviewed),data.elapsed_s]
		if data.checking_contacts:
			search_text+=Catalog.t("\n正在合并航线并检查接触…")
		if not data.done:
			_pending="waiting-search"
			_search_next=Time.get_ticks_msec()+(30 if stopping else 180)
		else:
			searching=false
			if _sent_version!=_edit_version or _formation_selection!=ui.model.fleet_selection.revision or not api.paused or stopping or data.stopped:
				invalidate()
				inform(Catalog.t("编队搜索已取消，未安排新的机动。"))
			else:
				_send("formation.review",{"search_id":_search_id})
		_refresh()
		return
	search_text=Catalog.t("%.1f s   ·   初筛 %d   ·   尝试 %d   ·   通过 %d")%[
		data.elapsed_s,int(data.examined),int(data.attempted),int(data.reviewed)]
	if int(data.get("workers",1))>1:
		search_text+=Catalog.t("   ·   最多 %d 路并行")%int(data.workers)
	if int(data.get("omitted_ships",0))>0:
		search_text+=Catalog.t("\n仅计算本船与星历天体，已忽略其他 %d 艘船")%int(data.omitted_ships)
	var reasons:Dictionary=data.get("rejected",{})
	if reasons.get("budget",0)+reasons.get("contacts",0)+reasons.get("geometry",0)+reasons.get("correction",0)>0:
		search_text+=Catalog.t("\n淘汰   预算 %d   接触 %d   几何 %d   修正 %d")%[reasons.budget,reasons.contacts,reasons.geometry,reasons.correction]
	choices=data.choices
	if data.has("window") and _sent_version==_edit_version and api.paused:
		window_plot.receive(data.window,data.done)
		if data.done:
			searching=false
			window_id=_search_id
			_basis=_stamp()
			inform(Catalog.t("只显示已扫描的行。") if data.timed_out or data.stopped else Catalog.t("格点显示估算值，选定后可完整复核。"))
			return
	if not choices.is_empty():
		var first:Dictionary=choices[0]
		search_text+=Catalog.t("\n当前优选  %.3f m/s  ·  %s")%[first.delta_v_m_s,_search_time(first.arrival_s)]
	if not data.done:
		_pending="waiting-search"
		_search_next=Time.get_ticks_msec()+(30 if stopping else 180)
		_refresh()
		return
	searching=false
	if _sent_version!=_edit_version or not api.paused or choices.is_empty():
		_clear_search()
		problem(Catalog.t("草稿或实况已改变，请重新规划。"))
		return
	if data.timed_out:
		search_text+=Catalog.t("\n预算已用完，保留已通过的方案。")
	elif data.stopped:
		search_text+=Catalog.t("\n已停止，保留已通过的方案。")
	editor.alternatives.clear()
	for i in choices.size():
		var item:Dictionary=choices[i]
		var sequence:PackedStringArray=[]
		for body in item.get("route",[]):
			sequence.append(Catalog.t(ui.Solar.NAMES.get(body,body)))
		var via:String=" → ".join(sequence)
		var name:="%d   %.3f m/s   ·   %s"%[i+1,item.delta_v_m_s,_search_time(item.arrival_s)]
		if via!="":
			name+="   "+via
		editor.alternatives.add_item(name)
		editor.alternatives.get_popup().set_item_tooltip(i,Catalog.t("%s\n出发 T + %.3f s   ·   用油 %.3f kg")%[
			via+"  "+Search.describe(item),item.departure_s,item.fuel_kg])
	editor.alternatives.select(0)
	select_candidate(0)


func _search_time(t:float) -> String:
	return Catalog.t("T + %.5f 天")%(t/86400.) if t>=86400. else "T + %.3f s"%t


func select_candidate(index:int) -> void:
	if searching or not _pending.is_empty() or index<0 or index>=choices.size() or not api.paused:
		return
	preview={}
	_basis={}
	tracks=[]
	if not ui.model.times.is_empty():
		ui.model.restore_forecast()
		ui.setup_prediction()
	_send("search.select",{"search_id":_search_id,"index":index})


func scan_meeting() -> String:
	if not window_id.is_empty() and _stamp()==_basis and api.paused:
		window_plot.show()
		return ""
	editor.scan.button_pressed=true
	return preview_plan("rendezvous",-1.,true)


func auto_meeting() -> String:
	editor.scan.button_pressed=true
	return preview_plan("rendezvous")


func review_window_cell(index:int) -> String:
	if window_id.is_empty() or _stamp()!=_basis or not api.paused or not _pending.is_empty():
		return problem(Catalog.t("时间或参数已变化，请重新扫描。"))
	window_plot.hide()
	preview={}
	tracks=[]
	_clear_search()
	ui.model.restore_forecast()
	ui.setup_prediction()
	preview_mode="rendezvous"
	return _send("search.cell",{"search_id":window_id,"index":index})


func preview_plan(mode: String = "manual", altitude_m: float = -1., window_only:=false) -> String:
	var grouped:bool=mode=="journey" and editor.journey.formation.button_pressed
	var anchor:String=editor.journey.anchor() if grouped else pilot
	if not _pending.is_empty() or not api.ready_state or not api.paused or api.body(anchor).is_empty():
		return problem(Catalog.t("请等待当前操作结束，并在暂停时选择飞船。"))
	invalidate()
	if mode == "fleet":
		if not _fleet.visible or api.time_s != 0. or fleet_confirmed:
			return problem(Catalog.t("编队计划需要尚未点火的任务初始帧。"))
		if editor.visible:
			show_editor()
		preview_mode = mode
		var fleet := _target()
		fleet.mode = mode
		fleet.effective_s = level.benchmark.at_s
		fleet.horizon_s = level.benchmark.stop_s
		return _send("preview",fleet)
	var delay := float(editor.delay.text.to_float())
	if not is_finite(delay) or delay < .05 or not editor.delay.text.is_valid_float():
		return problem(Catalog.t("生效延迟不得小于 0.05 秒。"))
	var args := _target(anchor)
	preview_mode = mode
	args.mode = mode
	args.effective_s = float(api.time_s)+delay
	if mode in ["rendezvous","journey"]:
		args.background=true
	match mode:
		"journey":
			var mission: Dictionary=editor.journey.arguments()
			if mission.is_empty():
				return ""
			args.merge(mission)
			if grouped:
				var fleet=ui.model.fleet_selection
				if fleet.members.is_empty():
					return problem(Catalog.t("请在名册或星图选中要转移的飞船。"))
				_formation_selection=fleet.revision
				args.members=[]
				for id in fleet.members:
					args.members.append({"id":id,"generation":int(api.body(id).generation)})
				args.erase("watch")
				args.optimize=true
		"manual","fit":
			if not editor.flush():
				return ""
			if _plans.prepare_copy(pilot,draft,args.effective_s,next_id):
				editor.render_nodes(editor.nodes.selected)
			var horizon:float=editor.horizon.text.to_float()*editor.time_scale()
			var max_s := manual_horizon() if mode=="manual" else max_horizon()
			if not editor.horizon.text.is_valid_float() or not is_finite(horizon) or horizon<=0.:
				return problem(Catalog.t("请输入大于零的有效预测跨度。"))
			if horizon > max_s:
				return problem(Catalog.t("预测跨度须为正，当前最多 %.2f 秒。")%max_s)
			var rating := float(api.body(pilot).tags.get("thrust_n",0.))
			var ordered := draft.duplicate()
			ordered.sort_custom(func(a,b):
				return a.at_s < b.at_s if a.at_s != b.at_s else a.duration_s < b.duration_s)
			var previous_end := -1.
			var last_impulse := -1.
			for node in ordered:
				if mode == "fit" and (node.kind != "impulse" or draft.size() > 8):
					return problem(Catalog.t("推力拟合仅支持 1 至 8 个脉冲节点。"))
				var magnitude := sqrt(pow(float(node.vector[0]),2.) + pow(float(node.vector[1]),2.) + pow(float(node.vector[2]),2.))
				if node.kind == "burn" and (magnitude <= 0. or magnitude > rating*(1.+1.e-14) or node.get("end_thrust_n",0.)>rating):
					return problem(Catalog.t("节点 %s 的推力须大于零且不超过 %.2f N。")%[node.id,rating])
				if mode == "fit" and magnitude <= 0.:
					return problem(Catalog.t("节点 %s 的速度增量为零，无法拟合。")%node.id)
				if node.at_s < previous_end-1.e-7 or (node.kind == "impulse" and node.at_s == last_impulse):
					return problem(Catalog.t("节点 %s 与前一节点重叠，请修改偏移时间。")%node.id)
				if absf(float(node.at_s)-previous_end)<1.e-7 and previous_end>=0.:
					node.at_s=previous_end
				previous_end = float(node.at_s) + float(node.duration_s)
				if node.kind == "impulse":
					last_impulse = node.at_s
				if delay+float(node.at_s)+float(node.duration_s) > horizon:
					return problem(Catalog.t("预测跨度至少需要 %.3f 秒才能覆盖节点 %s。")%[delay+previous_end,node.id])
			args.nodes = ordered.duplicate(true)
			args.horizon_s = horizon
		"circularize":
			if not is_finite(altitude_m) or altitude_m <= 0.:
				return problem(Catalog.t("圆轨道目标高度须为正。"))
			var cap:Dictionary=editor.circular_limits.arguments()
			if cap.is_empty():
				return ""
			args.merge(cap)
			args.altitude_m = altitude_m
		"rendezvous":
			args.window_only=window_only
			if editor.target.selected < 0:
				return problem(Catalog.t("请先选择同一主星下的另一艘飞船。"))
			var reach := Ui.values([editor.clearance,editor.flight_time])
			if not reach.is_empty():
				reach[1]*=editor._meeting_scale
			if reach.is_empty() or not is_finite(reach[1]) or reach[0] <= 0. or reach[1] < 1.:
				return problem(Catalog.t("交会净距须大于零，在途时间至少 1 秒。"))
			var max_time:=max_horizon()-delay
			if max_time<1. or (not editor.scan.button_pressed and reach[1]>max_time):
				return problem(Catalog.t("交会时间超过本关可用时长，请检查点火延迟与剩余时间。"))
			var limits:Dictionary=editor.limits.arguments()
			if limits.is_empty():
				return ""
			args.merge(limits)
			var options:Dictionary=editor.search.arguments()
			if options.is_empty():
				return ""
			args.merge(options)
			if editor.scan.button_pressed:
				var lower:=Ui.values([editor.earliest_time])
				if not lower.is_empty():
					lower[0]*=editor._meeting_scale
					if absf(lower[0]-1.)<1.e-9:
						lower[0]=1.
				if lower.is_empty() or lower[0]<1. or lower[0]>minf(max_time,reach[1]):
					return problem(Catalog.t("最短交会时间应在 1 秒与可用上限之间。"))
				args.min_flight_s=lower[0]
				var wait:String=editor.wait_time.text.strip_edges()
				if wait!="":
					if not wait.is_valid_float() or wait.to_float()<0. or not is_finite(wait.to_float()*editor._meeting_scale):
						return problem(Catalog.t("最迟出发等待量须为非负数。"))
					args.wait_s=wait.to_float()*editor._meeting_scale
				else:
					args.wait_s=maxf(0.,minf(reach[1]*.25,max_time-lower[0]))
			args.match_velocity=editor.match_speed.button_pressed
			args.finite=editor.powered_meeting.button_pressed
			if args.match_velocity:
				args.velocity_m_s=Ui.values(editor.speed_fields)
				if args.velocity_m_s.size()!=3:
					return problem(Catalog.t("请填写有效的末端相对速度。"))
			args.target_id = editor.target.get_item_metadata(editor.target.selected)
			if not args.watch.has(args.target_id):
				args.watch.push_front(args.target_id)
				if args.watch.size()>16:
					args.watch.pop_back()
			args.clearance_m = reach[0]
			args.flight_s = reach[1]
		"abort":
			pass
		_:
			return problem(Catalog.t("未知规划方式。"))
	return _send("preview",args)


func confirm_plan() -> String:
	if not _pending.is_empty():
		return ""
	if preview.is_empty() or not preview.has("token") or _stamp() != _basis or not api.paused:
		invalidate()
		return problem(Catalog.t("预览与当前状态不匹配。"))
	var key:=_send("commit",{"token":preview.token,"confirmed":true})
	_plans.record(key,pilot,preview_mode,preview,_edit_version)
	return key


func forecasting() -> bool:
	return _verb=="forecast" and not _pending.is_empty()


func cancel_ship_forecast() -> void:
	if forecasting() and not _forecast_data.sky_only:
		_forecast_cancel=true


func forecast(scope:=ForecastScope.CHECKED,route_end:=0.) -> String:
	if forecasting():
		_forecast_cancel=true
		inform(Catalog.t("正在停止预测…"))
		return ""
	if not api.paused or dock.visible or not _pending.is_empty() or _cruise:
		return problem(Catalog.t("请在暂停时预测。"))
	var horizon:float=route_end-float(api.time_s) if route_end>0. else forecast_seconds
	if route_end==0. and horizon<=0.:
		horizon=editor.horizon.text.to_float()*editor.time_scale()
	if not is_finite(horizon) or horizon<=0. or max_horizon()<=0.:
		return problem(Catalog.t("请指定有效的预测周期。"))
	var span:=minf(max_horizon(),horizon)
	var model=ui.model
	var wanted:Dictionary={}
	var temporary:Dictionary={}
	match scope:
		ForecastScope.CHECKED:
			for id in model.review.checked_ids():
				if model.ships.has(id):
					wanted[id]=true
			if wanted.is_empty() and (model.review.watched.is_empty() or level.get("rail","")==""):
				ui.clear_ship_lines()
				if not ui.roster.visible:
					ui.toggle_list()
				inform(Catalog.t("请在名册勾选「线」，或点「预测所选」只预测当前选择。"))
				return ""
		ForecastScope.SELECTED,ForecastScope.COMPARISON,ForecastScope.ROUTE:
			var ids:Array=[]
			match scope:
				ForecastScope.SELECTED: ids=model.fleet_selection.members.keys()
				ForecastScope.COMPARISON: ids=ui.comparison.ids
				ForecastScope.ROUTE: ids=[pilot]
			for id in ids:
				if model.ships.has(id):
					temporary[id]=true
			if temporary.is_empty():
				return problem(Catalog.t("请先选择要预测的飞船。"))
			wanted=temporary.duplicate()
		ForecastScope.ALL:
			wanted=model.ships.duplicate()
	var sky_only:bool=scope==ForecastScope.SKY or (wanted.is_empty() and level.get("rail","")!="")
	if sky_only and level.get("rail","")=="":
		return problem(Catalog.t("仅星体预测需要为本关选择星历。"))
	var anchor:=""
	var args:Dictionary={}
	if not sky_only:
		# Only supply a moving reference when needed. It is never a reason
		# to draw an unchecked line. The anchor owns the primary fuel series.
		if wanted.is_empty():
			return problem(Catalog.t("请在名册勾选要预测的飞船。"))
		if model.ships.has(model.reference):
			wanted[model.reference]=true
		if scope==ForecastScope.COMPARISON and pilot!="":
			wanted[pilot]=true
		anchor=pilot if wanted.has(pilot) else wanted.keys().front()
		wanted.erase(anchor)
		args={"body_id":anchor,"generation":int(api.body(anchor).generation),"watch":wanted.keys()}
	invalidate()
	args.horizon_s=span
	args.paged=true
	args.all=scope==ForecastScope.ALL
	if args.all:
		args.erase("watch")
	args.intervals=forecast_intervals if route_end==0. else 0
	args.adaptive=args.intervals==0 and not sky_only
	if args.intervals==0:
		args.intervals=maxi(256,ceili(span/86400.)) if sky_only else _sample_count(span,anchor)
	_forecast_cancel=false
	_forecast_data={"times":PackedFloat64Array(),"fuel":[],"paths":{},"clipped":horizon>span,
		"nodes":[],"impulses":{},"basis":_stamp(),"route":route_end>0.,"sky_only":sky_only,"all":args.all,
		"temporary":temporary,"anchor":anchor,"line_revision":model.review.line_revision}
	_verb="forecast"
	_sent_version=_edit_version
	_block_reader=null
	var allow_block:bool=not sky_only and api.get("query_blocks")==true and (args.all or model.fleet or wanted.size()>=32)
	if allow_block:
		_block_reader=ForecastBlock.new(float(api.body(anchor).tags.dry_kg),model.instance)
	_pending=api.send("app.query",{"verb":"ephemeris" if sky_only else "forecast","args":args,"accept_block":allow_block})
	if _pending=="":
		return problem(Catalog.t("预测请求未送达。"))
	inform(Catalog.t("正在读取星历…") if sky_only else Catalog.t("正在预测飞船轨迹…"))
	_refresh()
	return _pending


func _sample_count(span:float,anchor:String) -> int:
	# Automatic drawing density is independent of the requested time span.
	# The period dialog also accepts an explicit number of samples.
	var period:float=ui.model.orbit_window.period(ui.model,anchor)
	if not is_finite(period) or period<=0.:
		return 256
	return ceili(clampf(24.*span/period,96.,2048.))


func _receive_forecast(result:Dictionary) -> void:
	if _forecast_cancel or _sent_version!=_edit_version or not api.paused or _forecast_data.basis!=_stamp():
		if result.get("more",false):
			api.send("app.query",{"verb":"forecast.cancel","args":{"cursor":result.cursor}})
		_block_reader=null
		_forecast_data.clear()
		inform(Catalog.t("已停止预测，实况时间未推进。") if _forecast_cancel else Catalog.t("状态已变化，已丢弃旧预测。"))
		return
	if result.has("nodes"):
		_forecast_data.nodes=result.nodes
		_forecast_data.impulses=result.get("watched_impulses",{})
	if result.get("packed",0)==1:
		if not _block_reader or not _block_reader.start(result,_forecast_data.anchor):
			_reject_forecast(result)
			return
		if _block_reader.busy():
			_block_reply=result
			_pending="reading-forecast"
			return
	else:
		_block_reader=null
	if result.has("times_s"):
		var times:Array=result.times_s
		_forecast_data.times.append_array(PackedFloat64Array(times))
		_forecast_data.fuel.append_array(result.get("fuel_samples_kg",[]))
		var rows:Dictionary=result.reference_states
		for path in result.get("tracks",[]):
			rows[path.id]=path.states
		for id in rows:
			if not _forecast_data.paths.has(id):
				_forecast_data.paths[id]={"a":PackedFloat64Array(),"stride":7,
					"trajectory_id":ui.model.instance,"snapshot_id":ui.model.instance}
			var track:Dictionary=_forecast_data.paths[id]
			if result.get("watched_masses_kg",{}).has(id):
				if not track.has("mass_kg"):
					track.mass_kg=PackedFloat64Array()
				track.mass_kg.append_array(PackedFloat64Array(result.watched_masses_kg[id]))
			for i in times.size():
				track.a.append(times[i])
				track.a.append_array(PackedFloat64Array(rows[id][i]))
	_continue_forecast(result)


func _reject_forecast(result:Dictionary) -> void:
	if result.get("more",false):
		api.send("app.query",{"verb":"forecast.cancel","args":{"cursor":result.cursor}})
	_block_reader=null
	_forecast_data.clear()
	problem(Catalog.t("预测数据不完整，请重新预测。"))


func _continue_forecast(result:Dictionary) -> void:
	if _forecast_cancel or _sent_version!=_edit_version or not api.paused or _forecast_data.basis!=_stamp():
		_block_reader=null
		_receive_forecast(result)
		return
	if _block_reader and not _block_reader.valid:
		_reject_forecast(result)
		return
	if result.get("more",false):
		_pending=api.send("app.query",{"verb":"forecast.next","args":{"cursor":result.cursor},"accept_block":_block_reader!=null})
		if _pending=="":
			_block_reader=null
			_forecast_data.clear()
			problem(Catalog.t("预测中断，请重新预测。"))
			return
		inform(Catalog.t("预测中  %.2f%%   ·   点击底部「停止预测」可取消")%(100.*float(result.progress)))
		return
	var model=ui.model
	if _block_reader:
		_forecast_data.times=_block_reader.times
		_forecast_data.paths=_block_reader.paths
		_forecast_data.fuel=_block_reader.fuel
		_block_reader=null
	else:
		for id in _forecast_data.paths:
			if not model.ships.has(id):
				continue
			var center_id:String=model.primary(id)
			if _forecast_data.paths.has(center_id):
				model.feed.Sampling.mark_sparse_arcs(_forecast_data.paths[id],_forecast_data.paths[center_id])
	for id in _forecast_data.impulses:
		if _forecast_data.paths.has(id):
			model.feed.Sampling.split_impulses(_forecast_data.paths[id],_forecast_data.impulses[id],0.)
	var anchor:String=_forecast_data.anchor
	if _forecast_data.paths.has(anchor):
		model.feed.Sampling.split_impulses(_forecast_data.paths[anchor],_forecast_data.nodes,0.)
		if anchor!=pilot:
			var masses:=PackedFloat64Array()
			var dry:=float(api.body(anchor).tags.dry_kg)
			for fuel in _forecast_data.fuel:
				masses.append(dry+float(fuel))
			_forecast_data.paths[anchor].mass_kg=masses
			_forecast_data.fuel=[]
			_forecast_data.nodes=[]
	if _forecast_data.all:
		model.review.reveal_temporary(model.ship_ids,_forecast_data.line_revision)
	elif not _forecast_data.temporary.is_empty():
		if _forecast_data.line_revision==model.review.line_revision:
			ui.field.set_paths_visible(true)
		model.review.reveal_temporary(_forecast_data.temporary.keys(),_forecast_data.line_revision)
	model.future.store(pilot,api.header,_forecast_data.times,_forecast_data.paths,
		_forecast_data.fuel,_forecast_data.nodes,_forecast_data.all,_forecast_data.temporary)
	model.restore_forecast()
	tracks=model.feed.tracks.keys()
	var moved:bool=_forecast_data.sky_only and model.is_ship(model.reference)
	if moved:
		var center:String=model.primary(model.reference)
		ui.action("reference",center if model.feed.tracks.has(center) else "")
	ui.setup_prediction()
	if _forecast_data.route and model.review.show_future and model.review.line_enabled(model,pilot):
		ui.frame_plan()
	var visible_ships:=0
	for id in tracks:
		if model.ships.has(id) and model.review.line_enabled(model,id) and id!=model.reference:
			visible_ships+=1
	var summary:=Catalog.t("已读取星历") if _forecast_data.sky_only else Catalog.t("飞船轨迹 %d 条")%visible_ships
	inform(Catalog.t("%s   ·   %d 个时刻%s%s%s")%[summary,model.times.size(),
		Catalog.t("   ·   已截到本关终点") if _forecast_data.clipped else "",Catalog.t("   ·   已切到星体参考系") if moved else "",
		Catalog.t("   ·   未来轨迹已关闭") if not model.review.show_future else ""])
	_forecast_data.clear()


func _draft_location(slot: int) -> String:
	if slot == 0:
		return "user://orbit_test_draft_%s.json"%OS.get_process_id()
	return "user://orbit_game_draft_%d.json"%slot


func save_slot(slot: int) -> bool:
	if slot < 0 or slot > 3 or not editor.flush():
		return false
	var payload := {"schema":"orbit_game.nodes.v1","nodes":draft,"delay_s":editor.delay.text,
			"horizon_s":String.num(editor.horizon.text.to_float()*editor.time_scale(),12)}
	if not preload("res://mods/orbit_game/frontend/local_json.gd").save(_draft_location(slot),payload):
		problem(Catalog.t("草稿写入失败。"))
		return false
	inform(Catalog.t("草稿 %d 已保存。")%slot)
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
		if n.has("end_thrust_n") and (n.kind!="burn" or not (n.end_thrust_n is float or n.end_thrust_n is int) or not is_finite(n.end_thrust_n) or n.end_thrust_n<0.):
			return false
	return true


func load_slot(slot: int) -> bool:
	if slot < 0 or slot > 3:
		return false
	var file := FileAccess.open(_draft_location(slot),FileAccess.READ)
	if file == null or file.get_length() > 1048576:
		problem(Catalog.t("没有可读取的本地草稿。"))
		return false
	var data = JSON.parse_string(file.get_as_text())
	file.close()
	if not data is Dictionary or data.get("schema") != "orbit_game.nodes.v1" or not _valid_nodes(data.get("nodes")):
		problem(Catalog.t("草稿内容无效。"))
		return false
	invalidate()
	draft = data.nodes.duplicate(true)
	editor.delay.text = str(data.get("delay_s","1"))
	editor.set_horizon_seconds(str(data.get("horizon_s","300")).to_float())
	_plans.prepare_copy(pilot,draft,float(api.time_s)+editor.delay.text.to_float(),next_id)
	editor.mode.select(0)
	editor._mode(0)
	editor.render_nodes(0)
	inform(Catalog.t("已载入草稿 %d。需重新预览并确认。")%slot)
	return true


func _refresh() -> void:
	if not is_instance_valid(_history_request):
		return
	var busy:bool=not _pending.is_empty() or not api.ready_state or ui.model.steering.resume_pending
	dock.refresh(busy)
	_arrival.visible=_cruise or arrival_time>api.time_s
	_arrival.disabled=not _cruise and (busy or not api.paused)
	_arrival.text=Catalog.t("停止连续步进") if _cruise else (Catalog.t("推进至预览终点") if _long_manual else Catalog.t("推进至到达时刻"))
	_next_station.visible=not _cruise and _route.size()>1 and float(_route[-2].time_s)>api.time_s
	_next_station.text=Catalog.t("推进至下一站")
	for mark in _power_stops:
		if mark.time_s>api.time_s:
			_next_station.text=Catalog.t("推进至")+str(mark.name)
			_next_station.visible=not _cruise
			break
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
	ui.addon.snapshot()
	if not api.paused and not _cruise:
		var now:=Time.get_ticks_usec()
		if now-_rate_started>=500000:
			actual_rate=(float(api.time_s)-_rate_epoch)*1.e6/(now-_rate_started)
			_rate_started=now
			_rate_epoch=api.time_s
	ui.model.sync()
	if ui.model.update_forecast():
		tracks=[]
		ui.setup_prediction()
	if _cruise and _dock_until<=0. and api.paused and _clock_request=="":
		_cruise=false
		if api.time_s>=_cruise_until:
			inform(Catalog.t("已推进至 T + %.3f s。")%api.time_s)
			_at_station()
	if at_limit():
		_cruise=false
		inform(Catalog.t("已到达本关模拟时长。"))
	if not _basis.is_empty() and _stamp() != _basis:
		var armed := not preview.is_empty()
		invalidate()
		if armed:
			problem(Catalog.t("时间或物理输入已变化，请重新预览。"))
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
				inform(Catalog.t("交会完成   /   相对速率低于 %s mm/s，净距 %.3f m。")%[level.rendezvous.max_speed_m_s*1000.,gap])
	_refresh()
	if api.paused:
		ui.field.refresh()
	else:
		ui.field.request_refresh()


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
