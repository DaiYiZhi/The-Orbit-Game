extends Node
## Optional desktop lab. Removing this package leaves an empty physics viewport.
const Ui = preload("res://styles/widgets.gd")
const G := 6.67430e-11
const CENTER_MASS := 1.6e15
const PATH_ID := "workbench.orbits"
const HUD = preload("res://mods/workbench/frontend/overlay.gd")

var api
var column: VBoxContainer
var hud
var selector: OptionButton
var play: Button
var step: Button
var remove: Button
var demo: Button
var readout: Label
var notice: Label
var form: VBoxContainer
var identifier: LineEdit
var parameters := []
var popup: ConfirmationDialog
var manager: VBoxContainer
var removal := {}
var waiting := {}
var demo_target := ""
var new_target := ""
var orbit_stamp := -INF
var sequence := 1
var show_guides := true


func mount(host) -> void:
	api = host
	column = Ui.card(api.panels,"仿真实验台",Ui.CYAN,"workbench")
	api.locale.attach("workbench",column.get_parent())
	column.add_child(api.locale.picker())
	api.panels.move_child(column.get_parent(),0)
	var strip := Ui.row(column)
	play = Ui.button(strip,"运行",_toggle,true)
	step = Ui.button(strip,"步进 1 s",func(): _request("clock.step",{"ticks":20}))
	Ui.button(strip,"全景",func(): api.viewport_3d.fit_all())
	var line := Ui.row(column)
	selector = OptionButton.new()
	selector.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	selector.fit_to_longest_item = false
	selector.clip_text = true
	selector.item_selected.connect(_select)
	line.add_child(selector)
	var focus := Ui.button(line,"跟随",_focus)
	focus.size_flags_horizontal = Control.SIZE_SHRINK_END
	readout = Ui.label(column,"",Ui.MUTED,13)
	readout.clip_text = true
	demo = Ui.button(column,"载入三体示例",_demo)
	var edit := Ui.row(column)
	Ui.button(edit,"＋ 物体",_show_form)
	remove = Ui.button(edit,"移除",_ask_remove)
	Ui.button(edit,"参考线",_guides)
	if api.frontend_choices().size()>1:
		Ui.button(edit,"面板",_manage)
		manager=VBoxContainer.new()
		manager.visible=false
		column.add_child(manager)
		Ui.label(manager,"仅切换界面，已启用的物理控制会继续运行。",Ui.MUTED,12).autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
		for id in api.frontend_choices():
			if id=="workbench":
				continue
			var choice:=CheckBox.new()
			choice.text=id
			choice.toggled.connect(_toggle_panel.bind(id,choice))
			manager.add_child(choice)
	_build_form()
	notice = Ui.note(column)
	popup = ConfirmationDialog.new()
	popup.title = "移除物体"
	popup.ok_button_text = "移除"
	popup.cancel_button_text = "取消"
	popup.confirmed.connect(_remove)
	add_child(popup)
	hud = HUD.new()
	hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	api.locale.attach("workbench",hud)
	api.viewport_3d.add_child(hud)
	hud.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	hud.setup(api)
	api.snapshot.connect(_sync)
	api.catalog_changed.connect(_catalog)
	api.selection_changed.connect(_selection)
	api.timing_changed.connect(_sync)
	api.step_failed.connect(_step_failed)
	api.event_received.connect(_event)
	api.reply.connect(_reply)
	_catalog()
	_sync()
	if api.ready_state and api.bodies.is_empty():
		_demo()


func _step_failed() -> void:
	_message(tr("推进失败，已暂停。请检查光源和控制载荷。"),true)


func unmount() -> void:
	api.step_failed.disconnect(_step_failed)
	if is_instance_valid(hud):
		hud.queue_free()
	if is_instance_valid(api.viewport_3d):
		api.viewport_3d.set_paths(PATH_ID,[])
	if is_instance_valid(column):
		var panel := column.get_parent()
		panel.get_parent().remove_child(panel)
		panel.queue_free()


func _manage() -> void:
	manager.visible=not manager.visible
	for node in manager.get_children():
		if node is CheckBox:
			node.set_pressed_no_signal(api.frontend_ids().has(node.text))


func _toggle_panel(enabled: bool, id: String, choice: CheckBox) -> void:
	var ok: bool=api.enable_frontend(id) if enabled else api.disable_frontend(id)
	if not ok:
		choice.set_pressed_no_signal(not enabled)
		_message(tr("无法切换面板，请检查当前后端模块。"),true)


