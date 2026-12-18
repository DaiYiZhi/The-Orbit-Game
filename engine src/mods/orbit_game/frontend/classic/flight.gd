extends "res://mods/orbit_game/frontend/classic/panels.gd"
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Classic flight workspace. All state and commands pass through the mounted
## game's authenticated Viewer connection. There is no second network client.
const Model=preload("res://mods/orbit_game/frontend/classic/model.gd")
const Geo=preload("res://mods/orbit_game/frontend/classic/geometry.gd")
const Solar=preload("res://mods/orbit_game/frontend/classic/solar.gd")
const KeyButton=preload("res://mods/orbit_game/frontend/classic/layer_key.gd")
var game
var addon=preload("res://mods/orbit_game/frontend/flight_addon.gd").new()
var combat_box:=VBoxContainer.new()
var model=Model.new()
var feed=model.feed
var field=preload("res://mods/orbit_game/frontend/classic/field.gd").new()
var sky=field.sky
var menu=preload("res://mods/orbit_game/frontend/classic/menu.gd").new()
var console=preload("res://mods/orbit_game/frontend/classic/console.gd").new()
var roster=preload("res://mods/orbit_game/frontend/classic/roster.gd").new()
var comparison=preload("res://mods/orbit_game/frontend/classic/fleet_comparison.gd").new()
var chart_readout=preload("res://mods/orbit_game/frontend/classic/ship_performance.gd").new()
var stack:=VBoxContainer.new()
var tools:=VBoxContainer.new()
var plan:=VBoxContainer.new()
var docking:=VBoxContainer.new()
var reference_box:=VBoxContainer.new()
var sky_box:=VBoxContainer.new()
var side:PanelContainer
var scroll:=ScrollContainer.new()
var nav:PanelContainer
var layers:={}
var opened:=[]
var ui_percent:=100
var header:HBoxContainer
var _named_choices := []
var role_line:Label
var read_line:Label
var status:Label
var toast:Label
var until:=0
var pause:Button
var manual:Button
var quick:Button
var forward:Button
var predict:Button
var span_button:Button
var route_button:Button
var sky_button:Button
var step_field:LineEdit
var step_unit:=OptionButton.new()
var rate:=LineEdit.new()
const TIME_UNITS:=[1.,3600.,86400.,365.*86400.]
const TIME_LABELS:=["秒","小时","天","年"]
var slider:=HSlider.new()
var instant:=LineEdit.new()
var branch:=OptionButton.new()
var axis_pick:Button
var grid_pick:Button
var sky_value:Label
var sky_inputs:=[]
var point_button:Button
var dock_value:Label
var correction_label:Label
var correction:=[]
var align:Button
var suggestion:Button
var translate:Button
var dock_target:=OptionButton.new()
var port_camera:Button
var anchor_picker:=OptionButton.new()
var rotate_key:Button
var frame_value:Label
var point_system:=OptionButton.new()
var overview:Button
var paused_before:=true
var popup_menu:=AcceptDialog.new()
var _prior_size:=Vector2i.ZERO
var pro_space:=Control.new()
var _forecasting:=false
var _updating:=false
var _layers:VBoxContainer
var _auxiliary:=[]


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_prior_size=get_window().content_scale_size
	get_window().title="The Orbit Game"
	get_window().size_changed.connect(resize_canvas)
	resize_canvas()
	theme=flight_theme()
	var font=preload("res://styles/widgets.gd").typeface()
	if font:
		theme.default_font=font
	add_child(stack)
	stack.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	stack.add_theme_constant_override("separation",5)
	stack.hide()
	header=row(surface(stack,8),4)
	var home:=button(header,"主菜单",in_game)
	home.add_theme_font_size_override("font_size",16)
	for item in [["sky","天球  2",CYAN],["dock","对接  3",CYAN],["axes","参考系  4",AMBER]]:
		layer_button(header,item)
	layer_button(header,["engage","战斗  5",AMBER])
	layers.engage.hide()
	header.add_child(VSeparator.new())
	button(header,"名册 Tab",toggle_list)
	manual=button(header,"手动机动",open_plan)
	quick=button(header,"快捷机动",open_quick)
	button(header,"事件",show_events)
	button(header,"Pro  F2",toggle_pro)
	button(header,"终端  F3",toggle_terminal)
	status=label(header,"",TEXT,14)
	expand(status)
	status.clip_text=true
	status.horizontal_alignment=HORIZONTAL_ALIGNMENT_RIGHT
	button(header,"设置",settings)
	button(header,"帮助",help)
	for c in header.get_children():
		if c is Button and not c in layers.values():
			flat_key(c)
	var content:=row(stack,7)
	content.size_flags_vertical=SIZE_EXPAND_FILL
	field.model=model
	field.set_under_panels(true)
	transparency_changed.connect(func(reduced):field.set_under_panels(not reduced))
	content.add_child(expand(field))
	set_chart_texture(field.near.viewport.get_texture())
	field.edited.connect(update_values)
	field.picked.connect(func(id):action("select",id))
	field.fleet_picked.connect(func(ids,toggle):select_ships(ids,"toggle" if toggle else "add"))
	field.actions.connect(roster.popup_actions)
	field.cursor_changed.connect(cursor_changed)
	sky.aimed.connect(console.point_direction)
	nav=surface(field,5)
	nav.z_index=1
	nav.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	nav.grow_horizontal=Control.GROW_DIRECTION_BEGIN
	nav.offset_left=-157.
	nav.offset_right=-10.
	nav.offset_top=151.
	nav.offset_bottom=151.
	nav.custom_minimum_size.x=147
	var navigation:=VBoxContainer.new()
	nav.add_child(navigation)
	var views:=row(navigation,4)
	expand(button(views,"全景 H",func():field.go_to("all")))
	expand(button(views,"定位 F",locate_selection))
	span_button=button(navigation,"预测周期",period_dialog)
	route_button=button(navigation,"机动路线",game.read_history)
	button(navigation,"多船对比",func():comparison.open())
	route_button.tooltip_text="暂停后查看已确认的点火、关机和耗油，或显示剩余航线。"
	sky_button=button(navigation,"星体轨迹",sky_dialog)
	sky_button.tooltip_text="按星体设置显示的圈数、时长和星历采样密度。"
	sky_button.visibility_changed.connect(nav.reset_size)
	navigation.add_child(field.integrated_switch)
	navigation.add_child(field.guide_switch)
	layer_button(navigation,["performance","本船性能",CYAN])
	button(navigation,"控制器",toggle_controls)
	navigation.add_child(point_system)
	point_system.fit_to_longest_item=false
	point_system.clip_text=true
	point_system.focus_mode=Control.FOCUS_NONE
	point_system.item_selected.connect(func(i):show_points(point_system.get_item_metadata(i)))
	overview=button(navigation,"天体对取景",field.frame_system)
	overview.hide()
	field.guide_switch.visibility_changed.connect(nav.reset_size)
	field.integrated_switch.visibility_changed.connect(nav.reset_size)
	role_line=label(field,"",TEXT,14)
	read_line=label(field,"",DIM,14)
	for l in [role_line,read_line]:
		l.set_anchors_preset(Control.PRESET_TOP_WIDE)
		l.offset_left=19.
		l.offset_right=-162.
		l.offset_top=15. if l==role_line else 40.
		l.clip_text=true
		l.mouse_filter=Control.MOUSE_FILTER_IGNORE
		l.add_theme_constant_override("outline_size",5)
		l.add_theme_color_override("font_outline_color",INK)
		l.z_index=1
	toast=label(field,"",AMBER,14)
	toast.mouse_filter=Control.MOUSE_FILTER_IGNORE
	toast.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	toast.anchor_left=.21
	toast.anchor_right=.79
	toast.offset_top=-71.
	toast.offset_bottom=-37.
	toast.horizontal_alignment=HORIZONTAL_ALIGNMENT_CENTER
	toast.clip_text=true
	toast.add_theme_stylebox_override("normal",style(PANEL,EDGE,5))
	toast.z_index=2
	toast.hide()
	side=surface(content,12)
	side.custom_minimum_size.x=348.
	side.add_child(scroll)
	scroll.horizontal_scroll_mode=ScrollContainer.SCROLL_MODE_DISABLED
	scroll.add_child(expand(tools))
	tools.add_theme_constant_override("separation",12)
	for area in [sky_box,docking,reference_box,chart_readout,plan,combat_box]:
		tools.add_child(area)
		area.add_theme_constant_override("separation",7)
		area.hide()
	chart_readout.setup(self)
	build_sky()
	build_dock()
	build_reference()
	section_title(plan,"机动计划","plan")
	section_title(combat_box,"战斗指挥","engage")
	addon.setup(self)
	side.hide()
	content.add_child(pro_space)
	pro_space.custom_minimum_size.x=414.
	pro_space.hide()
	build_clock(row(surface(stack,8),8))
	add_child(roster)
	roster.setup(self)
	frost(roster,12,true)
	roster.hide()
	add_child(comparison)
	comparison.setup(self)
	frost(comparison,12,true)
	add_child(console)
	console.ui=self
	console.pro.visibility_changed.connect(_pro_layout)
	frost(console.pro,11,true)
	frost(console.terminal,11,true)
	add_child(menu)
	menu.setup(self)
	add_child(popup_menu)
	popup_menu.title="本局"
	popup_menu.dialog_text="返回菜单或重新开始将结束当前飞行，已保存的草稿会保留。"
	popup_menu.ok_button_text="继续本局"
	popup_menu.add_button("重开",true,"restart")
	popup_menu.add_button("回到菜单",true,"menu")
	popup_menu.add_button("设置",true,"settings")
	popup_menu.custom_action.connect(func(id):
		popup_menu.hide()
		if id=="restart":
			game.load_level(game.level.level,game.last_ship)
		elif id=="menu":
			game.return_menu()
		else:
			settings())
	popup_menu.confirmed.connect(_resume)
	popup_menu.canceled.connect(_resume)
	field.overlay.draw.connect(draw_dock)
	_layers=VBoxContainer.new()
	tools.add_child(_layers)
	_layers.hide()
	_layers.add_theme_constant_override("separation",10)
	resized.connect(layout_rail)


