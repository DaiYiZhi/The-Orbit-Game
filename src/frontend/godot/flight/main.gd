extends "res://flight/panels.gd"
const Model = preload("res://flight/model.gd")
const Field = preload("res://flight/field.gd")
const Geo = preload("res://flight/geometry.gd")
var model = Model.new()
var feed = model.feed
var field = Field.new()
var sidebar := VBoxContainer.new()
var tools := VBoxContainer.new()
var footer := HBoxContainer.new()
var menu = preload("res://flight/menu.gd").new()
var benchmark = preload("res://flight/benchmark.gd").new()
var header: HBoxContainer
var roster = preload("res://flight/roster.gd").new()
var console = preload("res://flight/console.gd").new()
var planner = preload("res://flight/planner.gd").new()
var timeline = preload("res://flight/timeline.gd").new()
var steps = preload("res://flight/time_step.gd").new()
var planning_space := Control.new()
var quick_button: Button
var manual_button: Button
var stack := VBoxContainer.new()
var side: PanelContainer
var nav: HBoxContainer
var drawer := ""
var scene_id := ""
var dashboard := ""
var loading := 0
var pause_menu := AcceptDialog.new()
var local_buttons := []
var role_line: Label
var read_line: Label
var got_state := false
var display_dirty := false
var was_playing := false
var status: Label
var tabs := []
var toast: Label
var until := 0
var redrawing := false
var last_tick := 0
var dialog := ConfirmationDialog.new()
var confirm_token := ""
var current_control := ""
var map_panel: PanelContainer
var last_instance := ""


func _ready() -> void:
	get_window().title = "CDE²   /   飞行规划"
	get_window().min_size = Vector2i(1060,650)
	var theme_main := Theme.new()
	theme_main.default_font_size = 15
	var font := SystemFont.new()
	font.font_names = PackedStringArray(["Noto Sans CJK SC","Microsoft YaHei","DejaVu Sans"])
	theme_main.default_font = font
	for type in ["Button","OptionButton"]:
		theme_main.set_stylebox("normal",type,style(Color("#122131")))
		theme_main.set_stylebox("hover",type,style(Color("#283337"),CYAN))
		theme_main.set_stylebox("pressed",type,style(Color("#2b3438"),CYAN))
		theme_main.set_stylebox("disabled",type,style(Color("#101518")))
	theme_main.set_stylebox("normal","LineEdit",style(Color("#090c0e"),EDGE,4))
	theme_main.set_stylebox("panel","PanelContainer",style(PANEL,EDGE,10))
	theme = theme_main
	add_child(stack)
	stack.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	stack.add_theme_constant_override("separation",0)
	header = row(surface(stack,10),10)
	button(header,"菜单",in_game)
	for i in 3:
		tabs.append(button(header,["1  轨道","2  天球","3  近距"][i],func(): set_mode(i)))
	local_buttons.append(button(header,"列表 Tab",toggle_list))
	manual_button = button(header,"机动",maneuver)
	local_buttons.append(manual_button)
	quick_button = button(header,"快捷机动",open_quick)
	local_buttons.append(button(header,"事件",show_events))
	local_buttons.append(button(header,"Pro F2",toggle_pro))
	local_buttons.append(button(header,"终端 F3",toggle_terminal))
	status = label(header,"",TEXT,15)
	expand(status)
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	status.clip_text = true
	button(header,"帮助",help)
	var content := row(stack,0)
	content.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var left := VBoxContainer.new()
	expand(left)
	left.add_theme_constant_override("separation",0)
	content.add_child(left)
	field.model = model
	var map_row := row(left,0)
	map_row.size_flags_vertical = Control.SIZE_EXPAND_FILL
	map_row.add_child(expand(field))
	map_row.add_child(planning_space)
	planning_space.custom_minimum_size.x = 555
	planning_space.hide()
	field.planner = planner
	field.edited.connect(field_edited)
	field.picked.connect(func(id): action("select",id))
	field.actions.connect(roster.popup_actions)
	field.aimed.connect(console.point_direction)
	field.cursor_changed.connect(cursor_changed)
	map_panel = surface(field,10,Color("#101518ea"))
	map_panel.position = Vector2(14,14)
	map_panel.custom_minimum_size.x = 188
	map_panel.add_child(tools)
	tools.add_theme_constant_override("separation",7)
	nav = row(field)
	nav.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	nav.offset_left = -151
	nav.offset_top = 158
	nav.offset_right = -14
	nav.offset_bottom = 188
	expand(button(nav,"全景 H",func(): travel("all")))
	expand(button(nav,"定位 F",field.locate))
	toast = label(field,"",AMBER,14)
	toast.mouse_filter = Control.MOUSE_FILTER_IGNORE
	toast.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	toast.offset_left = -310
	toast.offset_right = 310
	toast.offset_top = -92
	toast.offset_bottom = -58
	toast.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	toast.clip_text = true
	toast.add_theme_stylebox_override("normal",style(PANEL,EDGE,5))
	toast.visible = false
	side = surface(content,13)
	side.custom_minimum_size = Vector2(292,0)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	side.add_child(scroll)
	scroll.add_child(sidebar)
	expand(sidebar)
	sidebar.add_theme_constant_override("separation",6)
	surface(left,7).add_child(footer)
	footer.add_theme_constant_override("separation",10)
	add_child(dialog)
	dialog.title = "确认实况机动"
	dialog.ok_button_text = "确认执行"
	dialog.cancel_button_text = "取消"
	dialog.confirmed.connect(func(): model.confirm(confirm_token))
	model.notice.connect(notify)
	model.changed.connect(defer_rebuild)
	feed.snapshot.connect(live_update)
	feed.forecast_changed.connect(live_update)
	feed.message.connect(feedback)
	role_line = label(field,"",TEXT,14)
	role_line.position = Vector2(18,14)
	role_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	read_line = label(field,"",CYAN,14)
	read_line.position = Vector2(18,42)
	read_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(roster)
	roster.setup(self)
	roster.hide()
	add_child(planner)
	planner.setup(feed)
	planner.take_control.connect(func(id): action("pilot",id))
	planner.handles_changed.connect(field.overlay.queue_redraw)
	planner.locate_node.connect(field.locate_node)
	planner.visibility_changed.connect(func():
		planning_space.visible = planner.visible and model.mode==0
		field.overlay.queue_redraw())
	planner.notice.connect(notify)
	planner.preview_changed.connect(draft_changed)
	planner.scrub.connect(func(t,edge): timeline.pin(t,edge,"draft" if not model.review.draft.is_empty() else "base"))
	planner.hide()
	add_child(console)
	console.configure(func(payload): return feed.command("console",payload),action,func(): return not model.review.event_frame.is_empty())
	console.hide()
	add_child(menu)
	menu.setup(self)
	add_child(benchmark)
	benchmark.setup(self)
	add_child(steps)
	steps.setup(self)
	add_child(pause_menu)
	pause_menu.ok_button_text = "返回本局"
	pause_menu.add_button("重开",true,"restart")
	pause_menu.add_button("回到菜单",true,"menu")
	pause_menu.add_button("设置",true,"options")
	pause_menu.custom_action.connect(func(key):
		pause_menu.hide()
		if key=="restart": enter(scene_id)
		elif key=="menu": return_menu()
		elif key=="options": settings())
	pause_menu.confirmed.connect(func():
		if was_playing:
			pause_flight())
	var args := OS.get_cmdline_user_args()
	var port := int(args[0]) if args.size() else 8788
	if port>0 and port<=65535:
		dashboard = "ws://127.0.0.1:%d/ws"%port
	timeline.setup(self)
	stack.hide()
	print("CDE2 flight ready")