func _build_form() -> void:
	form = VBoxContainer.new()
	form.visible = false
	form.add_theme_constant_override("separation",6)
	column.add_child(form)
	identifier = Ui.edit(form,"probe-1","唯一物体 ID")
	parameters = Ui.fields(form,"位置   X / Y / Z   ·   m",[0,305,15],["X","Y","Z"])
	parameters.append_array(Ui.fields(form,"速度   X / Y / Z   ·   m/s",[-18.7,0,0],["Vx","Vy","Vz"]))
	parameters.append_array(Ui.fields(form,"惯性质量 kg   /   引力质量 kg   /   半径 m",[1000,0,5],
			["惯性质量","引力质量","半径"]))
	var line := Ui.row(form)
	Ui.button(line,"确认创建",_spawn,true)
	Ui.button(line,"取消",func(): form.hide())


func _message(text: String, error := false) -> void:
	notice.text = text
	notice.add_theme_color_override("font_color",Ui.ERROR if error else Ui.CYAN)
	notice.visible = not text.is_empty()


func _request(command: String, fields: Dictionary) -> void:
	var key: String = api.send(command,fields)
	if key.is_empty():
		_message(tr("请求未送达，请检查连接。"),true)
	else:
		waiting[key] = command


func _reply(packet: Dictionary) -> void:
	var key: String = str(packet.get("request_id",""))
	if not waiting.has(key):
		return
	var command: String = waiting[key]
	waiting.erase(key)
	if not packet.get("ok",false):
		if command == "body.spawn":
			new_target = ""
			demo_target = ""
		_message(tr("操作未执行，请检查状态、物体 ID 或活动中的载荷。"),true)
	elif command == "body.spawn" and demo_target.is_empty():
		form.hide()
		_message("")


func _event(event: Dictionary) -> void:
	if event.get("kind","") == "contact.begin":
		var ids: Array = event.get("bodies",[])
		_message(tr("接触  ·  %.3f s   %s")%[float(event.time_s)," / ".join(ids)])


func _toggle() -> void:
	_request("runtime_timing",{"paused":not api.paused})


func _guides() -> void:
	show_guides = not show_guides
	orbit_stamp = -INF
	hud.show_guides = show_guides
	_sync()


func _select(i: int) -> void:
	if i >= 0 and i < selector.item_count:
		api.select(selector.get_item_text(i))


func _focus() -> void:
	api.viewport_3d.focus(api.selected)


func _catalog() -> void:
	selector.clear()
	for body in api.bodies:
		selector.add_item(str(body.body_id))
	orbit_stamp = -INF
	_selection(api.selected)


func _selection(id: String) -> void:
	var row: Dictionary = api.body(id)
	selector.select(int(row.get("idx",-1)))
	orbit_stamp = -INF
	_sync()


func _sync() -> void:
	if not is_instance_valid(play):
		return
	play.text = "运行" if api.paused else "暂停"
	play.disabled = not api.ready_state
	selector.disabled = not api.ready_state
	step.disabled = not api.ready_state or not api.paused
	demo.visible = api.bodies.is_empty() and demo_target.is_empty()
	remove.disabled = not api.ready_state or api.body(api.selected).is_empty()
	if not api.ready_state or api.rows.size() != api.bodies.size()*6:
		readout.text = "等待仿真数据"
		return
	if not demo_target.is_empty() and not api.body(demo_target).is_empty():
		var id := demo_target
		demo_target = ""
		api.select(id)
		api.viewport_3d.fit_all()
	elif not new_target.is_empty() and not api.body(new_target).is_empty():
		var id := new_target
		new_target = ""
		api.select(id)
		api.viewport_3d.fit_all()
	var i := int(api.body(api.selected).get("idx",-1))
	var masses: Array = api.header.get("mass_kg",[])
	if i >= 0 and i < masses.size():
		var values: PackedFloat64Array = api.rows
		var speed := Vector3(values[i*6+3],values[i*6+4],values[i*6+5]).length()
		var mass := float(masses[i])
		var display := ("%.4f"%mass) if mass < 1.e7 else str(mass)
		readout.text = "%s kg     /     %.3f m/s"%[display,speed]
	else:
		readout.text = "选择物体以查看状态"
	if float(api.time_s) - orbit_stamp >= .5:
		orbit_stamp = api.time_s
		_orbits()
	hud.queue_redraw()


