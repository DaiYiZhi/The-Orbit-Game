extends "res://flight/panels.gd"
const Model = preload("res://flight/model.gd")
const Field = preload("res://flight/field.gd")
const Geo = preload("res://flight/geometry.gd")
var model = Model.new()
var feed = model.feed
var session = model.session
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
var sky = field.sky
var engagement = preload("res://flight/engagement.gd").new()
var lanes = preload("res://flight/event_lanes.gd").new()
var dock_box := VBoxContainer.new()
var performance_box = preload("res://flight/ship_performance.gd").new()
var rail := BoxContainer.new()
var modules := VBoxContainer.new()
var rail_scroll := ScrollContainer.new()
var layers := {}
var opened := []
var ui_percent := 100
var quick_button: Button
var manual_button: Button
var stack := VBoxContainer.new()
var side: PanelContainer
var nav: PanelContainer
var point_system := OptionButton.new()
var overview: Button
var period_button: Button
var create_button: Button
var pause_menu := AcceptDialog.new()
var local_buttons := []
var role_line: Label
var read_line: Label
var display_dirty := false
var was_playing := false
var status: Label
var toast: Label
var until := 0
var redrawing := false
var last_tick := 0
var current_control := ""
var last_instance := ""


func canvas_for(pixels: Vector2i) -> Vector2i:
	# A 4K display has room for a 1920 × 1080 layout at 2×. Gradually
	# increase the working area as well as type and hit areas on the way.
	var fit := minf(pixels.x/1280.,pixels.y/720.)
	var factor := maxf(.96,1.+(fit-1.)*.5)*ui_percent/100.
	factor = minf(factor,minf(pixels.x/1190.,pixels.y/680.))
	return Vector2i(Vector2(pixels)/maxf(.01,factor))


func resize_canvas() -> void:
	var window := get_window()
	if window.size.x<1 or window.size.y<1:
		return
	var logical := canvas_for(window.size)
	if logical!=window.content_scale_size:
		window.content_scale_size = logical
	layout_rail()


func layout_rail() -> void:
	if not is_instance_valid(side):
		return
	var stacked: bool = size.x<1580. and planner.visible and side.visible
	rail.vertical = stacked
	rail.visible = planner.visible or side.visible
	side.custom_minimum_size.x = clampf(size.x*.18,332.,398.)
	side.size_flags_vertical = SIZE_EXPAND_FILL
	side.size_flags_stretch_ratio = .56 if stacked else 1.
	if engagement.is_node_ready():
		engagement.compact(stacked)
	planner.size_flags_vertical = SIZE_EXPAND_FILL
	field.overlay.queue_redraw()


