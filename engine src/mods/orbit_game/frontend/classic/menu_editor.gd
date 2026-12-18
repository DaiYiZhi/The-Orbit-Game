extends CenterContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## The editor stays available via F6 even if a custom layout hides its button.
var menu
var ui
var source := CodeEdit.new()
var message: Label
var fields := {}
var presets := OptionButton.new()
var original := ""
var loaded := ""
var baseline := {}
var selected_default := ""
var save: Button
var updating := false
var shade := ColorRect.new()


func setup(owner_menu) -> void:
	menu = owner_menu
	ui = menu.ui
	z_index = 5
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = MOUSE_FILTER_STOP
	# Keep text in the underlying scene list out of the editor's glass.
	shade.color = Color("#03070bc2")
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	menu.add_child(shade)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.z_index = 4
	visibility_changed.connect(func(): shade.visible = visible)
	var card = ui.surface(self,20,true,true)
	var column := VBoxContainer.new()
	column.custom_minimum_size = Vector2(920,540)
	column.add_theme_constant_override("separation",12)
	card.add_child(column)
	var top = ui.row(column)
	ui.expand(ui.label(top,"自定义主菜单",ui.TEXT,23))
	ui.label(top,"F5  重新载入     /     F6  打开编辑器",ui.DIM,14)
	ui.button(top,"×",hide)
	ui.divider(column)
	var body = ui.row(column,22)
	body.size_flags_vertical = SIZE_EXPAND_FILL
	var quick := VBoxContainer.new()
	quick.custom_minimum_size.x = 272
	quick.add_theme_constant_override("separation",9)
	body.add_child(quick)
	ui.label(quick,"常用设置",ui.CYAN,16)
	for item in [["Brand","品牌"],["Heading","场景标题"]]:
		var row = ui.row(quick)
		ui.label(row,item[1]).custom_minimum_size.x = 72
		var edit := LineEdit.new()
		fields[item[0]] = edit
		row.add_child(ui.expand(edit))
		edit.text_changed.connect(func(_v): sync_text())
	var first = ui.row(quick)
	ui.label(first,"默认场景").custom_minimum_size.x = 72
	presets.fit_to_longest_item = false
	presets.clip_text = true
	first.add_child(ui.expand(presets))
	presets.item_selected.connect(func(_i): sync_text())
	for item in [["primary","主要操作"],["accent","选中强调"],["sky","背景底色"]]:
		var row = ui.row(quick)
		ui.expand(ui.label(row,item[1]))
		var swatch := ColorPickerButton.new()
		swatch.custom_minimum_size = Vector2(108,28)
		swatch.edit_alpha = false
		fields[item[0]] = swatch
		row.add_child(swatch)
		swatch.color_changed.connect(func(_v): sync_text())
	for item in [["swap","场景列表靠右"],["glass","磨砂详情卡"],["stars","星空背景"],["motion","轨道标记缓慢移动"]]:
		var toggle := CheckButton.new()
		toggle.text = item[1]
		fields[item[0]] = toggle
		quick.add_child(toggle)
		toggle.toggled.connect(func(_v): sync_text())
	var right := VBoxContainer.new()
	right.add_theme_constant_override("separation",8)
	body.add_child(ui.expand(right))
	var tools = ui.row(right)
	ui.expand(ui.label(tools,"配置 JSON",ui.CYAN,16))
	ui.button(tools,"展开配置",expand_document)
	ui.button(tools,"填入示例",example)
	ui.button(tools,"恢复内置",func(): load_text(menu.builtin()))
	source.gutters_draw_line_numbers = true
	source.size_flags_vertical = SIZE_EXPAND_FILL
	source.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	source.add_theme_font_size_override("font_size",14)
	right.add_child(source)
	source.focus_exited.connect(read_fields)
	ui.label(right,"可改文字、布局、动作和快捷键。预览后按 F6 继续编辑。",ui.DIM,13)
	message = ui.label(column,"",ui.AMBER,14)
	message.clip_text = true
	message.custom_minimum_size.y = 22
	var bottom = ui.row(column)
	ui.button(bottom,"撤销本次修改",undo_changes)
	ui.expand(ui.label(bottom,"个人配置   /   user://flight-menu.json",ui.DIM,13)).tooltip_text = menu.custom_path
	ui.button(bottom,"预览",preview)
	save = ui.button(bottom,"保存并应用",store_config,true)
	save.disabled = menu.custom_path.is_empty()
	save.tooltip_text = menu.custom_path if not save.disabled else "从 Operator 启动后可保存到个人数据目录。"
	hide()


func open() -> void:
	show()
	if original.is_empty():
		original = menu.current_json
		loaded = menu.Config.read(menu.custom_path) if not menu.custom_path.is_empty() and FileAccess.file_exists(menu.custom_path) else ""
		load_text(loaded if not loaded.is_empty() else original)
	else:
		read_fields()


func load_text(raw: String) -> void:
	source.text = raw
	source.clear_undo_history()
	read_fields()