func layer_button(parent:Control,item:Array) -> void:
	var key:String=item[0]
	var b=KeyButton.new()
	parent.add_child(b)
	b.setup(key,item[1],item[2])
	b.pressed.connect(toggle_layer.bind(key))
	layers[key]=b


func build_sky() -> void:
	section_title(sky_box,"天球定向","sky")
	var r:=row(sky_box)
	axis_pick=expand(button(r,"轨道 RTN",toggle_axes))
	grid_pick=expand(button(r,"经纬网 G",toggle_grid))
	sky_value=note(sky_box,"angles","",CYAN)
	var fields:=row(sky_box)
	for key in ["方位角","仰角","滚转角"]:
		var col:=VBoxContainer.new()
		fields.add_child(expand(col))
		label(col,key+" °",DIM,13)
		var field_angle:=LineEdit.new()
		field_angle.placeholder_text="0"
		col.add_child(field_angle)
		sky_inputs.append(field_angle)
	var actions:=row(sky_box)
	expand(button(actions,"读入当前",_angles))
	point_button=expand(button(actions,"应用方向",_aim,true))
	var release:=button(actions,"解除",func():model.stop_hold())
	release.tooltip_text="中断保持或跟踪，撤销后续控制力矩。飞船会保留当前角速度。"
	expand(release)
	note(sky_box,"gesture",Catalog.t("点空白定向，Alt 吸附轴向或天体，Shift+Alt 在运行时持续跟踪。拖动橙色环滚转，Shift 微调。"))


func build_dock() -> void:
	section_title(docking,"对接遥测","dock")
	var pair:=row(docking)
	setup_picker(pair,dock_target,func(i):action("target",dock_target.get_item_metadata(i)))
	button(pair,"双船取景",pair_view)
	port_camera=button(docking,"接口相机",switch_port)
	dock_value=note(docking,"ports",Catalog.t("等待双船状态…"),TEXT)
	dock_value.add_theme_font_size_override("font_size",15)
	dock_value.add_theme_constant_override("line_spacing",4)
	align=button(docking,"对准目标接口",align_port)
	correction_label=label(docking,"接口平移修正   /   mm/s",DIM,14)
	for key in ["横向","垂直","接近"]:
		var r:=row(docking)
		expand(label(r,key))
		correction.append(spin(r,key,0.,-1000.,1000.,.001,func(_v):pass))
	suggestion=button(docking,"填入当前建议",suggest)
	translate=button(docking,"预览平移修正…",translation,true)
	docking.add_child(game.dock)
	game.dock.setup(game)


func setup_picker(parent:Control,picker:OptionButton, fn:Callable) -> void:
	picker.fit_to_longest_item=false
	picker.clip_text=true
	picker.focus_mode=Control.FOCUS_NONE
	expand(picker)
	parent.add_child(picker)
	picker.item_selected.connect(fn)


func build_reference() -> void:
	section_title(reference_box,"绘图参考系","axes")
	var line:=row(reference_box)
	setup_picker(line,anchor_picker,func(i):action("reference",anchor_picker.get_item_metadata(i)))
	button(line,"用选中",func():action("reference",model.selected))
	var tools_row:=row(reference_box)
	rotate_key=expand(button(tools_row,"切至随轨轴",toggle_rotation,true))
	expand(button(tools_row,"取景",frame_reference))
	expand(button(tools_row,"还原视角",field.previous_view))
	var views:=row(reference_box)
	for entry in [["轨道面",Vector3.BACK],["面外",Vector3.DOWN],["顺轨",Vector3.LEFT]]:
		expand(button(views,entry[0],field.snap.bind(entry[1])))
	frame_value=note(reference_box,"frame","",CYAN)
	var base:=row(reference_box)
	expand(label(base,"基准面偏移 m"))
	spin(base,"plane",0.,-1.e9,1.e9,1.,func(v):model.plot.plane_offset=v;field.refresh())
	for key in [["grid","绘制参考格面"],["drops","垂线与高度"],["crossings","穿面记录"],["proximity","最近距离"]]:
		var b:=CheckButton.new()
		b.text=key[1]
		b.button_pressed=true
		b.toggled.connect(func(on):model.plot.set(key[0],on);field.refresh())
		reference_box.add_child(b)
	note(reference_box,"hint","参考原点独立于驾驶船、比较对象和机动主星。随轨轴按参考物体相对其主星的状态计算。")