func _ready() -> void:
	get_window().title = ProjectSettings.get_setting("application/config/name")
	get_window().min_size = Vector2i(960,540)
	get_window().size_changed.connect(func(): resize_canvas.call_deferred())
	resized.connect(layout_rail)
	resize_canvas()
	theme = flight_theme()
	add_child(stack)
	stack.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	stack.add_theme_constant_override("separation",5)
	header = row(surface(stack,8),6)
	var brand := button(header,"主菜单",in_game)
	brand.tooltip_text = get_window().title
	brand.add_theme_font_size_override("font_size",16)
	for item in [["sky","天球  2",CYAN],["dock","对接  3",CYAN],["engage","交战  4",AMBER]]:
		var key: String = item[0]
		var b = preload("res://flight/layer_key.gd").new()
		header.add_child(b)
		b.setup(key,item[1],item[2])
		if key=="sky":
			b.tooltip_text = "在主图叠加天球  ·  G 经纬网\nAlt 单击吸附并对准一次，Shift+Alt 单击持续对准\n拖动橙色目标环调整滚转，拖动中按 Shift 微调"
		b.pressed.connect(toggle_layer.bind(key))
		layers[key] = b
	var separator := VSeparator.new()
	header.add_child(separator)
	local_buttons.append(button(header,"名册 Tab",toggle_list))
	manual_button = button(header,"手动机动",open_plan)
	local_buttons.append(manual_button)
	quick_button = button(header,"快捷机动",open_quick)
	create_button = button(header,"创建飞船",spawn_dialog)
	local_buttons.append(button(header,"事件",show_events))
	local_buttons.append(button(header,"Pro F2",toggle_pro))
	local_buttons.append(button(header,"终端 F3",toggle_terminal))
	status = label(header,"",TEXT,15)
	expand(status)
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	status.clip_text = true
	button(header,"帮助",help)
	for c in header.get_children():
		if c is Button and not c in layers.values():
			flat_key(c)
	brand.add_theme_color_override("font_color",TEXT)
	var content := row(stack,8)
	content.size_flags_vertical = Control.SIZE_EXPAND_FILL
	field.model = model
	field.set_under_panels(not reduced_transparency)
	transparency_changed.connect(func(reduced): field.set_under_panels(not reduced))
	content.add_child(expand(field))
	field.near.visibility_changed.connect(sync_panel_map)
	sync_panel_map()
	field.planner = planner
	field.edited.connect(field_edited)
	field.picked.connect(func(id): action("select",id))
	field.actions.connect(roster.popup_actions)
	field.cursor_changed.connect(cursor_changed)
	nav = surface(field,4)
	nav.z_index = 1
	nav.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	nav.custom_minimum_size.x = 145.
	nav.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	nav.offset_left = -155
	nav.offset_right = -10
	nav.offset_top = 154
	nav.offset_bottom = 154
	var navigation := VBoxContainer.new()
	nav.add_child(navigation)
	var views := row(navigation,4)
	expand(button(views,"全景 H",func(): travel("all")))
	expand(button(views,"定位 F",field.locate))
	period_button = button(navigation,"预测周期",timeline.forecast)
	period_button.tooltip_text = "选择轨道圈数或预测秒数。选中飞船后可按圈设置。"
	period_button.hide()
	navigation.add_child(field.integrated_switch)
	navigation.add_child(field.guide_switch)
	var performance_key = preload("res://flight/layer_key.gd").new()
	navigation.add_child(performance_key)
	performance_key.setup("performance","本船性能",CYAN)
	performance_key.pressed.connect(toggle_layer.bind("performance"))
	layers["performance"] = performance_key
	field.integrated_switch.visibility_changed.connect(nav.reset_size)
	navigation.add_child(point_system)
	point_system.focus_mode = Control.FOCUS_NONE
	point_system.fit_to_longest_item = false
	point_system.clip_text = true
	point_system.tooltip_text = "拉格朗日点 · 选择天体对后可在主图或名册中聚焦、设为参考系"
	point_system.item_selected.connect(func(i): show_points(point_system.get_item_metadata(i)))
	point_system.hide()
	overview = button(navigation,"天体对取景",field.frame_system)
	overview.hide()
	feed.catalog.connect(list_systems)
	field.guide_switch.visibility_changed.connect(nav.reset_size)
	nav.reset_size()
	toast = label(field,"",AMBER,14)
	toast.mouse_filter = Control.MOUSE_FILTER_IGNORE
	toast.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	toast.anchor_left = .06
	toast.anchor_right = .94
	toast.offset_left = 0
	toast.offset_right = 0
	toast.offset_top = -92
	toast.offset_bottom = -58
	toast.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	toast.clip_text = true
	toast.add_theme_stylebox_override("normal",style(PANEL,EDGE,5))
	toast.visible = false
	content.add_child(rail)
	rail.add_theme_constant_override("separation",8)
	side = surface(rail,14)
	side.add_child(rail_scroll)
	rail_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	rail_scroll.add_child(expand(modules))
	modules.add_theme_constant_override("separation",12)
	for group in [engagement,dock_box,performance_box,tools,sidebar]:
		modules.add_child(group)
		group.add_theme_constant_override("separation",7)
		group.hide()
	sky.aimed.connect(console.point_direction)
	sky.aimed.connect(func(_v): field_edited())
	sky.readout.add_theme_stylebox_override("normal",style(Color("#0c141dcf"),Color("#8199ab54"),6))
	engagement.setup(self)
	performance_box.setup(self)
	stack.add_child(lanes)
	lanes.setup(self)
	surface(stack,8).add_child(footer)
	footer.add_theme_constant_override("separation",10)
	model.notice.connect(notify)
	model.changed.connect(defer_rebuild)
	feed.snapshot.connect(live_update)
	feed.forecast_changed.connect(live_update)
	feed.message.connect(feedback)
	role_line = label(field,"",TEXT,14)
	role_line.set_anchors_preset(Control.PRESET_TOP_WIDE)
	role_line.offset_left = 19.
	role_line.offset_right = -162.
	role_line.offset_top = 16.
	role_line.clip_text = true
	role_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	read_line = label(field,"",DIM,14)
	read_line.set_anchors_preset(Control.PRESET_TOP_WIDE)
	read_line.offset_left = 19.
	read_line.offset_right = -162.
	read_line.offset_top = 42.
	read_line.clip_text = true
	read_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# Keep the HUD above the chart and its labels.
	for control in [role_line,read_line,toast,sky.readout,field.cube]:
		control.z_index = 1
	for reading in [role_line,read_line]:
		reading.add_theme_constant_override("outline_size",5)
		reading.add_theme_color_override("font_outline_color",INK)
	add_child(roster)
	roster.setup(self)
	frost(roster,12,true)
	roster.hide()
	rail.add_child(planner)
	frost(planner,12)
	planner.setup(feed,func(): return model.pilot)
	planner.preview_watch = func():
		# A comparison or frame can be chosen after opening the editor.
		# Reserve slots in the same preview instead of mixing forecasts.
		var ids := []
		for id in reference_members()+[model.partner,model.plot.anchor,model.plot.primary]+model.forecast_ids(field.focus):
			if feed.slots.has(id) and id!=model.pilot and not ids.has(id) and ids.size()<16:
				ids.append(id)
		return ids
	planner.take_control.connect(func(id): action("pilot",id))
	planner.step_requested.connect(func(days):
		steps.open()
		steps.remaining = false
		steps.units.select(2)
		steps.amount.text = String.num(days,10)
		steps.validate())
	planner.handles_changed.connect(node_edited)
	planner.locate_node.connect(field.locate_node)
	planner.visibility_changed.connect(layout_rail)
	planner.visibility_changed.connect(node_edited)
	planner.notice.connect(notify)
	planner.preview_changed.connect(draft_changed)
	planner.scrub.connect(func(t,edge): timeline.pin(t,edge,"draft" if not model.review.draft.is_empty() else "base"))
	planner.hide()
	add_child(console)
	frost(console.pro,11,true)
	frost(console.terminal,11,true)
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
		if key=="restart":
			if session.source==Model.Session.Source.SHARED:
				return_menu()
				ask_live()
			else:
				enter(session.scene_id)
		elif key=="menu": return_menu()
		elif key=="options": settings())
	pause_menu.confirmed.connect(func():
		if was_playing:
			pause_flight())
	timeline.setup(self)
	stack.hide()
	print("The Orbit Game flight ready")


