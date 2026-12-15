extends Control
## The menu consumes only the level and hull descriptions supplied by the server.
const Ui = preload("res://styles/widgets.gd")
const Artwork = preload("res://mods/orbit_game/frontend/title_art.gd")
const Surface = preload("res://mods/orbit_game/frontend/title.gdshader")
const Designer = preload("res://mods/orbit_game/frontend/designer.gd")
const DESIGN := ["dry_kg","fuel_kg","isp_s","thrust_n","radius_m"]

var owner_mod
var backdrop := ColorRect.new()
var card := PanelContainer.new()
var missions: OptionButton
var hulls: OptionButton
var description: Label
var details: Label
var hardware: Label
var feedback: Label
var builder: VBoxContainer
var edits := []
var launch: Button
var custom: CheckBox
var retry: Button
var ship_override := false
var _ship_controls: VBoxContainer
var busy := false
var designer = Designer.new()


func setup(game) -> void:
	owner_mod = game
	theme = Ui.build_theme()
	mouse_filter = Control.MOUSE_FILTER_STOP
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(backdrop)
	backdrop.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	backdrop.material = ShaderMaterial.new()
	backdrop.material.shader = Surface
	var art := Artwork.new()
	add_child(art)
	art.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	art.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var align := CenterContainer.new()
	add_child(align)
	align.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	align.anchor_left = .53
	align.anchor_right = .98
	align.offset_left = 0.
	align.offset_right = 0.
	align.add_child(card)
	card.custom_minimum_size.x = 460.
	card.add_theme_stylebox_override("panel", Ui.box(Color("#0a1729f4"),Color("#34465f"),22,30))
	var stack := VBoxContainer.new()
	stack.add_theme_constant_override("separation",14)
	card.add_child(stack)
	Ui.label(stack,"F L I G H T     /     0 1",Ui.CYAN,13)
	Ui.label(stack,"选择任务",Ui.INK,28)
	missions = _picker(stack,_mission)
	description = _description(stack,Ui.INK)
	details = _description(stack,Ui.MUTED)
	stack.add_child(HSeparator.new())
	_ship_controls=VBoxContainer.new()
	_ship_controls.add_theme_constant_override("separation",10)
	stack.add_child(_ship_controls)
	var bottom:=stack
	stack=_ship_controls
	var line := Ui.row(stack)
	var name_label := Ui.label(line,"出发船型",Ui.INK,18)
	name_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	custom = CheckBox.new()
	custom.text = "自定义参数"
	custom.toggled.connect(_customize)
	line.add_child(custom)
	hulls = _picker(stack,_hull)
	hardware = _description(stack,Ui.MUTED)
	Ui.button(stack,"船型设计器",func(): designer.open())
	builder = VBoxContainer.new()
	builder.visible = false
	builder.add_theme_constant_override("separation",7)
	stack.add_child(builder)
	edits = Ui.fields(builder,"干质量 kg   /   初始推进剂 kg   /   比冲 s",
			[4000,8000,1200],["干质量","推进剂","比冲"])
	edits.append_array(Ui.fields(builder,"额定推力 N   /   碰撞半径 m",[120000,5],["推力","半径"]))
	var storage := Ui.row(builder)
	Ui.button(storage,"保存本地船型",_save_ship)
	Ui.button(storage,"读取船型",_load_ship)
	stack=bottom
	feedback = Ui.note(stack)
	launch = Ui.button(stack,"正在读取任务…",_launch,true)
	launch.custom_minimum_size.y = 50
	launch.disabled = true
	launch.add_theme_font_size_override("font_size",17)
	retry = Ui.button(stack,"重新读取目录",func(): owner_mod.catalog())
	retry.hide()
	add_child(designer)
	designer.setup(self)
	resized.connect(_layout)
	_layout()


func _description(parent: Control, ink: Color) -> Label:
	var text := Ui.label(parent,"",ink,14)
	text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	return text


func _picker(parent: Control, handler: Callable) -> OptionButton:
	var select := OptionButton.new()
	select.fit_to_longest_item = false
	select.clip_text = true
	select.custom_minimum_size.y = 44
	select.add_theme_font_size_override("font_size",16)
	select.item_selected.connect(handler)
	parent.add_child(select)
	return select


func _layout() -> void:
	backdrop.material.set_shader_parameter("extent",size)
	card.custom_minimum_size.x = clampf(size.x*.34,390.,530.)