func build_clock(footer:HBoxContainer) -> void:
	pause=button(footer,"继续",game._toggle,true)
	rate.custom_minimum_size.x=94.
	rate.text="1"
	rate.alignment=HORIZONTAL_ALIGNMENT_RIGHT
	rate.tooltip_text="时间倍率，输入正数后按回车。支持 3600、1e6、0.5 等数值。"
	rate.text_submitted.connect(func(_text):rate.release_focus())
	rate.focus_exited.connect(apply_rate)
	footer.add_child(rate)
	label(footer,"×",CYAN,16)
	footer.add_child(VSeparator.new())
	step_field=LineEdit.new()
	step_field.custom_minimum_size.x=99.
	step_field.text="10"
	step_field.tooltip_text="步进到目标时刻，途中可暂停。1 年按 365 天换算，最多推进到关卡终点。"
	step_field.text_submitted.connect(func(_text):step_forward())
	footer.add_child(step_field)
	for text in TIME_LABELS:
		step_unit.add_item(text)
	step_unit.focus_mode=Control.FOCUS_NONE
	footer.add_child(step_unit)
	forward=button(footer,"步进",step_forward)
	expand(slider)
	footer.add_child(slider)
	slider.step=.001
	slider.focus_mode=Control.FOCUS_NONE
	slider.tooltip_text="拖动回看预测，Shift 悬停轨迹临时查看。"
	slider.value_changed.connect(func(v):pin(feed.clock+v))
	instant.placeholder_text="T+ 秒"
	instant.custom_minimum_size.x=114
	instant.text_submitted.connect(func(text):pin(text.trim_prefix("T+").to_float()))
	footer.add_child(instant)
	branch.focus_mode=Control.FOCUS_NONE
	branch.item_selected.connect(func(_i):pin(model.review.time()))
	footer.add_child(branch)
	button(footer,"返回当前",current)
	predict=button(footer,"预测",predict_current)
	predict.tooltip_text="选舰自动勾选预测线。选中导弹时预测该枚导弹。"


func apply_rate() -> void:
	var value:=rate.text.strip_edges().trim_suffix("×")
	if not value.is_valid_float() or not is_finite(value.to_float()) or value.to_float()<=0.:
		rate.text=str(game.api.time_scale)
		notify(Catalog.t("倍率须为大于零的有限数值。"))
	elif value.to_float()!=game.api.time_scale:
		game.change_rate(value.to_float())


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


func settings() -> void:
	var box := AcceptDialog.new()
	add_child(box)
	box.title = "设置"
	var body := VBoxContainer.new()
	box.add_child(body)
	body.add_child(game.api.locale.picker())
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
	if game.level.get("supports_orbit_only",false):
		var orbit_only:=CheckBox.new()
		orbit_only.text="仅轨道（本局关闭碰撞检测）"
		orbit_only.button_pressed=game.level.get("orbit_only",false)
		orbit_only.disabled=not game.api.paused or game._cruise or game._pending!=""
		body.add_child(orbit_only)
		label(body,"暂停后可切换。机动预览仍按指定范围复核。",DIM,12)
		if model.fleet:
			label(body,Catalog.t("本关积分线程　%d　·　可在关卡设置更改")%int(game.level.get("rail_threads",1)),DIM,12)
		box.confirmed.connect(func():
			if not orbit_only.disabled and orbit_only.button_pressed!=game.level.get("orbit_only",false):
				game.set_orbit_only(orbit_only.button_pressed))
	var r := row(body)
	expand(label(r,"镜头灵敏度"))
	spin(r,"sensitivity",field.sensitivity,.2,3,.1,func(x): field.sensitivity=x)
	r = row(body)
	expand(label(r,"界面缩放"))
	var scales := [80,90,100,110,125,150]
	options(r,"scale",["80%","90%",Catalog.t("自动"),"110%","125%","150%"],scales.find(ui_percent),func(i):
		ui_percent = scales[i]
		resize_canvas())
	label(body,"随分辨率自动调整，小窗口优先容纳完整操作栏。",DIM,12)
	var adapter := RenderingServer.get_video_adapter_name()
	if not adapter.is_empty():
		var software := RenderingServer.get_video_adapter_type()==RenderingDevice.DEVICE_TYPE_CPU or adapter.containsn("llvmpipe")
		var device := label(body,(Catalog.t("软件渲染　") if software else Catalog.t("渲染设备　"))+adapter,DIM,12)
		device.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.confirmed.connect(box.queue_free)
	box.canceled.connect(box.queue_free)
	box.popup_centered_clamped(Vector2i(420,420))


func section_title(box: Control, title: String, key: String) -> void:
	var r := row(box)
	expand(label(r,title,TEXT,18))
	button(r,"×",set_layer.bind(key,false)).tooltip_text = Catalog.t("收起")+" "+Catalog.t(title)
	divider(box)


func clear(container: Node) -> void:
	for child in container.get_children():
		container.remove_child(child)
		child.queue_free()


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
	point_system.visible = not lagrange.systems.is_empty()
	overview.visible = point_system.visible and lagrange.systems.has(lagrange.visible_pair)
	nav.reset_size()


func show_points(pair: String) -> void:
	feed.lagrange.visible_pair = pair
	setup_choices()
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
		notify(feed.lagrange.systems[pair].name+Catalog.t(" L1–L5 · 按 Tab 可聚焦或设为参考系"))



func layout_rail() -> void:
	if is_instance_valid(side):
		side.custom_minimum_size.x=clampf(size.x*.235,332.,405.)
		field.refresh.call_deferred()


func enter(id:String, trial:=false) -> void:
	if menu.busy:
		return
	var ship: String=menu.ship_picker.get_item_metadata(menu.ship_picker.selected) if menu.ship_picker.visible else ""
	_forecasting=trial
	game.load_level(id,ship)


func arrive() -> void:
	comparison.reset()
	step_unit.select(0)
	step_field.text="10"
	rate.text=str(game.api.time_scale)
	model=Model.new()
	feed=model.feed
	model.notice.connect(notify)
	field.model=model
	sky.model=model
	field.near.model=model
	field.history.clear()
	field.hovered=""
	field.last_hull={}
	opened.clear()
	roster.hide()
	console.reset()
	menu.hide()
	stack.show()
	game.dock.visible=game.level.has("dock")
	if game.dock.visible:
		game.dock.receive(game.level.dock,true)
	model.begin(game)
	roster.reset_groups()
	list_systems()
	setup_choices()
	game.reference=model.reference
	game.pilot=model.pilot
	game.api.select(model.pilot)
	game._editor_reset()
	game._reset_fleet()
	game.editor.hide()
	branch.clear()
	branch.add_item("实况")
	field.track_pair=false
	field.near.frame_pair=false
	field.follow_origin=""
	field.set_guides(2)
	field.set_context(true)
	field.home()
	if game.level.get("view")=="pair":
		set_layer("dock",true)
		pair_view()
	elif game.level.get("view")=="focus":
		field.focus_on(game.level.focus)
		update_layers()
	else:
		var center:=model.primary(model.pilot)
		if feed.slots.has(center):
			var r:Vector3=feed.relative(model.pilot,center)
			var axes:Basis=model.node_frame()
			field.focus=center
			field.span=maxf(model.radius(center)*3.,r.length()*2.8)
			field.goal=field.span
			if axes.determinant()>.5:
				field.camera=axes
		update_layers()
	if game.level.has("benchmark"):
		set_layer("fleet",true)
		if _forecasting:
			game.preview_plan("fleet")
	addon.arrive(game.level)
	_forecasting=false
	update_values()
	field.refresh()
	field.refresh.call_deferred()


func close_session() -> void:
	addon.close()
	comparison.reset()
	field.cancel_pointer()
	field.near.visible=false
	field.span=0.
	field.goal=0.
	feed.ready=false
	feed.motion.clear()
	roster.hide()
	console.reset()
	stack.hide()
	menu.show()
	menu.set_loading(false)
	game.api.select("")


func localize() -> void:
	model.localize()
	if anchor_picker.item_count:
		anchor_picker.set_item_text(0,Catalog.t("惯性原点"))
	if dock_target.item_count:
		dock_target.set_item_text(0,Catalog.t("选择比较船"))
	for choice in _named_choices:
		choice[0].set_item_text(choice[1],model.label(choice[2]))
	list_systems()
	field._path_label(model.review.show_future)
	field.set_guides(field.near.guides.display)
	if roster.visible:
		roster.refresh()
	field.localize()


func _add_choice(box: OptionButton, id: String) -> void:
	var index := box.item_count
	box.add_item(model.label(id))
	box.set_item_metadata(index,id)
	if not model.is_ship(id):
		_named_choices.append([box,index,id])