func sync_panel_map() -> void:
	# Do not sample an old session while loading or editing the main menu.
	set_chart_texture(field.near.viewport.get_texture() if field.near.is_visible_in_tree() else null)


func return_menu() -> void:
	timeline.dismiss_forecast()
	steps.reset()
	benchmark.reset()
	stack.hide()
	model.end_session()
	display_dirty = false
	toast.hide()
	field.track_pair = false
	field.history.clear()
	field.cancel_pointer()
	field.follow_origin = ""
	field.near.frame_pair = false
	opened.clear()
	lanes.hide()
	engagement.reset()
	sky.clear_pointer()
	sky.hide()
	dock_box.hide()
	performance_box.hide()
	clear(dock_box)
	planner.hide()
	roster.hide()
	roster.search.clear()
	roster.context.hide()
	roster.choices.hide()
	console.reset()
	console.hide()
	menu.show()
	menu.result.text = ""


func enter(id: String, run_trial := false, shared_port := 0) -> void:
	return_menu()
	var scene: Dictionary = menu.lookup(id)
	if run_trial and not scene.has("benchmark"):
		menu.result.text = "未找到指定的基准。"
		return
	menu.result.text = model.begin_session(id,scene,shared_port)
	feed.trial_ship = menu.trial_ship if id=="ferry" else ""
	if not menu.result.text.is_empty():
		return
	if run_trial:
		benchmark.begin(scene)
	field.show_guide_switch = not run_trial
	field.set_guides(0 if run_trial else 2)
	field.set_context(not run_trial)
	point_system.hide()
	overview.hide()
	header.visible = not benchmark.visible
	header.get_parent().custom_minimum_size.y = 56 if benchmark.visible else 0
	footer.get_parent().visible = not benchmark.visible
	menu.hide()
	stack.show()
	if not model.live:
		field.home()
	if run_trial:
		# Keep the same viewport size and telemetry controls from the loading
		# screen through the final close-up. No layout work at camera cuts.
		for c in [sidebar,tools,footer]:
			clear(c)
		parts.clear()
		tools.hide()
		sidebar.show()
		nav.hide()
		side.show()
		layout_rail()
		role_line.show()
		read_line.show()
		timeline.dock(sidebar)
		field.home()
	rebuild()


func ask_live() -> void:
	if session.discovering:
		return
	var generation: int = session.generation
	var port: int = await session.discover(self)
	if session.generation!=generation or not menu.visible:
		return
	if not port:
		menu.result.text = "请先在启动页开启共享实况，再点击连接。"
		return
	var prompt := ConfirmationDialog.new()
	add_child(prompt)
	prompt.title = "连接共享实况"
	prompt.dialog_text = "暂停、时间倍率、预测设置与已确认的机动会影响共享仿真。\n断开只关闭显示客户端。"
	prompt.ok_button_text = "连接实况"
	prompt.confirmed.connect(enter.bind("live",false,port))
	prompt.confirmed.connect(prompt.queue_free)
	prompt.canceled.connect(prompt.queue_free)
	prompt.popup_centered()