func return_menu() -> void:
	steps.reset()
	benchmark.reset()
	loading = 0
	got_state = false
	display_dirty = false
	toast.hide()
	feed.url = ""
	feed.close()
	feed.scene = ""
	field.cameras.clear()
	field.history.clear()
	field.current_view = ""
	roster.hide()
	roster.search.clear()
	roster.context.hide()
	roster.choices.hide()
	planner.reset()
	planner.hide()
	console.reset()
	console.hide()
	model.playing = false
	model.mode = 0
	model.port_view = false
	model.edit_pose = false
	model.previous_ref = ""
	model.inertial = false
	model.grid = true
	dialog.hide()
	drawer = ""
	stack.hide()
	menu.show()
	menu.result.text = ""


func enter(id: String, run_trial := false) -> void:
	return_menu()
	var scene: Dictionary = menu.lookup(id)
	if (id!="live" and scene.is_empty()) or (run_trial and not scene.has("benchmark")):
		menu.result.text = "未找到指定的关卡或交会基准。"
		return
	scene_id = id
	model.live = id=="live" or scene.source=="rail"
	if id=="live":
		feed.url = dashboard
	elif model.live:
		var port := OS.get_environment("CDE2_FLIGHT_PORT").to_int()
		if port==0:
			menu.result.text = "需要从 Operator 启动本机场景"
			return
		feed.scene = id
		feed.url = "ws://127.0.0.1:%d/flight"%port
	if run_trial:
		benchmark.begin(scene)
	field.show_guide_switch = not run_trial
	field.set_guides(0)
	header.visible = not benchmark.visible
	header.get_parent().custom_minimum_size.y = 56 if benchmark.visible else 0
	footer.get_parent().visible = not benchmark.visible
	menu.hide()
	stack.show()
	feed.reconnect_at = 0
	if model.live:
		model.offset = 0
		model.delta = 20
		model.burn = Vector3.UP
		model.horizon = 7200
		loading = Time.get_ticks_msec()+15000
	else:
		model.configure_practice(scene)
		field.home()
	if run_trial:
		# Keep the same viewport size and telemetry controls from the loading
		# screen through the final close-up. No layout work at camera cuts.
		for c in [sidebar,tools,footer]:
			clear(c)
		parts.clear()
		map_panel.hide()
		nav.hide()
		side.show()
		role_line.show()
		read_line.show()
		timeline.dock(sidebar)
		field.home()
	rebuild()


func ask_live() -> void:
	var prompt := ConfirmationDialog.new()
	add_child(prompt)
	prompt.title = "连接 Dashboard 实况"
	prompt.dialog_text = "暂停、时间倍率、预测设置与已确认的机动会影响共享仿真。\n断开只关闭显示客户端。"
	prompt.ok_button_text = "连接实况"
	prompt.confirmed.connect(enter.bind("live"))
	prompt.close_requested.connect(prompt.queue_free)
	prompt.popup_centered()


func in_game() -> void:
	was_playing = (model.local() and not model.paused()) or model.playing
	if was_playing:
		pause_flight()
	pause_menu.title = "本局"
	pause_menu.dialog_text = "共享仿真将继续运行" if scene_id=="live" else "已请求暂停 · 重开将按原种子重新部署"
	pause_menu.popup_centered(Vector2i(465,165))