func setup_choices() -> void:
	_named_choices.clear()
	dock_target.clear()
	dock_target.auto_translate_mode=Node.AUTO_TRANSLATE_MODE_DISABLED
	anchor_picker.clear()
	anchor_picker.auto_translate_mode=Node.AUTO_TRANSLATE_MODE_DISABLED
	anchor_picker.add_item(Catalog.t("惯性原点"))
	anchor_picker.set_item_metadata(0,"")
	dock_target.add_item(Catalog.t("选择比较船"))
	dock_target.set_item_metadata(0,"")
	for id in feed.lagrange.visible_ids()+feed.order:
		_add_choice(anchor_picker,id)
		if id!=model.pilot and model.is_ship(id):
			_add_choice(dock_target,id)
	_set_selected(dock_target,model.partner)
	_set_selected(anchor_picker,model.reference)
	dock_target.disabled=game.dock.visible


func _set_selected(box:OptionButton,id:String) -> void:
	for i in box.item_count:
		if box.get_item_metadata(i)==id:
			box.select(i)
			return


func select_ships(ids:Array,mode:="replace") -> void:
	var selection=model.fleet_selection
	if mode=="toggle":
		selection.toggle(ids[0])
	else:
		selection.select(ids,mode=="add")
	selection_changed()


func locate_selection() -> void:
	if addon.focus_round():
		return
	if model.fleet_selection.members.size()>1:
		field.frame_selection(model.fleet_selection.members.keys())
	else:
		field.locate()


func selection_changed() -> void:
	var members:Dictionary=model.fleet_selection.members
	model.selected="" if members.is_empty() else members.keys().back()
	_update_fleet_context()
	model.refresh_track()
	console.next_update=0
	update_values()
	field.refresh()


func _update_fleet_context() -> void:
	addon.clear_round()
	model.review.sync_selection(model.fleet_selection.members)
	if game._formation_selection>=0 and game._formation_selection!=model.fleet_selection.revision:
		game.invalidate()
	if game.editor.journey.formation.button_pressed:
		game.editor.journey.refresh_destinations()
	if game.editor.visible and game.editor.mode.selected==4:
		game._refresh()


func open_formation() -> void:
	if model.fleet_selection.members.is_empty() or game.dock.visible or not game.api.paused or game._pending!="":
		notify(Catalog.t("请先暂停，并选择要转移的飞船。"))
		return
	roster.hide()
	comparison.hide()
	set_layer("plan",true)
	game.editor.mode.select(4)
	game.editor._mode(4)
	game.editor.journey.formation.button_pressed=true
	game._refresh()


func action(kind:String,id:String) -> void:
	if not feed.ready or (id!="" and not model.known(id)):
		return
	if kind=="engage":
		if addon.available:
			set_layer("engage",true)
			addon.panel.designate(id)
		return
	if kind=="basis":
		kind="reference"
	if kind=="focus":
		field.focus_on(id)
	elif kind=="reference":
		field.follow_origin=""
		model.reference=id
		game.reference=id
		if model.plot.active():
			model.plot.choose(model,id,model.plot.rotating)
		_set_selected(anchor_picker,id)
	elif kind=="target":
		if game.dock.visible:
			notify(Catalog.t("固定双船练习不能更换目标。"))
			return
		if id==model.pilot:
			notify(Catalog.t("请另选一个比较对象。"))
			return
		if id!=model.partner and game.editor.mode.selected==2:
			game.invalidate()
		model.partner=id
		_set_selected(dock_target,id)
		field.external()
		if game.editor.mode.selected==2:
			game.editor.target.select(-1)
		if model.is_ship(id):
			_set_selected(game.editor.target,id)
		game._refresh()
	elif kind=="pilot":
		if game.dock.visible or (id!="" and not model.controllable.has(id)):
			return
		if not game._pending.is_empty() and game._verb in ["commit","formation.commit"]:
			notify(Catalog.t("正在确认当前飞船的计划，请稍后接管。"))
			return
		if id!=model.pilot:
			if game._cruise:
				game._stop_seek()
			field.external()
			model.tracked.clear()
			if id==model.partner:
				model.partner=model.pilot
			model.pilot=id
			game.pilot=id
			game.api.select(id)
			game._editor_reset()
			opened.erase("plan")
			setup_choices()
			update_layers()
	elif kind=="select":
		model.fleet_selection.select([id])
		model.selected=id
		_update_fleet_context()
		# Auxiliary control panels must stay bound to the controlled vessel.
	elif kind=="track":
		set_track(id,not model.review.line_enabled(model,id))
		return
	elif kind=="plan":
		if model.pilot=="":
			action("pilot",id)
		elif id!=model.pilot:
			action("target",id)
		open_quick()
		return
	model.refresh_track()
	feed.frame.target=model.partner
	feed.frame.pilot=model.pilot
	feed.frame.proximity=model.ports()
	console.next_update=0
	update_values()
	field.refresh()
	if roster.visible and kind!="select":
		roster.refresh()


func toggle_list() -> void:
	roster.visible=not roster.visible
	if roster.visible:
		comparison.hide()
		roster.refresh()


func set_track(id:String,enabled:bool) -> void:
	model.review.set_line(id,enabled)
	if enabled and not model.review.show_future:
		field.set_paths_visible(true)
	_refresh_lines()


func clear_ship_lines() -> void:
	game.cancel_ship_forecast()
	model.review.clear_ship_lines(model)
	_refresh_lines()


func predict_current() -> void:
	if not game.forecasting() and addon.selected_round()!="":
		field.set_paths_visible(true)
		addon.predict_round()
	else:
		game.forecast()


func _refresh_lines() -> void:
	field.node_hits.clear()
	field.preview_hits.clear()
	model.refresh_track()
	update_values()
	field.refresh()


func toggle_layer(key:String) -> void:
	set_layer(key,not opened.has(key))


func set_layer(key:String,enabled:bool) -> void:
	if not feed.ready:
		return
	if key=="engage" and enabled and not addon.available:
		return
	if enabled:
		if not opened.has(key):
			opened.append(key)
		var panel:Control={"sky":sky_box,"dock":docking,"axes":reference_box,
			"performance":chart_readout,"plan":plan,"fleet":game._fleet,"controls":_layers,"engage":combat_box}[key]
		tools.move_child(panel,0)
		scroll.scroll_vertical=0
		console.pro.hide()
	else:
		opened.erase(key)
	if key=="sky":
		model.sky_open=enabled
		sky.roll.clear()
		sky.clear_pointer()
		if enabled:
			_angles()
	elif key=="dock":
		model.docking=enabled
		if not enabled:
			field.external()
	elif key=="axes":
		model.engagement=enabled
		if enabled:
			model.plot.choose(model,model.reference,false)
		else:
			model.plot.enabled=false
			model.plot.rotating=false
			model.plot.valid=false
			field.follow_origin=""
		model.refresh_track()
	update_layers()
	update_values()
	field.refresh()


func update_layers() -> void:
	for k in layers:
		layers[k].display(opened.has(k))
	sky.visible=model.sky_open
	sky_box.visible=opened.has("sky")
	docking.visible=opened.has("dock")
	reference_box.visible=opened.has("axes")
	chart_readout.visible=opened.has("performance")
	combat_box.visible=opened.has("engage") and addon.available
	plan.visible=opened.has("plan")
	game.editor.visible=plan.visible
	_layers.visible=opened.has("controls")
	game._fleet.visible=game.level.has("benchmark") and opened.has("fleet")
	_pro_layout()
	nav.reset_size()


func _pro_layout() -> void:
	side.visible=not opened.is_empty() and not console.pro.visible
	pro_space.visible=console.pro.visible
	field.refresh.call_deferred()