func in_game() -> void:
	was_playing = (model.local() and not model.paused()) or model.playing
	if was_playing:
		pause_flight()
	pause_menu.title = "本局"
	pause_menu.dialog_text = "共享仿真将继续运行" if session.source==Model.Session.Source.SHARED else "已请求暂停 · 重开将按原种子重新部署"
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
	var solid := CheckButton.new()
	solid.text = "减少透明效果"
	solid.button_pressed = reduced_transparency
	solid.toggled.connect(func(enabled): reduced_transparency = enabled)
	body.add_child(solid)
	var r := row(body)
	expand(label(r,"镜头灵敏度"))
	spin(r,"sensitivity",field.sensitivity,.2,3,.1,func(x): field.sensitivity=x)
	r = row(body)
	expand(label(r,"界面缩放"))
	var scales := [80,90,100,110,125,150]
	options(r,"scale",["80%","90%","自动","110%","125%","150%"],scales.find(ui_percent),func(i):
		ui_percent = scales[i]
		resize_canvas())
	label(body,"随分辨率自动调整，小窗口优先容纳完整操作栏。",DIM,12)
	var adapter := RenderingServer.get_video_adapter_name()
	if not adapter.is_empty():
		var software := RenderingServer.get_video_adapter_type()==RenderingDevice.DEVICE_TYPE_CPU or adapter.containsn("llvmpipe")
		var device := label(body,("软件渲染　" if software else "渲染设备　")+adapter,DIM,12)
		device.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.confirmed.connect(box.queue_free)
	box.canceled.connect(box.queue_free)
	box.popup_centered_clamped(Vector2i(390,340))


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
		if feed.ready and field.focus!="" and not model.known(field.focus):
			field.home()
			notify("原聚焦对象已离开本局")
		if session.first_snapshot():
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
					notify("已接管 %s · 3 开关对接工具 · Tab 打开名册"%pilot)
			field.home()
			defer_rebuild()
		display_dirty = true


func defer_rebuild() -> void:
	if last_instance!=model.instance:
		last_instance = model.instance
		if model.live:
			field.home()
	if not redrawing:
		redrawing = true
		rebuild.call_deferred()


func section_title(box: Control, title: String, key: String) -> void:
	var r := row(box)
	expand(label(r,title,TEXT,18))
	button(r,"×",set_layer.bind(key,false)).tooltip_text = "收起"+title
	divider(box)


func toggle_layer(key: String) -> void:
	set_layer(key,not opened.has(key))


func set_layer(key: String, enabled: bool) -> void:
	if benchmark.visible or not layers.has(key) or (key=="engage" and not model.live):
		return
	if enabled and key=="performance" and not model.local():
		return
	if enabled and key!="sky":
		modules.move_child(performance_box if key=="performance" else dock_box if key=="dock" else engagement,0)
		rail_scroll.scroll_vertical = 0
	if enabled==opened.has(key):
		return
	if enabled:
		opened.append(key)
	else:
		opened.erase(key)
	match key:
		"sky":
			model.sky_open = enabled
			sky.clear_pointer()
			sky.roll.clear()
			if field.grabbed in ["snap","sky","roll"]:
				field.cancel_pointer()
		"dock":
			if not enabled:
				field.external()
				model.playing = false
			model.docking = enabled
		"engage":
			model.engagement = enabled
			engagement.activate(enabled)
	current_control = control_kind()
	if not model.live and key=="dock":
		if enabled:
			modules.move_child(tools,0)
			modules.move_child(sidebar,1)
		rebuild()
	else:
		update_layers()
		field.refresh()
		update_values()


func update_layers() -> void:
	sky.queue_redraw()
	for key in layers:
		layers[key].display(opened.has(key))
	layers.engage.visible = model.live
	layers.performance.visible = model.local()
	performance_box.visible = model.local() and opened.has("performance")
	engagement.visible = model.engagement
	lanes.visible = model.engagement
	sky.visible = model.sky_open
	period_button.visible = model.live and not benchmark.visible
	point_system.visible = model.live and not benchmark.visible and not feed.lagrange.systems.is_empty()
	overview.visible = point_system.visible and feed.lagrange.visible_pair!=""
	nav.reset_size()
	dock_box.visible = model.docking and model.live
	side.visible = not model.live or model.docking or model.engagement or performance_box.visible
	tools.visible = not model.live
	sidebar.visible = not model.live
	layout_rail()


func clear_layers() -> void:
	for key in opened.duplicate():
		set_layer(key,false)


func travel(place: String) -> void:
	field.go_to(place)


func destinations() -> void:
	var r := row(tools)
	expand(button(r,"全景",func(): travel("all")))
	expand(button(r,"地月",func(): travel("earth")))
	expand(button(r,"轨道",func(): travel("orbit")))
	expand(button(r,"双船",func(): travel("pair")))