func settings() -> void:
	var box := AcceptDialog.new()
	add_child(box)
	box.title = "设置"
	var body := VBoxContainer.new()
	box.add_child(body)
	for key in ["instant","density"]:
		var toggle := CheckButton.new()
		toggle.text = "减少动效" if key=="instant" else "更多标签"
		toggle.button_pressed = field.get(key)
		toggle.toggled.connect(func(v): field.set(key,v); field.refresh())
		body.add_child(toggle)
	var r := row(body)
	expand(label(r,"镜头灵敏度"))
	spin(r,"sensitivity",field.sensitivity,.2,3,.1,func(x): field.sensitivity=x)
	r = row(body)
	expand(label(r,"界面字体"))
	spin(r,"size",theme.default_font_size,13,18,1,func(x): theme.default_font_size=int(x))
	box.confirmed.connect(box.queue_free)
	box.popup_centered(Vector2i(340,240))


func notify(value: String) -> void:
	toast.text = value
	toast.visible = true
	until = Time.get_ticks_msec()+4200


func live_update() -> void:
	if model.live:
		if feed.frame.get("origin_changed",false):
			field.node_hits.clear()
			field.near.pick_paths.clear()
			if field.grabbed=="time":
				field.grabbed = ""
		if feed.ready and field.focus!="" and not feed.slots.has(field.focus):
			field.home()
			notify("原聚焦对象已离开本局")
		if feed.ready and not got_state:
			got_state = true
			loading = 0
			if model.local():
				var scene: Dictionary = feed.info.scene
				var pilot: String = scene.get("pilot","")
				var target: String = scene.get("target","")
				if pilot!="":
					action("pilot",pilot)
					action("select",pilot)
				if target!="":
					action("target",target)
				if pilot!="" and benchmark.state=="idle":
					notify("已接管 %s · 按 3 查看近距，按 Tab 切换航天器"%pilot)
			field.home()
			defer_rebuild()
		if model.local():
			display_dirty = true
		else:
			field.refresh()


func defer_rebuild() -> void:
	if last_instance!=model.instance:
		last_instance = model.instance
		field.cameras.clear()
		if model.live:
			field.home()
	if not redrawing:
		redrawing = true
		rebuild.call_deferred()


func set_mode(index: int) -> void:
	if model.port_view:
		field.external()
	model.mode = index
	model.playing = false
	model.edit_pose = index==1
	if benchmark.visible:
		current_control = control_kind()
		field.home(benchmark.plan.pair_zoom,false)
		display_dirty = true
		return
	drawer = ""
	roster.hide()
	planner.hide()
	rebuild()


func travel(place: String) -> void:
	if model.mode!=0:
		set_mode(0)
	field.go_to(place)


func destinations() -> void:
	var r := row(tools)
	expand(button(r,"全景",func(): travel("all")))
	if not model.live:
		expand(button(r,"地月",func(): travel("earth")))
	expand(button(r,"轨道",func(): travel("orbit")))
	if not model.live or model.pair_ready():
		expand(button(r,"双船",func(): travel("pair")))


func field_edited() -> void:
	if current_control != control_kind():
		defer_rebuild()
	else:
		update_values()
		field.refresh()


func control_kind() -> String:
	return "%d:%s:%s:%s" % [model.mode,model.live,model.edit_pose,model.port_view]


func clear(container: Node) -> void:
	for child in container.get_children():
		container.remove_child(child)
		child.queue_free()


func rebuild() -> void:
	redrawing = false
	if not stack.visible:
		return
	current_control = control_kind()
	if benchmark.visible:
		update_values()
		return
	for c in [sidebar,tools,footer]:
		clear(c)
	parts.clear()
	for i in 3:
		paint(tabs[i],model.mode==i)
	for i in local_buttons.size():
		local_buttons[i].visible = model.live and (i<3 or model.local())
	manual_button.text = "手动机动" if model.local() else "机动"
	quick_button.visible = model.local()
	map_panel.visible = not model.live
	role_line.visible = model.live
	read_line.visible = model.live
	nav.visible = model.mode!=1 and not benchmark.visible
	side.visible = not model.live or model.mode==2 or drawer!=""
	field.switch_view()
	if not model.live:
		if model.mode!=2:
			destinations()
			label(tools,"轨道练习   /   "+model.practice_names[0],DIM,14)
			for id in ["moon","earth"]:
				button(tools,"月球" if id=="moon" else "地球",func(): model.set_selection("",id))
			button(tools,"惯性 XYZ" if model.inertial else "轨道 RTN",toggle_axes)
		if model.mode==2:
			dock_controls()
		elif model.mode==0:
			edit_controls()
		else:
			label(sidebar,"天球定向",TEXT,18)
			note(sidebar,"advice","单击任意方向设置舰首。拖动环视，F 定位舰首。")
			button(sidebar,"对准接口",func(): model.angles=Vector3.ZERO; field.refresh())
	elif model.mode==2:
		dock_controls()
	elif drawer=="burn":
		edit_controls()
	if model.live:
		roster.refresh()
		timeline.build(footer)
		console.visible = model.local()
		context_console()
	else:
		flight_footer()
	map_panel.reset_size()
	update_values()
	field.refresh()


func toggle_grid() -> void:
	model.grid = not model.grid
	rebuild()