func clear_layers() -> void:
	for key in opened.duplicate():
		set_layer(key,false)


func toggle_controls() -> void:
	if game.dock.visible:
		notify(Catalog.t("对接练习使用固定配置。"))
		return
	if game.level.has("benchmark") and not game._fleet.visible:
		set_layer("fleet",true)
		return
	if _layers.get_child_count()==0:
		section_title(_layers,"外力与姿态控制","controls")
		for control in game.api.panels.get_children():
			_auxiliary.append(control)
			control.reparent(_layers)
		if _layers.get_child_count()==2:
			note(_layers,"empty","未加载辅助控制器。")
	toggle_layer("controls")


func toggle_pro() -> void:
	if not feed.ready:
		return
	if not console.pro.visible:
		roster.hide()
	console.toggle_pro()
	console._request_readout()


func toggle_terminal() -> void:
	console.toggle_terminal()


func open_plan() -> void:
	if game.pilot=="" or game.dock.visible:
		notify(Catalog.t("此处无法编辑，请在自由飞行场景接管航天器。"))
		return
	roster.hide()
	var was_visible:bool=game.editor.visible and game.editor.mode.selected==0
	set_layer("plan",not was_visible)
	if not was_visible:
		game.editor.mode.select(0)
		game.editor._mode(0)


func open_quick() -> void:
	if game.pilot=="" or game.dock.visible:
		return
	roster.hide()
	set_layer("plan",true)
	var prefer_route:bool=game.editor.journey.has_preset or game.editor.mode.selected==4
	var mode:=4 if prefer_route else (2 if model.pair_ready() and not game.editor.mode.is_item_disabled(2) else 1)
	if mode==2:
		game.editor.target.select(-1)
		_set_selected(game.editor.target,model.partner)
	game.editor.mode.select(mode)
	game.editor._mode(mode)


func pair_view() -> void:
	if not model.pair_ready():
		notify(Catalog.t("请接管一艘船并选择另一艘比较船。"))
		return
	field.go_to("pair")
	var v:Vector3=feed.relative(model.partner,model.pilot).normalized()
	var up:=Vector3.BACK if absf(v.dot(Vector3.BACK))<.98 else Vector3.UP
	field.camera=Geo.look(v.cross(up).normalized(),up,v)
	field.span=field.goal
	field.refresh()


func switch_port() -> void:
	if model.port_view:
		field.external()
		pair_view()
	elif feed.frame.proximity.get("compatible",false):
		field.near.frame_pair=false
		field.exterior_view=field.camera
		field.focus=model.pilot
		field.pan=Vector2.ZERO
		field.near.focus_offset=Vector3.ZERO
		model.port_view=true
		field.zoom=1.
		field.span=field.near.pair_extent()
		field.goal=field.span
	field.refresh()
	update_values()


func draw_dock() -> void:
	if not model.docking or not feed.ready or not feed.frame.proximity.get("compatible",false) or is_finite(model.review.time()):
		return
	var p:Dictionary=feed.frame.proximity
	var screen:Control=field.overlay
	var center:=Vector2(108.,field.size.y-158.)
	var range_m:=maxf(.005,Vector2(p.offset_m[0],p.offset_m[1]).length()*1.25)
	range_m=pow(2.,ceil(log(range_m)/log(2.)))
	screen.draw_rect(Rect2(center-Vector2(81,89),Vector2(162,177)),Color("#080c10ed"))
	for i in range(1,5):
		screen.draw_arc(center,14.*i,0,TAU,60,Color("#596270"),1.,true)
	for dir in [Vector2.RIGHT,Vector2.UP]:
		screen.draw_line(center-62.*dir,center+62.*dir,DIM,1.,true)
	var spot:=center+Vector2(p.offset_m[0],-p.offset_m[1])*56./range_m
	var drift:=Vector2(p.drift_m_s[0],-p.drift_m_s[1])*280./range_m
	screen.draw_line(center,spot,AMBER,1.2,true)
	screen.draw_line(spot,center+(spot-center+drift).limit_length(62.),CYAN,1.6,true)
	screen.draw_circle(spot,4.,AMBER,true,-1.,true)
	field.caption(center-Vector2(0,67),Catalog.t("接口偏移 ±%.1f mm")%(1000.*range_m),CYAN,12,true,screen)
	field.caption(center+Vector2(0,77),Catalog.t("横向 %.1f mm")%(1000.*Vector2(p.offset_m[0],p.offset_m[1]).length()),DIM,12,true,screen)
	if model.port_view:
		var mid:Vector2=field.size*.5
		for i in 4:
			var dir:=Vector2.RIGHT.rotated(i*PI/2.)
			screen.draw_line(mid+dir*11.,mid+dir*60.,CYAN,1.8,true)
		screen.draw_arc(mid,11.,0,TAU,48,CYAN,1.7,true)
		var target:Vector3=field.near.other_point+model.basis_for(model.partner)*model.port_arm(model.partner,true)
		var mark:Vector2=field.near.anchor(target)
		if mark.is_finite():
			screen.draw_dashed_line(mid,mark,AMBER,1.4,4.,true)
			screen.draw_arc(mark,9.,0,TAU,5,AMBER,2.,true)
		field.caption(Vector2(mid.x,field.size.y-26.),Catalog.t("＋ 本船轴线      ◇ 目标接口中心"),DIM,13,true,screen)
	elif game.dock.visible:
		var a:Vector2=field.near.anchor(field.near.self_point)
		var b:Vector2=field.near.anchor(field.near.other_point)
		if a.is_finite() and b.is_finite() and a.distance_to(b)>50.:
			for segment in [[a,b,model.pilot],[b,a,model.partner]]:
				var arm:Vector3=model.port_arm(segment[2],true)
				var ratio:=arm.length()/maxf(.01,float(p.distance))
				var ring:Vector2=segment[0].lerp(segment[1],ratio)
				screen.draw_line(segment[0].lerp(ring,.60),ring,DIM,5.,true)
				screen.draw_arc(ring,6.,0,TAU,24,CYAN,2.,true)


func suggest() -> void:
	var pair:Dictionary=feed.frame.proximity
	if not pair.get("compatible",false):
		return
	var delta:Vector3=pair.displacement
	var rate:Vector3=pair.rate
	for i in 3:
		var dv:float=-rate[i]-clampf(delta[i]/30.,-.05,.05)
		correction[i].value=1000.*(dv if i<2 else -dv)


func translation() -> void:
	if not game.api.paused or not feed.frame.proximity.get("compatible",false) or game.dock.visible:
		notify(Catalog.t("请暂停并选择有兼容接口的自由飞船。"))
		return
	var dv:Vector3=model.port_frame*Vector3(correction[0].value,correction[1].value,-correction[2].value)*.001
	if dv.is_zero_approx():
		notify(Catalog.t("请先输入修正量。"))
		return
	set_layer("plan",true)
	game.editor.mode.select(0)
	game.editor._mode(0)
	game.editor.delay.text="0.1"
	game.editor.set_horizon_seconds(15.)
	game.draft=[{"id":game.next_id(),"kind":"impulse","frame":"inertial","at_s":0.,"duration_s":0.,
			"vector":[dv.x,dv.y,dv.z]}]
	game.editor.render_nodes(0)
	game.preview_plan("manual")


func align_port() -> void:
	if feed.frame.proximity.get("compatible",false):
		model.command_direction(model.pose(model.partner).z,true)


func toggle_axes() -> void:
	model.inertial=not model.inertial
	_angles()
	update_values()
	field.refresh()


func toggle_grid() -> void:
	model.grid=not model.grid
	update_values()
	sky.queue_redraw()


func _angles() -> void:
	var a:=Geo.angles(model.axes(),model.body())
	for i in 3:
		sky_inputs[i].text=String.num(a[i],4)