func field_edited() -> void:
	sky.queue_redraw()
	if current_control != control_kind():
		defer_rebuild()
	else:
		update_values()
		field.refresh()


func control_kind() -> String:
	return "%s:%s:%s:%s" % [model.docking,model.live,model.edit_pose,model.port_view]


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
	for i in local_buttons.size():
		local_buttons[i].visible = model.live and (i<3 or model.local())
	create_button.visible = model.live and not model.local()
	quick_button.visible = model.local()
	role_line.visible = model.live
	read_line.visible = model.live
	nav.show()
	if not model.live:
		destinations()
		if model.docking:
			dock_controls()
		else:
			var controls := row(tools)
			for id in ["moon","earth"]:
				expand(button(controls,"月心" if id=="moon" else "地心",func(): model.practice_reference(id),model.previous_ref==id))
			expand(button(controls,"惯性 XYZ" if model.inertial else "轨道 RTN",toggle_axes))
			edit_controls()
	update_layers()
	if model.live:
		if dock_box.get_child_count()==0:
			section_title(dock_box,"对接遥测","dock")
			timeline.dock(dock_box)
		roster.refresh()
		timeline.build(footer)
		console.visible = model.local()
		context_console()
	else:
		flight_footer()
	update_values()
	field.refresh()


func toggle_grid() -> void:
	if model.engagement and not model.sky_open:
		engagement.toggle_geometry("grid")
		return
	model.grid = not model.grid
	sky.queue_redraw()
	field.refresh()


func toggle_axes() -> void:
	sky.queue_redraw()
	model.inertial = not model.inertial
	rebuild()


func toggle_list() -> void:
	roster.visible = not roster.visible
	if roster.visible:
		roster.refresh()


func list_systems() -> void:
	var lagrange = feed.lagrange
	point_system.clear()
	point_system.add_item("拉格朗日点")
	point_system.set_item_metadata(0,"")
	for pair in lagrange.systems:
		var i := point_system.item_count
		point_system.add_item(lagrange.systems[pair].name)
		point_system.set_item_metadata(i,pair)
		if pair==lagrange.visible_pair:
			point_system.select(i)
	point_system.visible = not benchmark.visible and not lagrange.systems.is_empty()
	overview.visible = point_system.visible and lagrange.systems.has(lagrange.visible_pair)
	nav.reset_size()


func show_points(pair: String) -> void:
	feed.lagrange.visible_pair = pair
	overview.visible = point_system.visible and pair!=""
	nav.reset_size()
	for i in point_system.item_count:
		if point_system.get_item_metadata(i)==pair:
			point_system.select(i)
			break
	if roster.visible:
		roster.refresh()
	field.refresh()
	if pair!="":
		notify(feed.lagrange.systems[pair].name+" L1–L5 · 按 Tab 可聚焦或设为参考系")


func reference_members() -> Array:
	var spec: Dictionary = feed.lagrange.points.get(model.reference,{})
	return [spec.a,spec.b] if not spec.is_empty() else []


func action(kind: String,id: String) -> void:
	sky.queue_redraw()
	if id!="" and not model.known(id):
		notify("对象已离开本局")
		return
	if benchmark.visible:
		model.role(kind,id)
		display_dirty = true
		return
	if kind=="basis":
		kind = "reference"
	if feed.lagrange.points.has(id) and kind not in ["reference","focus","select"]:
		notify("拉格朗日点可聚焦或设为显示参考系")
		return
	if kind in ["focus","reference","select","pilot","target"]:
		field.release_hover()
	if kind=="reference" and model.reference==id:
		return
	if kind=="focus":
		field.focus_on(id)
		timeline.update()
	elif kind=="visual":
		edit_visual(id)
	elif kind=="plan":
		open_quick(id)
	else:
		if kind=="pilot" and model.pilot!=id:
			if field.grabbed=="roll":
				field.cancel_pointer()
			toast.hide()
			if not (planner.visible and planner.quick and planner.pilot==id):
				planner.reset()
		if kind=="reference":
			field.follow_origin = ""
			engagement.index = 0
		model.role(kind,id)
		if kind=="track" and model.review.watched.has(id) and not model.is_ship(id) and not model.plot.active():
			field.frame_orbit(id)
		timeline.update()
		if kind=="reference":
			planner.set_view_reference(model.physical_ref())
		roster.update_details()
		context_console()
	field.refresh()
	if model.engagement:
		engagement.update()
		lanes.queue_redraw()


func context_console() -> void:
	if model.local() and feed.ready:
		var id: String = model.selected if feed.slots.has(model.selected) else model.pilot
		console.context(feed.order,id,model.pilot,model.physical_ref(),model.primary(id))