func read_fields() -> void:
	if updating or not visible:
		return
	var c = menu.Config.new()
	if not c.parse(source.text):
		message.text = c.error
		return
	updating = true
	baseline = JSON.parse_string(source.text)
	fields.Brand.text = c.items.Brand.text
	fields.Heading.text = c.items.Heading.text
	fields.swap.button_pressed = c.items.Browser.get_index()>c.items.Card.get_index()
	fields.glass.button_pressed = c.values.style.glass
	fields.stars.button_pressed = c.values.background.stars
	fields.motion.button_pressed = c.values.background.marker_speed!=0.
	for key in ["primary","accent","sky"]:
		fields[key].color = Color(c.values.palette[key])
	fields.swap.disabled = c.items.Browser.get_parent()!=c.items.Body or c.items.Card.get_parent()!=c.items.Body
	presets.clear()
	presets.add_item("按列表顺序")
	presets.set_item_metadata(0,"")
	presets.select(0)
	for scene in menu.catalog:
		if c.values.scenes.hidden.has(scene.id):
			continue
		presets.add_item(c.values.scenes.titles.get(scene.id,Catalog.t(scene.title)))
		var i := presets.item_count-1
		presets.set_item_metadata(i,scene.id)
		if c.values.scenes.first==scene.id:
			presets.select(i)
	selected_default = presets.get_item_metadata(presets.selected)
	message.text = ""
	c.root.free()
	updating = false


func sync_text() -> void:
	if updating or baseline.is_empty():
		return
	var json := JSON.new()
	if json.parse(source.text)!=OK or json.data!=baseline:
		message.text = "请先修正右侧 JSON，保留当前输入。"
		return
	var data: Dictionary = json.data
	var c = menu.Config.new()
	if not c.parse(source.text):
		message.text = c.error
		return
	for id in ["Brand","Heading"]:
		if fields[id].text!=c.items[id].text:
			data.get_or_add("nodes",{}).get_or_add(id,{})["text"] = fields[id].text
	if not fields.swap.disabled and fields.swap.button_pressed!=(c.items.Browser.get_index()>c.items.Card.get_index()):
		var order: Array = c.items.Body.get_children().map(func(item): return str(item.name))
		var a: int = c.items.Browser.get_index()
		var b: int = c.items.Card.get_index()
		order[a] = "Card"
		order[b] = "Browser"
		data.get_or_add("nodes",{}).get_or_add("Body",{})["children"] = order
	for key in ["primary","accent","sky"]:
		if not fields[key].color.is_equal_approx(Color(c.values.palette[key])):
			data.get_or_add("palette",{})[key] = "#"+fields[key].color.to_html()
	if fields.glass.button_pressed!=c.values.style.glass:
		data.get_or_add("style",{})["glass"] = fields.glass.button_pressed
	if fields.stars.button_pressed!=c.values.background.stars:
		data.get_or_add("background",{})["stars"] = fields.stars.button_pressed
	if fields.motion.button_pressed!=(c.values.background.marker_speed!=0.):
		data.get_or_add("background",{})["marker_speed"] = .012 if fields.motion.button_pressed else 0.
	var first: String = presets.get_item_metadata(presets.selected)
	if first!=selected_default:
		data.get_or_add("scenes",{})["first"] = first
		selected_default = first
	c.root.free()
	baseline = data
	source.text = JSON.stringify(data,"  ",false)
	message.text = "尚未保存"


func expand_document() -> void:
	var c = menu.Config.new()
	if not c.parse(source.text):
		message.text = c.error
		return
	load_text(JSON.stringify(c.describe(),"  ",false))
	c.root.free()


func example() -> void:
	var path := "res://mods/orbit_game/frontend/classic/mint.json"
	var raw: String = menu.Config.read(path)
	if raw.is_empty():
		message.text = "未找到示例配置 menus/mint.json"
		return
	load_text(raw)


func preview() -> void:
	message.text = menu.apply_json(source.text)
	if message.text.is_empty():
		hide()


func undo_changes() -> void:
	var error: String = menu.apply_json(original)
	if error.is_empty():
		load_text(original)
	else:
		message.text = error


func store_config() -> void:
	var path: String = menu.custom_path
	if path.is_empty():
		return
	if FileAccess.file_exists(path):
		var disk: String = menu.Config.read(path)
		var empty_file := FileAccess.open(path,FileAccess.READ) if disk.is_empty() else null
		if disk!=loaded or (disk.is_empty() and (not empty_file or empty_file.get_length()!=0)):
			message.text = "文件已变动或无法读取，请关闭编辑器并按 F5 重新载入。"
			return
	elif not loaded.is_empty():
		message.text = "配置文件已移走，请按 F5 重新载入。"
		return
	message.text = menu.apply_json(source.text)
	if not message.text.is_empty():
		return
	if DirAccess.make_dir_recursive_absolute(path.get_base_dir())!=OK:
		message.text = "无法创建菜单目录，当前仅为预览。"
		return
	var saved: String = source.text
	var data: Dictionary = JSON.parse_string(saved)
	if data.get("schema")=="cde2.flight-menu.v1":
		data.schema = menu.config.values.schema
		saved = JSON.stringify(data,"  ",false)
	var temporary := path+"."+str(Time.get_ticks_usec())+".tmp"
	var file := FileAccess.open(temporary,FileAccess.WRITE)
	if file:
		file.store_string(saved)
		file.flush()
		var success := file.get_error()==OK
		file.close()
		if success and DirAccess.rename_absolute(temporary,path)==OK:
			original = ""
			hide()
			menu.warn(Catalog.t("主菜单已保存"))
			return
		DirAccess.remove_absolute(temporary)
	message.text = "保存失败，当前仅为预览，磁盘原配置保留。"