func _aim() -> void:
	var a:=preload("res://styles/widgets.gd").values(sky_inputs)
	if a.size()!=3 or absf(a[1])>90.:
		notify(Catalog.t("请输入有效角度，仰角范围 ±90°。"))
		return
	model.hold(Geo.pose(model.axes(),a[0],a[1],a[2]))


func toggle_rotation() -> void:
	var anchor:String=model.reference
	if not model.plot.rotating and model.parent_body(anchor)=="":
		notify(Catalog.t("请先选取有主星的参考物体。"))
		return
	model.plot.choose(model,anchor,not model.plot.rotating)
	field.follow_origin=anchor if model.plot.rotating else ""
	field.follow_axes=model.plot.axes
	model.refresh_track()
	field.refresh()
	update_values()


func frame_reference() -> void:
	if model.reference=="":
		field.go_to("all")
		return
	field.focus_on(model.reference)
	if model.plot.valid and model.is_ship(model.reference):
		var reach:=model.radius(model.reference)*10.
		var who:String=model.partner if model.pilot==model.reference else model.pilot
		if who!="":
			reach=maxf(reach,feed.relative(who,model.reference).length()*2.4)
		field.goal=reach
	field.follow_origin=model.reference if model.plot.rotating else ""
	field.follow_axes=model.plot.axes
	field.refresh()


func notify(text:String) -> void:
	toast.text=text
	toast.visible=not text.is_empty()
	toast.tooltip_text=text
	until=Time.get_ticks_msec()+4600


func _process(_delta:float) -> void:
	if game._cruise and game.api.get("seek_reports")==true and game.api.seek_progress>feed.clock:
		_clock_label(Catalog.t("推进中   T + %.3f 天")%(game.api.seek_progress/86400.))
	if toast.visible and Time.get_ticks_msec()>until:
		toast.hide()
	if is_instance_valid(sky_button) and sky_button.visible and game.api.paused:
		var progress:String=game.sky_paths.status()
		sky_button.text=Catalog.t("星体轨迹") if progress=="" else Catalog.t("星体轨迹 · ")+(Catalog.t("重试") if game.sky_paths.failed else Catalog.t("加载中"))
		sky_button.tooltip_text=progress if progress!="" else "按星体设置显示的圈数、时长和星历采样密度。"
	if feed.ready and feed.motion.advance(Time.get_ticks_usec()):
		field.request_refresh()


func distance_text(distance:float) -> String:
	return Solar.distance(distance,true)


func _performance() -> void:
	if model.pilot=="":
		feed.frame.erase("pilot_performance")
		return
	var i:int=feed.slots[model.pilot]
	var tags:Dictionary=feed.bodies[model.pilot].tags
	var total:float=game.api.header.mass_kg[i]
	var dry:=float(tags.get("dry_kg",total))
	var fuel:=maxf(0.,total-dry)
	var exhaust:=float(tags.get("isp_s",0.))*9.80665
	var thrust:=float(tags.get("thrust_n",0.))
	# The backend supplies the current tensor. Only format the rated
	# single-axis acceleration here, without sending gains to the controller.
	var spec:Dictionary=feed.info.ship_types.get(tags.ship_type,{})
	var tensor:Array=game.api.header.get("inertia_kg_m2",{}).get(model.pilot,[])
	var pitch:Variant=tensor[0] if tensor.size()==6 else (tags.fixed_pitch_inertia_kg_m2 if tags.get("fixed_pitch_inertia_kg_m2",0.)>0. else null)
	var alpha:Variant=null
	var torque:Array=tags.get("max_torque_nm",[])
	if tensor.size()==6 and torque.size()==3 and torque.min()>0.:
		var norm_squared:=pow(tensor[0]/torque[0],2.)+pow(tensor[3]/torque[1],2.)+pow(tensor[4]/torque[2],2.)
		if norm_squared>0.:
			alpha=1./sqrt(norm_squared)
	var loads:={}
	for stage in spec.get("tanks",[]):
		var load_kg:=clampf(total-stage.empty_kg,0.,stage.full_kg-stage.empty_kg)
		loads[stage.id]=load_kg
	feed.frame.pilot_performance={"body_id":model.pilot,"ship_type":tags.ship_type,
		"mass_kg":total,"fuel_mass_kg":fuel,"com_body_m":model.center_of_mass(model.pilot),
		"max_acceleration_m_s2":thrust/total if total>0. and thrust>0. else null,
		"remaining_delta_v_m_s":exhaust*log(total/dry) if dry>0. and total>=dry and exhaust>0. else null,
		"full_thrust_duration_s":fuel*exhaust/thrust if thrust>0. and exhaust>0. else null,
		"can_maneuver":model.controllable.has(model.pilot) and fuel>0.,
		"tank_mass_kg":loads,"inertia_kg_m2":pitch,"angular_acceleration_rad_s2":alpha,
		"turn_deg_s":tags.get("spin_rate_deg_s"),"max_rate_deg_s":tags.get("max_rate_deg_s")}


func _clock_label(text:String) -> void:
	var orbit_only:bool=game.level.get("orbit_only",false)
	status.text=(Catalog.t("无碰撞　") if orbit_only else "")+text
	status.add_theme_color_override("font_color",AMBER if orbit_only else TEXT)