func populate() -> void:
	var old: String = missions.get_item_metadata(missions.selected) if missions.selected >= 0 else "solar"
	missions.clear()
	hulls.clear()
	var selected := -1
	for i in owner_mod.levels.size():
		var row: Dictionary = owner_mod.levels[i]
		var available: bool = row.get("available",true)
		missions.add_item(str(row.title)+("" if available else "   ·   不可用"))
		missions.set_item_metadata(i,str(row.id))
		if available and (selected < 0 or row.id == old):
			selected = i
	hulls.add_item("沿用任务配置")
	hulls.set_item_metadata(0,"")
	for hull in owner_mod.ships:
		hulls.add_item(str(hull.name))
		hulls.set_item_metadata(hulls.item_count-1,str(hull.id))
	hulls.select(0)
	set_loading(false)
	if missions.item_count == 0:
		error("尚未找到可用的任务。",true)
		launch.disabled = true
		return
	missions.select(maxi(0,selected))
	_mission(missions.selected)
	_hull(0)


func _mission(index: int) -> void:
	var data: Dictionary = owner_mod.levels[index]
	_ship_controls.visible=data.id!="docking"
	description.text = str(data.get("summary",""))
	var epoch := str(data.get("epoch",""))
	var seconds := float(data.get("coverage_s",0.))
	var span := "多体引力" if seconds==0. else ("%.0f 天"%(seconds/86400.) if seconds>86400. else "%.1f h"%(seconds/3600.))
	if data.id=="docking":
		span="固定双船配置"
	details.text = "%s   /   %d 艘   /   %s\n%s"%[str(data.get("primary","")).to_upper(),int(data.get("count",0)),span,epoch]
	launch.disabled = busy or not data.get("available",true)
	error(str(data.get("reason","")) if not data.get("available",true) else "")


func _hull(index: int) -> void:
	ship_override = index > 0
	if not ship_override:
		hardware.text = "按任务配置分配各船。可替换当前驾驶的飞船。"
		return
	var data: Dictionary = owner_mod.ships[index-1]
	hardware.text = "干质量 %.0f kg   /   推进剂 %.0f kg\n推力 %.2f kN   /   比冲 %.0f s   /   半径 %.2f m"%[
		float(data.dry_kg),float(data.fuel_kg),float(data.thrust_n)/1000.,float(data.isp_s),float(data.radius_m)]
	for i in DESIGN.size():
		edits[i].text = str(data[DESIGN[i]])


func _customize(enable: bool) -> void:
	builder.visible = enable
	hardware.visible = not enable
	if enable and hulls.item_count > 1 and not ship_override:
		hulls.select(1)
		_hull(1)


func error(message: String, reconnect := false) -> void:
	feedback.text = message
	feedback.visible = not message.is_empty()
	feedback.add_theme_color_override("font_color",Ui.ERROR)
	retry.visible = reconnect


func set_loading(value: bool) -> void:
	busy = value
	launch.text = "正在装配任务…" if value else "开始飞行   →"
	launch.disabled = value or missions.selected < 0
	hulls.disabled = value
	missions.disabled = value
	custom.disabled = value
	if value:
		error("")


func _launch() -> void:
	if busy or missions.selected < 0:
		return
	if missions.get_item_metadata(missions.selected)=="docking":
		owner_mod.load_level("docking")
		return
	var design := {}
	if custom.button_pressed:
		var values := Ui.values(edits)
		if values.is_empty() or values[0] <= 0 or values[1] < 0 or values[2] <= 0 or values[3] <= 0 or values[4] <= 0:
			error("请检查参数。推进剂可为零，其它参数必须为正。")
			return
		for i in DESIGN.size():
			design[DESIGN[i]] = values[i]
	owner_mod.load_level(missions.get_item_metadata(missions.selected),hulls.get_item_metadata(hulls.selected),design)


func _save_ship() -> bool:
	var data := Ui.values(edits)
	if data.is_empty() or data[0] <= 0 or data[1] < 0 or data[2] <= 0 or data[3] <= 0 or data[4] <= 0:
		error("请先填写有效的船型参数。")
		return false
	var save := ConfigFile.new()
	save.set_value("hull","parameters",data)
	save.set_value("hull","template",hulls.get_item_metadata(hulls.selected))
	if save.save("user://orbit_hull_v1.cfg") != OK:
		error("无法写入本地船型。")
		return false
	error("已保存到本地船型槽。")
	feedback.add_theme_color_override("font_color",Ui.CYAN)
	return true


func _load_ship() -> bool:
	var save := ConfigFile.new()
	if save.load("user://orbit_hull_v1.cfg") != OK:
		error("本地尚无已保存的船型。")
		return false
	var values = save.get_value("hull","parameters",[])
	if not values is Array or values.size() != edits.size():
		error("本地船型格式不匹配。")
		return false
	for value in values:
		if not (value is float or value is int) or not is_finite(float(value)):
			error("船型中存在无效参数。")
			return false
	for i in hulls.item_count:
		if hulls.get_item_metadata(i) == save.get_value("hull","template",""):
			hulls.select(i)
			_hull(i)
			break
	for i in values.size():
		edits[i].text = str(values[i])
	error("船型已读取，启动前可继续修改。")
	feedback.add_theme_color_override("font_color",Ui.CYAN)
	return true