func toggle_pro() -> void:
	if model.local():
		roster.hide()
		planner.hide()
		context_console()
		console.toggle_pro()


func toggle_terminal() -> void:
	if model.local():
		console.toggle_terminal()


func open_quick(other := "") -> void:
	if not model.local() or not feed.ready:
		return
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
	planner.open_quick(source if feed.slots.has(source) else "",target if feed.slots.has(target) else "",model.physical_ref(),model.review.pinned)


func open_plan() -> void:
	if not model.live or not feed.ready:
		notify("请等待场景就绪")
		return
	if not feed.metric or not feed.info.get("maneuver_capabilities",{}).get("enabled",false):
		notify("当前仿真不支持机动")
		return
	var id: String = model.pilot
	if id=="":
		notify("手动机动需要接管本船。请在列表中选船，点击「接管航天器」。")
		if not roster.visible:
			toggle_list()
		return
	if model.hull_models.has(id) and feed.bodies[id].tags.get("thrust_n")==null:
		notify("本船没有主发动机")
		return
	roster.hide()
	planner.open_manual(id,model.primary(id),model.physical_ref(),model.review.pinned)


func node_edited() -> void:
	field.overlay.queue_redraw()
	if model.engagement:
		lanes.queue_redraw()
		display_dirty = true


func draft_changed(paths: Dictionary,nodes: Array) -> void:
	field.node_hits.clear()
	var redraw: bool = model.set_preview(paths,planner.ideal_tracks,nodes)
	# The engagement cursor needs its own refresh before updating the profile.
	if redraw and not model.engagement:
		field.refresh()
	cursor_changed()


func cursor_changed() -> void:
	if not stack.visible or not model.live:
		return
	sky.queue_redraw()
	timeline.update()
	if model.engagement:
		field.refresh()
		engagement.update()
		lanes.queue_redraw()
	field.overlay.queue_redraw()
	if model.local():
		var id: String = planner.preview_id if model.review.branch=="draft" else ""
		console.preview(id,model.review.time(),model.review.side,model.review.nodes)


func readout(id: String,anchor: String) -> String:
	return timeline.readout(id,anchor)


func show_events() -> void:
	timeline.events()


func edit_controls() -> void:
	label(sidebar,"FLIGHT PLAN      /      N01",DIM,12)
	label(sidebar,"节点 01  /  月轨变轨",TEXT,18)
	divider(sidebar)
	label(sidebar,"目标船姿 · 仅显示" if model.edit_pose else "方向草稿   /   Δv",CYAN if model.edit_pose else AMBER,13)
	for i in 3:
		var dv: bool = i==2 and not model.edit_pose
		var l := row(sidebar)
		label(l,"Δv" if dv else ["方位","仰角","滚转"][i],DIM,13)
		var low := 0 if dv else -90 if i==1 else -180
		var high := 245 if dv else 90 if i==1 else 180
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
				field_edited()))
	button(sidebar,"将船首对准 Δv",align_ship,true)
	divider(sidebar)
	metric(sidebar,"angle_gap","船首与 Δv 夹角",TEXT,true)
	metric(sidebar,"components","R / T / N",AMBER)
	metric(sidebar,"orientation","目标方位 / 仰角",CYAN)
	metric(sidebar,"pe","近月点高度")
	metric(sidebar,"ap","远月点高度")
	note(sidebar,"advice","滚轮连续缩放，Shift 加速，F 看双船。\n2 天球，Alt 单次对准，Shift+Alt 持续对准。")
	button(sidebar,"查看目标朝向参数",show_parameters)


func change_angle(i: int, value: float) -> void:
	if i==2 and not model.edit_pose:
		model.delta = value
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
	label(tools,"对接练习",TEXT,17)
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
	if not model.docking:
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
		button(footer,"节点取景",func(): travel("orbit"))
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
	model.refresh_example()
	field_edited()