func _demo() -> void:
	if not api.ready_state or not api.bodies.is_empty() or not demo_target.is_empty():
		return
	demo_target = "probe"
	demo.hide()
	# Deliberately compact demonstration. The masses and radii are illustrative.
	_request("body.spawn",{"body":{"id":"sun","gravity_mass_kg":CENTER_MASS,"inertial_mass_kg":CENTER_MASS,
			"radius_m":115.,"angular_velocity_rad_s":[0.,0.,.037]}})
	_orbiter("moon",360.,3.67,.20,3.e11,3.e11,29.)
	_orbiter("probe",240.,.54,.36,1000.,0.,6.)


func _orbiter(id: String, radius: float, phase: float, inclination: float, mass: float,
		gravity: float, shape: float) -> void:
	var speed := sqrt(G*(CENTER_MASS+gravity)/radius)
	var body := {"id":id,"radius_m":shape,"gravity_mass_kg":gravity,"inertial_mass_kg":mass,
		"position_m":[radius*cos(phase),radius*sin(phase)*cos(inclination),radius*sin(phase)*sin(inclination)],
		"velocity_m_s":[-speed*sin(phase),speed*cos(phase)*cos(inclination),speed*cos(phase)*sin(inclination)]}
	if gravity == 0.:
		body.inertia_kg_m2 = [1.,1.,1.,0.,0.,0.]
	_request("body.spawn",{"body":body})


func _show_form() -> void:
	if not form.visible:
		while not api.body("probe-%d"%sequence).is_empty():
			sequence += 1
		identifier.text = "probe-%d"%sequence
	form.visible = not form.visible


func _spawn() -> void:
	var p := Ui.values(parameters)
	var id := identifier.text.strip_edges()
	if id.is_empty() or not api.body(id).is_empty():
		_message(tr("请输入未使用的物体 ID。"),true)
		return
	if p.is_empty() or p[6] <= 0. or p[7] < 0. or p[8] < 0.:
		_message(tr("请检查数值。惯性质量须为正，引力质量和半径不得为负。"),true)
		return
	var body := {"id":id,"position_m":p.slice(0,3),"velocity_m_s":p.slice(3,6),
		"inertial_mass_kg":p[6],"gravity_mass_kg":p[7],"radius_m":p[8]}
	if p[8] > 0.:
		var moment: float = .4*p[6]*p[8]*p[8]
		body.inertia_kg_m2 = [moment,moment,moment,0.,0.,0.]
	new_target = id
	_request("body.spawn",{"body":body})


func _ask_remove() -> void:
	var row: Dictionary = api.body(api.selected)
	if not row.is_empty():
		removal = {"id":api.selected,"generation":int(row.generation)}
		popup.dialog_text = tr("移除 %s？")%api.selected
		popup.popup_centered()


func _remove() -> void:
	_request("body.remove",{"body":removal})


func _relative(a: int, b: int, column: int) -> Vector3:
	var r: PackedFloat64Array = api.rows
	a = 6*a+column
	b = 6*b+column
	return Vector3(r[a]-r[b],r[a+1]-r[b+1],r[a+2]-r[b+2])


func _orbits() -> void:
	# Osculating ellipses visualize the current two-body elements. They are
	# neither a trajectory forecast nor an authority for physics events.
	var curves := []
	var source := -1
	var strongest := 0.
	if show_guides:
		for i in api.bodies.size():
			var m := float(api.bodies[i].m)
			if m > strongest:
				strongest = m
				source = i
	if source >= 0:
		for i in api.bodies.size():
			var body: Dictionary = api.bodies[i]
			if i == source or (api.bodies.size() > 48 and body.body_id != api.selected):
				continue
			var p := _relative(i,source,0)
			var v := _relative(i,source,3)
			var h := p.cross(v)
			var mu := G*(strongest+float(body.m))
			if p.length_squared() < 1.e-12 or h.length_squared() < 1.e-12:
				continue
			var e := v.cross(h)/mu - p.normalized()
			var ecc := e.length()
			if not is_finite(ecc) or ecc >= .998:
				continue
			var major := e.normalized() if ecc > 1.e-5 else p.normalized()
			var minor := h.normalized().cross(major)
			var a := h.length_squared()/mu/(1.-ecc*ecc)
			var b := a*sqrt(1.-ecc*ecc)
			var points := PackedVector3Array()
			for j in 193:
				var angle := j*TAU/192.
				points.append(major*(a*(cos(angle)-ecc)) + minor*(b*sin(angle)))
			var color: Color = api.viewport_3d.body_color(body.body_id)
			color.a = .74 if body.body_id == api.selected else .43
			curves.append({"origin":api.bodies[source].body_id,"points_m":points,"color":color})
	api.viewport_3d.set_paths(PATH_ID,curves)