func toggle_axes() -> void:
	model.inertial = not model.inertial
	rebuild()


func toggle_list() -> void:
	roster.visible = not roster.visible
	if roster.visible:
		planner.hide()
		roster.refresh()


func action(kind: String,id: String) -> void:
	if id!="" and not feed.slots.has(id):
		notify("对象已离开本局")
		return
	if benchmark.visible:
		model.role(kind,id)
		display_dirty = true
		return
	if kind=="focus":
		if model.mode!=0:
			set_mode(0)
		field.focus_on(id)
	elif kind=="plan":
		open_quick(id)
	else:
		if kind=="pilot" and model.pilot!=id:
			toast.hide()
			if not (planner.visible and planner.quick and planner.pilot==id):
				planner.reset()
			drawer = ""
		model.role(kind,id)
		if kind=="track" and model.review.watched.has(id) and not model.is_ship(id):
			if model.mode!=0:
				set_mode(0)
			field.frame_orbit(id)
		if kind in ["pilot","target"] and model.mode==2:
			field.home()
		if kind=="pilot" and side.visible and model.mode==0:
			defer_rebuild()
		timeline.update()
		if kind=="reference" and model.local():
			planner.set_view_reference(id)
		roster.update_details()
		context_console()
	field.refresh()


func context_console() -> void:
	if model.local() and feed.ready:
		var id: String = model.selected if model.selected!="" else model.pilot
		console.context(feed.order,id,model.pilot,model.reference,model.primary(id))


func toggle_pro() -> void:
	if model.local():
		roster.hide()
		planner.hide()
		context_console()
		console.toggle_pro()


func toggle_terminal() -> void:
	if model.local():
		console.toggle_terminal()


func maneuver() -> void:
	if model.local():
		open_plan("")
	else:
		drawer = "burn" if drawer=="" else ""
		if model.mode!=0:
			model.mode = 0
			model.edit_pose = false
		rebuild()


func open_quick(other := "") -> void:
	if not model.local() or not feed.ready:
		return
	if model.mode!=0:
		set_mode(0)
	roster.hide()
	toast.hide()
	var source: String = model.pilot
	var target: String = model.partner
	if source=="":
		source = other if other!="" else model.selected
	elif other!="" and other!=source:
		target = other
	elif target=="" and model.selected!=source:
		target = model.selected
	planner.watch_ids = model.forecast_ids(field.focus)
	planner.open_quick(source,target,model.reference,model.review.pinned)


func open_plan(other: String) -> void:
	if other!="":
		open_quick(other)
		return
	if not model.local() or not feed.ready:
		return
	var id: String = model.pilot
	if id=="":
		notify("手动机动需要接管本船。请在列表中选船，点击「接管航天器」。")
		if not roster.visible:
			toggle_list()
		return
	if model.mode!=0:
		set_mode(0)
	roster.hide()
	planner.watch_ids = model.forecast_ids(field.focus)
	planner.open_manual(id,model.primary(id),model.reference,model.review.pinned)


func draft_changed(paths: Dictionary,nodes: Array) -> void:
	field.node_hits.clear()
	model.review.draft = paths
	model.review.nodes = nodes
	model.refresh_track()
	field.refresh()
	cursor_changed()


func cursor_changed() -> void:
	if not stack.visible or not model.live:
		return
	timeline.update()
	field.overlay.queue_redraw()
	if model.local():
		var id: String = planner.preview_id if model.review.branch=="draft" else ""
		console.preview(id,model.review.time(),model.review.side,model.review.nodes)


func readout(id: String,anchor: String) -> String:
	return timeline.readout(id,anchor)


func show_events() -> void:
	timeline.events()


func edit_controls() -> void:
	if not model.live:
		label(sidebar,"FLIGHT PLAN      /      N01",DIM,12)
	label(sidebar,"脉冲机动" if model.live else "节点 01  /  月轨变轨",TEXT,18)
	if model.live:
		var bodies: Array = feed.order.filter(func(id): return feed.bodies[id].get("m",0)>0)
		label(sidebar,"机动参考天体",DIM)
		options(sidebar,"burn_ref",bodies,bodies.find(model.burn_reference),func(i): model.burn_reference=bodies[i]; model.invalidate())
		var r := row(sidebar)
		expand(label(r,"节点偏移  /  s"))
		spin(r,"offset",model.offset,0,86400,1,change_time)
	divider(sidebar)
	label(sidebar,"目标船姿 · 仅显示" if model.edit_pose else "方向草稿   /   Δv",CYAN if model.edit_pose else AMBER,13)
	for i in 3:
		var dv: bool = i==2 and not model.edit_pose
		var l := row(sidebar)
		label(l,"Δv" if dv else ["方位","仰角","滚转"][i],DIM,13)
		var low := 0 if dv else -90 if i==1 else -180
		var high := (100000 if model.live else 245) if dv else 90 if i==1 else 180
		var cb := func(x): change_angle(i,x)
		var slider := HSlider.new()
		slider.min_value = low
		slider.max_value = minf(high,500)
		slider.step = .1
		slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		l.add_child(slider)
		expand(slider)
		slider.value_changed.connect(cb)
		parts["slider%d"%i] = slider
		spin(l,"angle%d"%i,0,low,high,.01,cb)
		label(l,"m/s" if dv else "°",DIM,12)
	var names := ["+Y","+X","+Z","−Y","−X","−Z"] if model.inertial else ["顺轨","径向外","法向","逆轨","径向内","负法向"]
	for j in 2:
		var line := row(sidebar)
		for i in 3:
			var axis: int = [1,0,2][i]
			expand(button(line,names[i+j*3],func():
				model.set_direction(model.axes()[axis]*(1 if j==0 else -1))
				if model.mode==1:
					field.locate()
				field_edited()))
	if not model.live:
		button(sidebar,"将船首对准 Δv",align_ship,true)
	divider(sidebar)
	metric(sidebar,"angle_gap","船首与 Δv 夹角",TEXT,true)
	metric(sidebar,"components","R / T / N",AMBER)
	metric(sidebar,"orientation","目标方位 / 仰角",CYAN)
	if model.live:
		metric(sidebar,"range","距参考体")
		metric(sidebar,"speed","相对速度")
		var line := row(sidebar)
		expand(label(line,"预测时长 / s",DIM,13))
		spin(line,"horizon",model.horizon,60,604800,60,func(x): model.horizon=x)
		var cmds := row(sidebar)
		expand(button(cmds,"请求预测",forecast))
		expand(button(cmds,"创建飞船",spawn_dialog))
		var plan_row := row(sidebar)
		parts.preview = expand(button(plan_row,"预览实况机动",model.request_preview))
		parts.confirm = expand(button(plan_row,"确认执行…",ask_confirm,true))
		note(sidebar,"advice","")
	else:
		metric(sidebar,"pe","近月点高度")
		metric(sidebar,"ap","远月点高度")
		note(sidebar,"advice","滚轮连续缩放，Shift 加速，F 看双船。\n在天球单击指定舰首。")
	if not model.live:
		button(sidebar,"查看目标朝向参数",show_parameters)