func pause_flight() -> void:
	if model.live:
		feed.command("runtime_timing",{"paused":not model.paused()})
	elif model.docking:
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
		period_button.disabled = not feed.ready
		period_button.text = "预测周期 · %d 圈"%model.orbit_window.turns if model.orbit_window.turns and not model.engagement else "预测周期"
		if feed.timing.get("throttled",false):
			rate = "目标 %s  当前约 %.1f×"%[rate,feed.timing.effective_time_scale]
		status.text = ("T+%.2f s  %s"%[feed.clock,"暂停" if model.paused() else rate]) if feed.ready else "等待数据…"
		if not feed.ready and session.preparing_s>=0:
			status.text = "正在准备星历 · %d 秒"%session.preparing_s
		timeline.update()
		if performance_box.visible:
			performance_box.update()
		if model.docking:
			timeline.update_dock()
		if model.engagement:
			engagement.update()
			lanes.queue_redraw()
		return
	status.text = menu.lookup(session.scene_id).get("title","")
	if model.docking:
		update_docking()
		return
	var ang: Vector3 = model.current_angles()
	for i in 3:
		var v: float = model.delta if i==2 and not model.edit_pose else ang[i]
		parts["slider%d"%i].set_value_no_signal(v)
		parts["angle%d"%i].set_value_no_signal(v)
	parts.timeline.set_value_no_signal(model.offset)
	parts.delay.set_value_no_signal(model.offset)
	var pose: Vector3 = Geo.angles(model.axes(),model.body())
	parts.orientation.text = "%+.1f°   %+.1f°"%[pose.x,pose.y]
	var rv: Vector3 = model.delta*model.burn
	parts.components.text = "%+.1f  %+.1f  %+.1f"%[rv.x,rv.y,rv.z]
	parts.angle_gap.text = "—" if model.delta==0 or model.burn_world().is_zero_approx() else "%.2f°"%rad_to_deg((-model.body().z).angle_to(model.burn_world()))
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
	for id in reference_members()+[model.orbit_window.body,model.orbit_window.primary,model.selected,model.reference,model.pilot,model.partner]:
		if feed.slots.has(id) and not ids.has(id):
			ids.append(id)
	var params := {"future_horizon":model.horizon,"future_samples":720,
		"future_every":maxf(1,model.horizon/24.0),"future_max_points":24000,
		"future_priority_indices":ids.map(func(k): return int(feed.bodies[k].idx))}
	if feed.info.has("sim_core_protocol"):
		params.merge({"future_mode":"adaptive_horizon",
			"future_priority_body_ids":ids,"reference_body_id":model.physical_ref()})
	feed.command("future_settings",params)
	notify("已请求所选对象的预测 · 影响所有实况订阅者")


func feedback(packet: Dictionary) -> void:
	if packet.get("type")=="flight.error":
		menu.result.text = str(packet.error)
	if packet.get("type")=="body_visuals" and packet.get("ok",false):
		display_dirty = true
	if packet.get("type")=="console":
		console.receive(packet)
	if model.local() and packet.get("type") in ["maneuver_state","runtime_timing","maneuver_event","flight.event"]:
		display_dirty = true
	elif packet.get("type") in ["maneuver_state","runtime_timing"]:
		field.refresh()
	if packet.get("type") in ["add_body_result","sim_core_ack"] and packet.get("command","add_body")=="add_body" and packet.get("ok",false):
		notify("已创建飞船 · 从观察对象中选择")


func spawn_dialog() -> void:
	if model.local() or not feed.ready or not feed.metric:
		notify("请使用带有米制单位的共享实况")
		return
	var id: String = model.reference
	if not feed.bodies.has(id):
		notify("请先设置参考天体")
		return
	var gm: float = float(feed.info.get("G",0))*float(feed.bodies[id].get("m",0))*pow(feed.scale,3)
	var panel := preload("res://flight/spawn_dialog.gd").new()
	add_child(panel)
	panel.setup(self,id,gm)
	panel.popup_centered(Vector2i(510,340))


func edit_visual(id: String) -> void:
	if model.local() or not feed.ready or not feed.slots.has(id):
		return
	var panel := preload("res://flight/visual_dialog.gd").new()
	add_child(panel)
	panel.setup(self,id)
	panel.popup_centered(Vector2i(382,190))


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
	popup("操作说明","1 收起图层    2 天球    3 对接    4 交战    Tab 名册    F 聚焦    H 全景\nR 参考系    T 比较    G 格网    空格 暂停或继续    Esc 返回\n单击选中，双击聚焦。右键松开打开菜单，拖动平移。\n按住 Shift 悬停轨迹可预览，Shift 单击固定，松开恢复先前时刻。\n2 叠加主图天球，接管后点空白定向，Alt 单击吸附并对准一次，Shift+Alt 单击持续对准。\n拖动橙色目标环调滚转，按 Shift 微调，松开确认，右键或 Esc 取消。\n图层可并用。交战沿用主图参考系，选一艘船即可查看可达范围。\n本机快捷机动可分别搜索本船与目标。手动机动先接管本船。\n拖动节点时钟改时间，拖彩色手柄改 Δv，Shift 精调，Esc 撤销。\n步进可先预演，拖动选时，点「推进并停在此处」才推进。Esc 取消预演。\n主图右上可调预测周期，交战面板可开关轨迹垂线。\n本机场景 F2 打开数据，F3 打开命令行。\n月轨教学 W / S 进退，方向键平移，到达平面后停止。")