func update_values() -> void:
	if not feed.ready or _updating:
		return
	_updating=true
	var at:float=model.review.time()
	var live:=not is_finite(at)
	var steering_live:bool=model.steering.resume_pending
	var busy:bool=not game._pending.is_empty() or not game.api.ready_state or game._cruise or steering_live
	var origin:=display_name(model.reference) if model.reference!="" else Catalog.t("惯性原点")
	var clock_text:="%s   T + %.2f s"%[Catalog.t("暂停") if game.api.paused and not steering_live else Catalog.t("运行"),feed.clock]
	if game._cruise:
		clock_text=Catalog.t("推进中   T + %.3f 天")%[feed.clock/86400.]
		status.tooltip_text=Catalog.t("目标 T + %.3f s")%game._cruise_until
		if game.api.header.get("controllers_active",false):
			status.tooltip_text+=Catalog.t("\n姿态或其他控制仍在运行，长步进会按控制周期更新。")
	elif not game.api.paused and game.actual_rate>0.:
		clock_text="%.2f×   T + %.2f s"%[game.actual_rate,feed.clock]
		status.tooltip_text=Catalog.t("目标倍率 %s×   ·   实际约 %.2f×")%[str(game.api.time_scale),game.actual_rate]
	else:
		status.tooltip_text=Catalog.t("目标倍率 %s×")%str(game.api.time_scale)
	pause.text=Catalog.t("暂停") if game._cruise or steering_live or not game.api.paused else Catalog.t("继续")
	if not rate.has_focus() and game._clock_request=="":
		rate.text=str(game.api.time_scale)
	rate.editable=not busy and not game.dock.visible and not game.at_limit()
	if game.at_limit():
		clock_text=Catalog.t("模拟结束   T + %.3f s")%feed.clock
	_clock_label(clock_text)
	pause.disabled=(busy and not game._cruise and not steering_live) or game.dock.visible or game.at_limit()
	forward.disabled=busy or not game.api.paused or game.at_limit()
	step_field.editable=not forward.disabled
	step_unit.disabled=forward.disabled
	manual.disabled=busy or model.pilot=="" or game.dock.visible or game.at_limit()
	quick.disabled=manual.disabled
	var forecasting:bool=game.forecasting()
	predict.text=Catalog.t("停止预测") if forecasting else (Catalog.t("预测导弹") if addon.selected_round()!="" else Catalog.t("预测"))
	predict.disabled=not forecasting and (busy or not game.api.paused or game.dock.visible or game.at_limit())
	span_button.disabled=busy or not game.api.paused or game.dock.visible or game.at_limit()
	route_button.disabled=busy or not game.api.paused or game.dock.visible or model.pilot==""
	sky_button.visible=game.level.get("rail","")!="" and not game.dock.visible
	sky_button.disabled=busy or not game.api.paused or game.at_limit()
	var count:int=model.fleet_selection.members.size()
	role_line.text=Catalog.t("驾驶  %s      选中  %s      目标  %s      原点  %s")%[model.pilot if model.pilot else "—",
		Catalog.t("%d 艘 · %s")%[count,model.selected] if count>1 else display_name(model.selected),display_name(model.partner) if model.partner else "—",origin]
	read_line.text=readout(model.selected,model.reference)
	console.context(feed.order,model.selected,model.pilot,model.reference,model.primary(model.selected))
	roster.update_details()
	comparison.refresh()
	addon.refresh()
	if chart_readout.visible:
		_performance()
		chart_readout.update()
	if sky_box.visible:
		axis_pick.text=Catalog.t("接口轴") if model.port_view else (Catalog.t("惯性 XYZ") if model.inertial else Catalog.t("轨道 RTN"))
		axis_pick.disabled=model.port_view
		paint(grid_pick,model.grid)
		point_button.disabled=not model.can_aim()
		if not live:
			sky_value.text=Catalog.t("预测轨迹未提供姿态，请返回当前。")
		elif model.attitude(model.subject()).is_empty():
			sky_value.text=Catalog.t("请接管一艘航天器。")
		else:
			var a:=Geo.angles(model.axes(),model.body())
			sky_value.text=Catalog.t("当前    %+.2f°   %+.2f°   %+.2f°")%[a.x,a.y,a.z]
			if model.targets.has(model.pilot):
				var b:=Geo.angles(model.axes(),model.basis_for(model.pilot,"goal"))
				sky_value.text+=Catalog.t("\n目标    %+.2f°   %+.2f°   %+.2f°")%[b.x,b.y,b.z]
			if not feed.bodies[model.subject()].tags.get("rotational",false):
				sky_value.text+=Catalog.t("\n当前对象未启用姿态控制。")
			elif not game.api.commands.has("attitude.hold"):
				sky_value.text+=Catalog.t("\n未加载姿态控制器，仅观察。")
	if docking.visible:
		_update_ports(live,busy)
	if reference_box.visible:
		rotate_key.text=Catalog.t("切至惯性轴") if model.plot.rotating else Catalog.t("切至随轨轴")
		frame_value.text=Catalog.t("原点   %s    /    %s\n机动主星   %s")%[origin,
			"RTN" if model.plot.rotating else "XYZ",model.primary(model.pilot) if model.pilot else "—"]
	slider.editable=not model.times.is_empty() and game.api.paused
	if not model.times.is_empty():
		slider.max_value=model.horizon
	branch.disabled=branch.item_count<=1
	instant.editable=slider.editable
	slider.set_value_no_signal(0. if live else at-feed.clock)
	if not instant.has_focus():
		instant.text="T+%.3f"%(feed.clock if live else at)
	_updating=false


func _update_ports(live:bool,busy:bool) -> void:
	var p:Dictionary=feed.frame.proximity
	var ok:bool=live and p.get("compatible",false)
	port_camera.text=Catalog.t("外部视角") if model.port_view else Catalog.t("接口相机")
	port_camera.disabled=not ok
	align.disabled=not ok or not model.can_aim() or busy
	suggestion.disabled=not ok
	translate.disabled=not ok or not game.api.paused or busy
	var fixed:bool=game.dock.visible
	for node in [align,suggestion,translate,correction_label]:
		node.visible=not fixed
	for box in correction:
		box.get_parent().visible=not fixed
	if not live:
		dock_value.text=Catalog.t("预测时刻无接口姿态，请返回当前。")
	elif p.is_empty():
		dock_value.text=Catalog.t("请接管一艘航天器并选择比较船。")
	elif not ok:
		dock_value.text=Catalog.t("两船接口不匹配\n相对距离  %s\n相对速度  %.5f m/s")%[distance_text(p.distance),p.speed]
	else:
		dock_value.text=(Catalog.t("净距   %+.3f mm     闭合   %+.3f mm/s\n偏移   %+.3f / %+.3f mm\n漂移   %+.3f / %+.3f mm/s\n轴线夹角   %.3f°     滚转差   %+.3f°"))%[
			p.gap_m*1000.,p.closing_m_s*1000.,p.offset_m[0]*1000.,p.offset_m[1]*1000.,
			p.drift_m_s[0]*1000.,p.drift_m_s[1]*1000.,p.angle_deg,p.roll_deg]


func frame_plan() -> void:
	var parent:String=model.primary(model.pilot)
	action("reference",parent)
	current()
	var extent:float=model.future.extent(model.pilot,parent,feed.clock)
	if extent>0.:
		field.fly(extent*2.5,parent)
	else:
		field.frame_orbit(model.pilot)


func setup_prediction() -> void:
	branch.clear()
	for pair in [["base","原轨迹"],["ideal","理想"],["draft","草稿"]]:
		if pair[0]=="ideal" and model.review.ideal.is_empty():
			continue
		if pair[0]=="draft" and model.review.draft.is_empty():
			continue
		branch.add_item(pair[1])
		branch.set_item_metadata(branch.item_count-1,pair[0])
	if model.times.is_empty():
		branch.set_item_text(0,Catalog.t("实况"))
		slider.set_value_no_signal(0.)
	else:
		slider.max_value=model.horizon
		if model.review.draft.is_empty():
			branch.set_item_text(0,Catalog.t("预测") if model.review.nodes.is_empty() else Catalog.t("已确认路线"))
		if game.preview.get("limited_baseline",false) and not model.review.draft.is_empty():
			branch.set_item_text(0,Catalog.t("点火前"))
			branch.select(branch.item_count-1)
	current()


func pin(t:float) -> void:
	if _updating or model.times.is_empty():
		return
	if model.port_view:
		field.external()
	var stamp:=clampf(t if is_finite(t) else feed.clock,feed.clock,model.times[-1])
	model.review.pin(stamp,"right",branch.get_item_metadata(branch.selected))
	cursor_changed()


func current() -> void:
	model.review.current()
	cursor_changed()


func cursor_changed() -> void:
	console.next_update=0
	update_values()
	field.refresh()


func sky_dialog() -> void:
	var box=preload("res://mods/orbit_game/frontend/classic/sky_dialog.gd").new()
	add_child(box)
	box.open(self)