func change_angle(i: int, value: float) -> void:
	if i==2 and not model.edit_pose:
		model.delta = value
		model.invalidate()
		model.refresh_example()
	else:
		var a: Vector3 = model.current_angles()
		a[i] = value
		model.set_angles(a)
	field_edited()


func align_ship() -> void:
	if model.delta<=0 or model.burn_world().is_zero_approx():
		notify("当前没有有效机动方向")
		return
	var old: bool = model.edit_pose
	model.edit_pose = true
	model.set_direction(model.burn_world())
	model.edit_pose = old
	field_edited()
	notify("船首已一次性对准 Δv")


func dock_controls() -> void:
	if model.live:
		timeline.dock(sidebar)
		return
	label(tools,"PROXIMITY   /   03",DIM,11)
	label(tools,"%s  →  %s  %s"%[model.practice_names[0],model.practice_names[1],model.practice_port],TEXT,17)
	var switcher := row(tools)
	for i in 2:
		expand(button(switcher,["接口相机","外部观察"][i],func():
			if i==0:
				model.port_view = true
				field.zoom = 1.0
			else:
				field.external()
				field.go_to("pair")
			rebuild(),model.port_view==(i==0)))
	for j in 2:
		var r := row(tools)
		for k in 2:
			var i := j*2+k
			expand(button(r,["20 m","2 m","20 cm","1 cm"][i],func():
				model.playing = false
				model.center.z += [20,2,.2,.01][i]-model.tip().z
				field_edited()))
	button(tools,"侧看接口间隙",func(): field.go_to("port"))
	label(sidebar,"目标接口坐标  /  "+model.practice_port,TEXT,17)
	metric(sidebar,"distance","轴向间隙 Z",CYAN,true)
	metric(sidebar,"dx","左右偏移 X")
	metric(sidebar,"dy","上下偏移 Y")
	metric(sidebar,"tilt","接口轴线偏差")
	metric(sidebar,"centers","船心间距")
	divider(sidebar)
	var step_row := row(sidebar)
	label(step_row,"位置微调",CYAN,14)
	var steps := [1.0,.1,.01,.001]
	options(step_row,"step",["1 m","10 cm","1 cm","1 mm"],steps.find(model.step),func(i): model.step=steps[i])
	var directions := [Vector3.FORWARD,Vector3.UP,Vector3.BACK,Vector3.LEFT,Vector3.DOWN,Vector3.RIGHT]
	for j in 2:
		var r := row(sidebar)
		for k in 3:
			var i := 3*j+k
			expand(button(r,["靠近 W","↑ 上","退开 S","← 左","↓ 下","右 →"][i],func(): translate_ship(directions[i]),i==0 or i==2))
	button(sidebar,"横向居中  X / Y",func():
		var d: Vector3 = model.tip()
		model.center -= Vector3(d.x,d.y,0)
		field_edited())
	divider(sidebar)
	for i in 3:
		var r := row(sidebar)
		expand(label(r,["偏航","俯仰","滚转"][i]+"  /  °",AMBER,13))
		var limit := 90 if i==1 else 180
		spin(r,"dock%d"%i,model.angles[i],-limit,limit,.05,func(x): model.angles[i]=x; field_edited())
	button(sidebar,"对齐接口轴与滚转",func(): model.angles=Vector3.ZERO; field_edited(),true)
	var velocities := [-.02,0.0,.002,.01,.05,.25]
	var line := row(sidebar)
	label(line,"闭合 mm/s",DIM,13)
	options(line,"rate",["−20","0","2","10","50","250"],rate_index(),func(i): model.velocity.z=-velocities[i]; field_edited())
	button(sidebar,"匹配速度",func(): model.velocity=Vector3.ZERO; model.playing=false; field_edited())
	note(sidebar,"advice","",DIM)