func _input(e: InputEvent) -> void:
	if e is InputEventKey and e.keycode==KEY_SHIFT and not e.echo:
		if not e.pressed:
			field.preview_modifier(false)
		elif not (menu.visible or steps.visible or steps.dialog.visible or is_instance_valid(timeline.forecast_panel) or e.alt_pressed):
			var owner := get_viewport().gui_get_focus_owner()
			if get_viewport().gui_get_hovered_control()==field and not (owner is LineEdit or owner is TextEdit):
				field.preview_cursor = field.get_local_mouse_position()
				field.preview_modifier(true)
	if steps.dialog.visible:
		if e is InputEventKey and e.pressed and e.keycode==KEY_ESCAPE:
			steps.dialog.hide()
			get_viewport().set_input_as_handled()
		return
	if is_instance_valid(timeline.forecast_panel):
		if e is InputEventKey and e.pressed and e.keycode==KEY_ESCAPE:
			timeline.dismiss_forecast()
			get_viewport().set_input_as_handled()
		return
	if e is InputEventKey and e.keycode==KEY_ALT and not e.echo and not menu.visible:
		field.sky_modifier(e.pressed and not steps.visible,e.shift_pressed)
		return
	if e is InputEventKey and e.keycode==KEY_SHIFT and not e.echo and sky.alt:
		field.sky_modifier(true,e.pressed)
		return
	if steps.visible and e is InputEventKey:
		if steps.target_time.has_focus() and e.keycode!=KEY_ESCAPE:
			return
		if e.pressed and not e.echo:
			if e.keycode==KEY_ESCAPE:
				steps.stop()
			elif e.keycode==KEY_SPACE:
				steps.toggle_playback()
			elif e.keycode in [KEY_LEFT,KEY_RIGHT]:
				steps.nudge(1. if e.keycode==KEY_RIGHT else -1.)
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
		if menu.handle_key(e):
			get_viewport().set_input_as_handled()
		return
	if e.keycode==KEY_F5 and not e.echo and model.appearance.rescan():
		notify("重新检查船型和天体外观")
		get_viewport().set_input_as_handled()
		return
	if e.keycode==KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		if field.grabbed=="roll":
			field.cancel_pointer()
			return
		if is_instance_valid(lanes.held):
			lanes.finish(true)
			return
		if planner.visible and planner.handles and planner.handles.active_axis>=0:
			field.gizmo.finish(true)
			field.grabbed = ""
			if planner.handles.active_axis>=0:
				planner.handles.finish_drag(true)
			return
		if console.visible and console.dismiss():
			return
		if roster.visible:
			roster.hide()
		elif planner.visible:
			planner.close()
		elif is_finite(model.review.time()) or not model.review.event_frame.is_empty():
			timeline.current()
		elif not opened.is_empty():
			set_layer(opened.back(),false)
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
	if steps.visible or steps.dialog.visible or benchmark.state!="idle" or is_instance_valid(timeline.forecast_panel):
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
	elif e.keycode==KEY_R and model.live and not e.echo:
		if model.selected=="":
			notify("先选择参考对象。恢复惯性系可用名册或空白处右键菜单。")
		else:
			action("reference",model.selected)
	elif e.keycode==KEY_T and model.live: action("target",model.selected)
	elif e.keycode==KEY_BACKSPACE: field.previous_view()
	elif e.keycode==KEY_1 and not e.echo:
		clear_layers()
	elif e.keycode in [KEY_2,KEY_3,KEY_4] and not e.echo:
		toggle_layer(["sky","dock","engage"][e.keycode-KEY_2])
	elif e.keycode==KEY_H:
		travel("all")
	elif e.keycode==KEY_F:
		field.locate()
	elif e.keycode==KEY_G:
		toggle_grid()
	elif e.keycode==KEY_SPACE and not e.echo:
		pause_flight()
	elif model.docking and not model.live:
		var keys := {KEY_W:Vector3.FORWARD,KEY_S:Vector3.BACK,KEY_LEFT:Vector3.LEFT,
			KEY_UP:Vector3.UP,KEY_RIGHT:Vector3.RIGHT,KEY_DOWN:Vector3.DOWN}
		if keys.has(e.keycode):
			translate_ship(keys[e.keycode])


func _process(delta: float) -> void:
	if model.appearance.poll(self):
		model.refresh_hulls()
		display_dirty = true
	if menu.visible:
		return
	if not session.poll():
		var error: String = menu.result.text
		return_menu()
		menu.result.text = error if error!="" else "连接中断或超时，已退出本局。选择场景可重试。"
		return
	if not steps.visible:
		model.sync_tracks(field.focus)
	var now := Time.get_ticks_msec()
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
		if model.sky_open:
			sky.queue_redraw()
		field.refresh()
	if moving or now-last_tick>=120:
		last_tick = now
		update_values()
		if roster.visible:
			roster.update_details()


func _exit_tree() -> void:
	model.appearance.close()
	if feed.socket:
		feed.socket.close()