func period_dialog() -> void:
	var box:=AcceptDialog.new()
	add_child(box)
	box.title="未来轨迹"
	box.ok_button_text="预测"
	box.dialog_hide_on_ok=false
	var body:=VBoxContainer.new()
	body.add_theme_constant_override("separation",10)
	box.add_child(body)
	var left:float=game.max_horizon()
	label(body,Catalog.t("预测周期     ")+(Catalog.t("剩余 %.6f 天")%(left/86400.) if is_finite(left) else Catalog.t("不限模拟时长")),CYAN,16)
	var line:=row(body)
	var amount:=LineEdit.new()
	line.add_child(expand(amount))
	var units:=OptionButton.new()
	for text in TIME_LABELS:
		units.add_item(text)
	line.add_child(units)
	var seconds:float=game.forecast_seconds if game.forecast_seconds>0. else game.editor.horizon.text.to_float()*game.editor.time_scale()
	units.select(2 if seconds>=86400. else (1 if seconds>=3600. else 0))
	amount.text=String.num(seconds/TIME_UNITS[units.selected],12)
	amount.tooltip_text="输入正数或科学计数法。1 年按 365 天换算，超出模拟终点时自动截断。"
	if is_finite(left):
		button(line,"到终点",func():
			units.select(0)
			amount.text=String.num(left,12))
	label(body,"预测对象",TEXT,15)
	var scope:=OptionButton.new()
	scope.add_item("仅名册「线」列勾选的飞船")
	scope.add_item("全部飞船和星体")
	scope.add_item("仅星体  ·  直接读取星历")
	scope.set_item_disabled(2,game.level.get("rail","")=="")
	scope.select(0)
	body.add_child(scope)
	var density:=row(body)
	label(density,"采样段数")
	var intervals:=LineEdit.new()
	intervals.placeholder_text="留空自动"
	intervals.text=str(game.forecast_intervals) if game.forecast_intervals>0 else ""
	density.add_child(expand(intervals))
	var tip:=label(body,"选舰自动勾选预测线。手动勾选的线会保留。临时预测编队请点名册「预测所选」。",DIM,14)
	tip.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	tip.custom_minimum_size.x=390
	box.canceled.connect(box.queue_free)
	box.confirmed.connect(func():
		var span:float=amount.text.to_float()*TIME_UNITS[units.selected]
		if not amount.text.is_valid_float() or not is_finite(span) or span<=0.:
			tip.text="请输入大于零的有限时间跨度。"
			return
		var value:=intervals.text.strip_edges()
		if value!="" and (not value.is_valid_int() or value.to_int()<1):
			tip.text="采样段数请填写正整数或留空。"
			return
		game.forecast_seconds=span
		game.forecast_intervals=value.to_int()
		if scope.selected!=0:
			field.set_context(true)
		game.forecast(scope.selected)
		box.queue_free())
	box.popup_centered(Vector2i(450,335))


func step_forward() -> void:
	if forward.disabled:
		return
	if step_field.text.is_valid_float():
		step_field.release_focus()
		game.step_seconds(step_field.text.to_float()*TIME_UNITS[step_unit.selected])
	else:
		notify(Catalog.t("请输入步进时长。"))


func in_game() -> void:
	if not game._pending.is_empty():
		return
	paused_before=(game.api.paused and not model.steering.resume_pending) or game._cruise
	if game._cruise:
		game._stop_seek()
	if not paused_before:
		game._toggle()
	popup_menu.popup_centered()


func _resume() -> void:
	if not paused_before and game.api.paused:
		game._toggle()


func _message(title:String,words:String) -> void:
	var dialog:=AcceptDialog.new()
	add_child(dialog)
	dialog.title=title
	dialog.ok_button_text="关闭"
	var body:=RichTextLabel.new()
	body.custom_minimum_size=Vector2(590,310)
	body.selection_enabled=true
	body.text=words
	dialog.add_child(body)
	dialog.confirmed.connect(dialog.queue_free)
	dialog.canceled.connect(dialog.queue_free)
	dialog.popup_centered_clamped()


func show_events() -> void:
	_message(Catalog.t("本局事件"),Catalog.t("尚无事件。") if game.recent.is_empty() else "\n".join(game.recent.map(game.event_text)))


func help() -> void:
	if addon.available:
		notify(Catalog.t("按 5 展开战斗指挥，使用 Tab 名册分队，右键选择战斗目标。"))
	_message(Catalog.t("飞行操作"),Catalog.t("滚轮缩放，拖动旋转，右键对象打开操作菜单。F 定位，H 全景。\nTab 打开名册。选择对象、切换参考系、指定目标和接管飞船相互独立。\n\n2 天球  /  G 经纬网  /  R 切换 RTN 与 XYZ\n3 对接  /  4 参考系  /  1 收起工具\nM 手动机动  /  空格 暂停或继续  /  Esc 本局菜单\nF2 专业遥测  /  F3 命令终端，输入 help 查看命令\n\n暂停后可预测或预览机动。拖动时间轴查看样本，返回当前后继续操作。计划需单独确认才会执行。")+"\n\n"+Catalog.t("按 M 编辑手动节点。拖动轴向手柄改变 Δv，拖动时钟调整时间。Shift 精调，双击归零，Esc 或右键撤销。"))


func _input(e:InputEvent) -> void:
	if not e is InputEventKey or e.echo or menu.visible:
		return
	if game.editor.handles.active_axis>=0:
		if e.pressed and e.keycode==KEY_ESCAPE:
			game.editor.handles.finish_drag(true)
		get_viewport().set_input_as_handled()
		return
	if game.window_plot.visible:
		if e.pressed and e.keycode==KEY_ESCAPE:
			game.window_plot.hide()
		get_viewport().set_input_as_handled()
		return
	if e.keycode==KEY_ALT:
		field.sky_modifier(e.pressed,e.shift_pressed)
	elif e.keycode==KEY_SHIFT:
		field.preview_modifier(e.pressed)
		field.sky_modifier(e.alt_pressed,e.pressed)
	if not e.pressed:
		return
	var focus:=get_viewport().gui_get_focus_owner()
	if focus is LineEdit or focus is TextEdit:
		if e.keycode==KEY_ESCAPE and focus!=console.command:
			focus.release_focus()
			get_viewport().set_input_as_handled()
		return
	if e.keycode==KEY_TAB:
		toggle_list()
		get_viewport().set_input_as_handled()


func _unhandled_key_input(e:InputEvent) -> void:
	if not e is InputEventKey or not e.pressed or e.echo:
		return
	if game.settings.visible:
		if e.keycode==KEY_ESCAPE:
			game.settings.hide()
		get_viewport().set_input_as_handled()
		return
	if menu.visible:
		if menu.handle_key(e):
			get_viewport().set_input_as_handled()
		return
	var focus:=get_viewport().gui_get_focus_owner()
	if (focus is LineEdit or focus is TextEdit) and e.keycode!=KEY_ESCAPE:
		return
	if e.ctrl_pressed or e.meta_pressed or e.alt_pressed:
		return
	match e.keycode:
		KEY_ESCAPE:
			if field.grabbed!="":
				field.cancel_pointer()
			elif console.dismiss():
				pass
			elif roster.visible:
				roster.hide()
			elif comparison.visible:
				comparison.hide()
			elif is_finite(model.review.time()):
				current()
			else:
				in_game()
		KEY_1: clear_layers()
		KEY_2: toggle_layer("sky")
		KEY_3: toggle_layer("dock")
		KEY_4: toggle_layer("axes")
		KEY_5: toggle_layer("engage")
		KEY_F: locate_selection()
		KEY_H: field.go_to("all")
		KEY_R: toggle_axes()
		KEY_G: toggle_grid()
		KEY_M: open_plan()
		KEY_F2: toggle_pro()
		KEY_F3: toggle_terminal()
		KEY_SPACE:
			if not pause.disabled:
				game._toggle()
		_: return
	get_viewport().set_input_as_handled()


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
		var name := Catalog.t("草稿") if path=="draft" else Catalog.t("原轨迹") if is_finite(review.time()) else Catalog.t("当前")
		if path=="ideal":
			name = Catalog.t("理想")
		elif path=="draft" and review.ideal.has(id):
			name = Catalog.t("实烧预览")
		if not row:
			parts.append(name+Catalog.t(" 缺样"))
			continue
		var speed := Catalog.t("速度未知")
		if row.has("v"):
			speed = distance_text(row.v.length())+"/s"
			if row.p.dot(row.v)!=0:
				speed += Catalog.t(" 接近") if row.p.dot(row.v)<0 else Catalog.t(" 远离")
		parts.append(name+"  "+distance_text(row.p.length())+"  "+speed)
	return "%s / %s    "%[display_name(id),display_name(anchor) if anchor!="" else Catalog.t("惯性系")]+"    ".join(parts)

func restore_panels() -> void:
	for panel in _auxiliary:
		if is_instance_valid(panel):
			panel.reparent(game.api.panels)
	_auxiliary.clear()