func rate_index() -> int:
	var values := [-.02,0.0,.002,.01,.05,.25]
	for i in values.size():
		if is_equal_approx(-model.velocity.z,values[i]):
			return i
	return 1


func translate_ship(dir: Vector3) -> void:
	var step: Vector3 = dir*model.step
	if step.z<0:
		step.z = maxf(step.z,-maxf(0,model.tip().z))
	model.center += step
	field_edited()


func exercise_reset() -> void:
	model.reset_practice()
	field.home()
	rebuild()


func flight_footer() -> void:
	if model.mode!=2:
		label(footer,"节点 +s",DIM,13)
		var slider := HSlider.new()
		slider.max_value = 3600
		slider.step = 1
		slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		footer.add_child(slider)
		expand(slider)
		slider.value_changed.connect(change_time)
		parts.timeline = slider
		spin(footer,"delay",model.offset,0,3600,1,change_time)
		button(footer,"天球定向  2" if model.mode==0 else "轨道地图  1",func(): set_mode(1-model.mode))
	else:
		parts.dock_time = label(footer,"",CYAN)
		expand(parts.dock_time)
		if not model.live:
			parts.play = button(footer,"播放",pause_flight,true)
			button(footer,"重置",exercise_reset)
	button(footer,"−",func(): field.magnify(.8))
	button(footer,"＋",func(): field.magnify(1.25))


func change_time(x: float) -> void:
	model.offset = x
	model.invalidate()
	model.refresh_example()
	field_edited()


func pause_flight() -> void:
	if model.live:
		model.invalidate()
		feed.command("runtime_timing",{"paused":not model.paused()})
	elif model.mode==2:
		model.playing = not model.playing
		field_edited()


func distance_text(value: float) -> String:
	if not feed.metric:
		return "%.4f u"%value
	if value<1:
		return "%.2f mm"%(value*1000)
	return "%.2f m"%value if value<1000 else "%.2f km"%(value/1000)


func update_values() -> void:
	if current_control != control_kind() or redrawing:
		return
	if benchmark.visible:
		timeline.update()
		timeline.update_dock()
		return
	if model.live:
		var rate := "%.1f×"%feed.timing.get("time_scale",1)
		if feed.timing.get("throttled",false):
			rate = "目标 %s  当前约 %.1f×"%[rate,feed.timing.effective_time_scale]
		status.text = ("T+%.2f s  %s"%[feed.clock,"暂停" if model.paused() else rate]) if feed.ready else "等待数据…"
		timeline.update()
		if model.mode==2:
			timeline.update_dock()
			return
		if drawer=="":
			return
	else:
		status.text = menu.lookup(scene_id).get("title","")
		if model.mode==1:
			return
	if model.mode == 2:
		update_docking()
		return
	var ang: Vector3 = model.current_angles()
	for i in 3:
		var v: float = model.delta if i==2 and not model.edit_pose else ang[i]
		parts["slider%d"%i].set_value_no_signal(v)
		parts["angle%d"%i].set_value_no_signal(v)
	if not model.live:
		parts.timeline.set_value_no_signal(model.offset)
		parts.delay.set_value_no_signal(model.offset)
	var pose: Vector3 = Geo.angles(model.axes(),model.body())
	if model.live:
		parts.angle_gap.get_parent().hide()
		parts.orientation.get_parent().hide()
	parts.orientation.text = "%+.1f°   %+.1f°"%[pose.x,pose.y]
	var rv: Vector3 = model.delta*model.burn
	parts.components.text = "%+.1f  %+.1f  %+.1f"%[rv.x,rv.y,rv.z]
	parts.angle_gap.text = "—" if model.delta==0 or model.burn_world().is_zero_approx() else "%.2f°"%rad_to_deg((-model.body().z).angle_to(model.burn_world()))
	if model.live:
		parts.range.text = distance_text(feed.relative(model.selected,model.reference).length())
		parts.speed.text = distance_text(feed.relative(model.selected,model.reference,true).length())+"/s"
		parts.preview.disabled = not model.can_plan() or not model.paused() or not model.preview_id.is_empty() or not model.commit_id.is_empty()
		parts.confirm.disabled = not model.can_confirm()
		parts.advice.text = "请选动态飞船、引力参考体与支持机动的实况。" if not model.can_plan() else ("暂停实况后可预览脉冲。" if not model.paused() else ("预览就绪 · 以节点前状态定向" if model.can_confirm() else "方向按当前 RTN 示意，预览后更新。"))
		parts.advice.text += "  "+model.fuel
	else:
		parts.pe.text = "%.1f km"%(model.example.pe/1000)
		parts.ap.text = "%.1f km"%(model.example.ap/1000)


func update_docking() -> void:
	var p: Vector3 = model.tip()
	parts.distance.text = "%.1f mm"%(p.z*1000) if absf(p.z)<1 else "%.3f m"%p.z
	parts.dx.text = "%+.1f mm"%(p.x*1000)
	parts.dy.text = "%+.1f mm"%(p.y*1000)
	parts.tilt.text = "%.2f°"%rad_to_deg(Vector3.BACK.angle_to(model.dock_body().z))
	parts.centers.text = "%.4f m"%(model.center+Vector3.BACK*5.5).length()
	for i in 3:
		parts["dock%d"%i].set_value_no_signal(model.angles[i])
	parts.rate.select(rate_index())
	parts.play.text = "暂停" if model.playing else "播放"
	parts.play.disabled = p.z<=.000001 and model.velocity.z<=0
	parts.advice.text = "已到达接口平面 · 未锁定" if p.z<=.000001 else "练习仅改变局部状态，不写入实况。"
	var eta := "%.1f s"%(-p.z/model.velocity.z) if model.velocity.z<0 and p.z>0 else "—"
	parts.dock_time.text = "+%.1f s    闭合 %+.1f mm/s    横移 %+.1f / %+.1f mm/s    距平面 %s"%[model.elapsed,-model.velocity.z*1000,model.velocity.x*1000,model.velocity.y*1000,eta]


func forecast() -> void:
	if not feed.ready:
		notify("请先连接实况")
		return
	var ids: Array = model.review.watched.keys()
	for id in [model.selected,model.reference,model.pilot,model.partner]:
		if feed.slots.has(id) and not ids.has(id):
			ids.append(id)
	var params := {"future_horizon":model.horizon,"future_samples":720,
		"future_every":maxf(1,model.horizon/24.0),"future_max_points":24000,
		"future_priority_indices":ids.map(func(k): return int(feed.bodies[k].idx))}
	if feed.info.has("sim_core_protocol"):
		params.merge({"future_mode":"adaptive_turns","future_turns":1.25,
			"future_priority_body_ids":ids,"reference_body_id":model.reference})
	feed.command("future_settings",params)
	notify("已请求所选对象的预测 · 设置与 Web 共用")


func feedback(packet: Dictionary) -> void:
	if packet.get("type")=="flight.error":
		menu.result.text = str(packet.error)
	if packet.get("type")=="console":
		console.receive(packet)
	if model.local() and packet.get("type") in ["maneuver_state","runtime_timing","maneuver_event","flight.event"]:
		display_dirty = true
	elif packet.get("type") in ["maneuver_state","runtime_timing"]:
		field.refresh()
	if packet.get("type") in ["add_body_result","sim_core_ack"] and packet.get("command","add_body")=="add_body" and packet.get("ok",false):
		notify("已创建飞船 · 从观察对象中选择")


func spawn_dialog() -> void:
	if not feed.ready or not feed.metric:
		notify("当前数据缺少米制单位，请使用物理轨道场景")
		return
	var id: String = model.reference
	if not feed.bodies.has(id):
		notify("请先设置参考天体")
		return
	var gm: float = float(feed.info.get("G",0))*float(feed.bodies[id].m)*pow(feed.scale,3)
	if gm<=0:
		notify("请先选择有引力的参考星体")
		return
	var anchor: String = model.instance
	var panel := ConfirmationDialog.new()
	panel.title = "创建实况飞船 · "+model.label(id)
	panel.ok_button_text = "创建飞船"
	panel.cancel_button_text = "取消"
	var box := VBoxContainer.new()
	panel.add_child(box)
	label(box,"相对参考体 +X 放置，沿 +Y 注入圆轨道速度。",DIM)
	var name_edit := LineEdit.new()
	name_edit.text = "ship-%d"%Time.get_ticks_msec()
	box.add_child(name_edit)
	label(box,"距参考体中心 / km")
	var dist := SpinBox.new()
	dist.max_value = 1e10
	dist.min_value = maxf(.001,(model.radius(id)+10)*.001)
	dist.value = maxf(dist.min_value*1.1,100)
	dist.step = .001
	box.add_child(dist)
	add_child(panel)
	panel.confirmed.connect(func():
		if anchor!=model.instance or not feed.ready or not feed.bodies.has(id):
			notify("实况已变化，请重新创建")
			return
		var r := dist.value*1000
		var title := name_edit.text.strip_edges()
		var radius_scale: float = feed.info.get("radius_scale",1.0)/float(feed.info.get("position_scale",1.0))
		feed.command("add_body",{"group":"ship","body_id":title,"display_name":title,"frame_mode":"reference",
			"frame_body_id":id,"frame_idx":int(feed.bodies[id].idx),"radius":5.5*radius_scale/feed.scale,
			"x":r/feed.scale,"y":0,"z":0,"vx":0,"vy":sqrt(gm/r)/feed.scale,"vz":0})
		notify("已发送创建请求"))
	panel.visibility_changed.connect(func():
		if not panel.visible:
			panel.queue_free())
	panel.popup_centered(Vector2i(435,230))


func ask_confirm() -> void:
	if not model.can_confirm():
		return
	confirm_token = model.token
	dialog.dialog_text = "%s  ·  参考 %s\n生效时刻 %.3f s，偏移 %.2f s\n脉冲 Δv %.3f m/s，Isp 300 s\n确认后将提交至当前实况。" % [model.label(model.pilot),model.label(model.burn_reference),model.preview_epoch,model.offset,model.delta]
	dialog.popup_centered(Vector2i(430,215))


func popup(title: String, value: String) -> void:
	var box := AcceptDialog.new()
	add_child(box)
	box.title = title
	box.dialog_text = value
	box.ok_button_text = "关闭"
	box.confirmed.connect(box.queue_free)
	box.canceled.connect(box.queue_free)
	box.popup_centered(Vector2i(565,300))


func show_parameters() -> void:
	var q: Quaternion = model.body().get_rotation_quaternion()
	popup("目标朝向 · 当前窗口本地参数","target_orientation   /   scene_inertial\n\nq_xyzw    [%.7f, %.7f, %.7f, %.7f]\n\n船首  %s\n舱顶  %s\n\n调整目标船姿不会提交机动或更改燃料。"%[q.x,q.y,q.z,q.w,str(-model.body().z),str(model.body().y)])


func help() -> void:
	popup("操作说明","1 轨道    2 天球    3 近距    Tab 对象列表    F 聚焦    H 全景\nR 参考系    T 比较    G 格网    空格 暂停或继续    Esc 返回\n单击选中，双击聚焦。右键松开打开菜单，拖动平移。\n勾选轨迹后沿线滑动预览，单击固定，方向键微调。\n在列表中接管后，天球单击指定舰首，拖动环视。\n本机快捷机动可分别搜索本船与目标。手动机动先接管本船。\n拖动节点时钟改时间，拖彩色手柄改 Δv，Shift 精调，Esc 撤销。\n步进会推进本局，回放时空格暂停，Esc 跳到结果。\n本机场景 F2 打开数据，F3 打开命令行。\n月轨教学 W / S 进退，方向键平移，到达平面后停止。")


func _input(e: InputEvent) -> void:
	if steps.visible and e is InputEventKey:
		if e.pressed and not e.echo:
			if e.keycode==KEY_ESCAPE:
				steps.stop()
			elif e.keycode==KEY_SPACE:
				steps.toggle_playback()
		get_viewport().set_input_as_handled()
		return
	if benchmark.state!="idle":
		if e is InputEventKey and e.pressed and e.keycode==KEY_ESCAPE:
			return_menu()
		if e is InputEventKey:
			get_viewport().set_input_as_handled()
		return
	if not e is InputEventKey or not e.pressed:
		return
	if menu.visible:
		match e.keycode:
			KEY_UP: menu.choose(menu.index-1)
			KEY_DOWN: menu.choose(menu.index+1)
			KEY_ENTER,KEY_KP_ENTER: menu.launch()
			_: return
		get_viewport().set_input_as_handled()
		return
	if e.keycode==KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		if planner.visible and planner.handles and planner.handles.active_axis>=0:
			field.gizmo.finish(true)
			field.grabbed = ""
			if planner.handles.active_axis>=0:
				planner.handles.finish_drag(true)
			return
		if console.visible and console.dismiss():
			return
		if planner.visible:
			planner.close()
		elif roster.visible:
			roster.hide()
		elif drawer!="":
			drawer = ""
			rebuild()
		elif is_finite(model.review.time()) or not model.review.event_frame.is_empty():
			timeline.current()
		elif model.mode!=0:
			set_mode(0)
		else:
			in_game()
		return
	var owner = get_viewport().gui_get_focus_owner()
	if owner is LineEdit or owner is TextEdit:
		return
	if e.keycode==KEY_TAB and model.live:
		toggle_list()
		get_viewport().set_input_as_handled()


func _unhandled_key_input(e: InputEvent) -> void:
	if benchmark.state!="idle":
		return
	if not e is InputEventKey or not e.pressed:
		return
	var owner = get_viewport().gui_get_focus_owner()
	if menu.visible or owner is LineEdit or owner is TextEdit:
		return
	if model.live and e.keycode in [KEY_LEFT,KEY_RIGHT]:
		timeline.nudge(1 if e.keycode==KEY_RIGHT else -1)
	elif e.keycode==KEY_F2: toggle_pro()
	elif e.keycode==KEY_F3: toggle_terminal()
	elif e.keycode==KEY_R and model.live: action("reference",model.selected)
	elif e.keycode==KEY_T and model.live: action("target",model.selected)
	elif e.keycode==KEY_BACKSPACE: field.previous_view()
	elif e.keycode in [KEY_1,KEY_2,KEY_3]:
		set_mode(e.keycode-KEY_1)
	elif e.keycode==KEY_H:
		travel("all")
	elif e.keycode==KEY_F:
		field.locate()
	elif e.keycode==KEY_G:
		toggle_grid()
	elif e.keycode==KEY_SPACE and not e.echo:
		pause_flight()
	elif model.mode==2 and not model.live:
		var keys := {KEY_W:Vector3.FORWARD,KEY_S:Vector3.BACK,KEY_LEFT:Vector3.LEFT,
			KEY_UP:Vector3.UP,KEY_RIGHT:Vector3.RIGHT,KEY_DOWN:Vector3.DOWN}
		if keys.has(e.keycode):
			translate_ship(keys[e.keycode])


func _process(delta: float) -> void:
	if menu.visible:
		return
	feed.poll()
	if not steps.visible:
		model.sync_tracks(field.focus)
	var now := Time.get_ticks_msec()
	if (loading>0 and now>loading) or (model.local() and feed.url==""):
		var error: String = menu.result.text
		return_menu()
		menu.result.text = error if error!="" else "连接中断或超时，已退出本局。选择场景可重试。"
		return
	benchmark.advance()
	if steps.visible:
		steps.advance(delta)
		return
	if toast.visible and now>=until:
		toast.visible = false
	var moving: bool = model.playing
	model.advance(delta)
	# Coalesce multiple packets in one poll into a single render. The
	# simulator, console, history and readouts always see feed.clock/rows.
	if model.local() and feed.ready and feed.motion.advance(Time.get_ticks_usec()):
		display_dirty = true
	if moving or display_dirty:
		display_dirty = false
		field.refresh()
	if moving or now-last_tick>=120:
		last_tick = now
		update_values()
		if roster.visible:
			roster.update_details()


func _exit_tree() -> void:
	if feed.socket:
		feed.socket.close()
