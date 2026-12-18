extends Window
## An optional loadout editor in flight. No clock, scenario or map is owned here.
const U = preload("res://mods/orbit_game/frontend/addons/orbit_combat/style.gd")
var game
var data: Dictionary={}
var hull: OptionButton
var ship_name: LineEdit
var alert: Label
var stats: Label
var textbox: TextEdit
var quick: VBoxContainer
var changes: Dictionary={}
var current_design: Dictionary={}
var export_data: Dictionary={}
var edit:=0
var pending_action:=""
var raw_visible:=false
var toggle: Button
var files:=FileDialog.new()
var draft_dirty:=false
var slot:=""


func setup(owner_game) -> void:
	game=owner_game
	title="战斗配装"
	visible=false
	exclusive=true
	transient=true
	unresizable=false
	min_size=Vector2i(590,420)
	close_requested.connect(close)
	var root:=U.column(self,10)
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT,Control.PRESET_MODE_MINSIZE,16)
	var row:=U.row(root)
	hull=U.choice(row,{},_load_preset)
	U.button(row,"读取设计",open_file)
	U.button(row,"导出船型",validate.bind("save"))
	U.line(root,"保留本局所有飞船的当前位置、速度、推进性能与碰撞体。配装只改变武器、HP、弹舱和受弹投影。",U.GOLD,13,true)
	quick=U.scroll(root)
	textbox=TextEdit.new()
	textbox.size_flags_vertical=Control.SIZE_EXPAND_FILL
	textbox.wrap_mode=TextEdit.LINE_WRAPPING_BOUNDARY
	textbox.text_changed.connect(_edit)
	root.add_child(textbox)
	textbox.hide()
	var tools:=U.row(root)
	toggle=U.button(tools,"完整 JSON",_toggle_raw)
	U.button(tools,"校验性能",validate.bind("check"))
	U.stretch(U.button(tools,"应用配装",validate.bind("apply"),true))
	stats=U.line(root,"",U.BLUE,13,true)
	alert=U.line(root,"",U.DIM,13,true)
	add_child(files)
	files.access=FileDialog.ACCESS_FILESYSTEM
	files.filters=PackedStringArray(["*.json ; 舰型 JSON"])
	files.file_selected.connect(_file_selected)


func open(key: String,design: Dictionary) -> void:
	slot=key
	title="战斗配装   /   "+str({"blue":"己方默认","red":"敌方默认"}.get(slot,slot))
	data=game.catalog
	var options: Dictionary={}
	for item in data.classes:
		options[item.id]=item.name
	U.reset_options(hull,options)
	_set_design(design)
	_show_raw(false)
	quick.get_parent().scroll_vertical=0
	alert.text=""
	popup_centered_clamped(Vector2i(820,665),.94)


func close() -> void:
	edit+=1
	hide()


func _load_preset(id: String) -> void:
	for d in data.classes:
		if d.id==id:
			_set_design(d)
			return


func _edit(_text: String="") -> void:
	edit+=1
	draft_dirty=true
	stats.text="草稿有改动   ·   校验后更新性能"


func _set_design(d: Dictionary) -> void:
	edit+=1
	d=d.duplicate(true)
	current_design=d
	U.choose(hull,d.id)
	U.wipe(quick)
	changes.clear()
	var top:=U.row(quick)
	U.line(top,"舰型名",U.DIM,14)
	ship_name=U.entry(top,d.name,130.)
	ship_name.alignment=HORIZONTAL_ALIGNMENT_LEFT
	ship_name.text_changed.connect(_edit)
	U.line(top,"ID    "+d.id,U.BLUE,13)
	_fields("舰体与受弹投影",d.hull,["hp","laser_threshold_hp_s","length_m","width_m","height_m"],
		["舰体 HP","激光阈值 HP/s","长度 m","宽度 m","高度 m"])
	for gun in d.guns:
		_fields("炮塔   /   "+gun.id,gun,["speed_m_s","rounds","burst","reload_s","arc_deg","slew_deg_s",
			"azimuth_mrad","elevation_mrad","speed_sigma_m_s","damage_hp"],
			["炮速 m/s","备弹","齐射弹数","装填 s","射界半角 °","转速 °/s","水平 σ mrad","垂直 σ mrad","初速 σ m/s","基础伤害"])
	for laser in d.lasers:
		_fields("激光   /   "+laser.id,laser,["power_hp_s","period_m"],["功率 HP/s","衰减周期 m"])
	_fields("点防御激光",d.defense,["power_hp_s","period_m"],["功率 HP/s","衰减周期 m"])
	if d.has("bay"):
		_fields("内置弹舱",d.bay,["capacity","salvo_limit","reload_s"],["容量","批量上限","间隔 s"])
		for batch in d.bay.cargo:
			var child: Dictionary=batch.craft
			_fields(("无人机   /   " if child.role=="drone" else "导弹   /   ")+child.name,
				batch,["count","eject_m_s","spacing_m"],["数量","出舱 m/s","间距 m"])
			_fields("",child.hull,["hp","laser_threshold_hp_s"],["舰体 HP","激光阈值 HP/s"])
			_fields("",child.drive,["dry_kg","fuel_kg","thrust_n","isp_s"],["干质量 kg","燃料 kg","推力 N","比冲 s"])
			if child.role=="missile":
				_fields("弹头   /   近炸距离为 0 时仅碰炸",child.warhead,
					["damage_hp","proximity_m","intercept_proximity_m","fragment_count","fragment_damage_hp",
					"fragment_speed_m_s","fragment_range_m"],
					["碰炸 HP","对舰近炸 m","反导近炸 m","破片数量","每片基础 HP","球壳扩张 m/s","最大半径 m"])
				for key in child.parts:
					_fields("",child.parts[key],["hp"],[str(key)+" HP"])
	U.line(quick,"打开完整 JSON 可增删炮塔、调整挂点位置与轴向，或增减弹舱内的型号。",U.DIM,13,true)
	textbox.text=JSON.stringify(d,"  ",false,true)
	draft_dirty=false
	stats.text="参数单位为 SI   ·   激光每隔一个连续衰减周期变为 ¼"


func _fields(title: String, obj: Dictionary, keys: Array, labels: Array) -> void:
	if title!="":
		U.rule(quick)
		U.line(quick,title,U.BLUE,15)
	var row: HBoxContainer
	for i in keys.size():
		if i%3==0:
			row=U.row(quick,12)
		var col:=U.column(row,2)
		U.stretch(col)
		U.line(col,labels[i],U.DIM,13)
		var input:=U.entry(col,str(obj[keys[i]]),78.)
		input.text_changed.connect(_edit)
		changes[input]={"reference":obj,"key":keys[i],"label":labels[i]}


func _read() -> Dictionary:
	if raw_visible:
		var parsed:=JSON.new()
		if parsed.parse(textbox.text)!=OK or not parsed.data is Dictionary:
			note("JSON 第 %d 行   %s"%[parsed.get_error_line(),parsed.get_error_message()],true)
			return {}
		return parsed.data
	for entry in changes:
		var link: Dictionary=changes[entry]
		if not entry.text.is_valid_float() or not is_finite(entry.text.to_float()):
			note("数值无效   "+link.label,true)
			entry.grab_focus()
			return {}
		link.reference[link.key]=entry.text.to_float()
	current_design.name=ship_name.text.strip_edges()
	return current_design


func _toggle_raw() -> void:
	if raw_visible:
		validate("form")
	else:
		var design:=_read()
		if design.is_empty():
			return
		textbox.text=JSON.stringify(design,"  ",false,true)
		_show_raw(true)


func _show_raw(on: bool) -> void:
	raw_visible=on
	textbox.visible=on
	quick.get_parent().visible=not on
	toggle.text="返回参数表" if on else "编辑完整 JSON"


func validate(action: String) -> void:
	var design:=_read()
	if design.is_empty():
		return
	var key: String=game.query("configure",{"class":U.value(hull),"design":design})
	if key!="":
		pending_action=action


func validated(result: Dictionary) -> void:
	var d: Dictionary=result.design
	if d.role!="ship":
		note("导弹和无人机应在弹舱内配置",true)
		return
	var what:=pending_action
	pending_action=""
	if what=="apply":
		game.assign_design(slot,d.duplicate(true))
		close()
		return
	if what in ["form","import"]:
		_set_design(d)
		_show_raw(false)
	if what=="save":
		export_data=d.duplicate(true)
		files.title="导出战斗船型"
		files.file_mode=FileDialog.FILE_MODE_SAVE_FILE
		files.current_file=d.id+".json"
		files.popup_centered_ratio(.72)
	note("配装校验通过   ·   %d 座火炮   /   %d 座激光"%[d.guns.size(),d.lasers.size()])


func open_file() -> void:
	files.title="读取战斗船型或 v2 ship.json"
	files.file_mode=FileDialog.FILE_MODE_OPEN_FILE
	files.popup_centered_ratio(.72)


func _file_selected(path: String) -> void:
	if files.file_mode==FileDialog.FILE_MODE_SAVE_FILE:
		var out:=FileAccess.open(path,FileAccess.WRITE)
		if out==null:
			note("无法写入所选文件",true)
			return
		out.store_string(JSON.stringify(export_data,"  ",false,true)+"\n")
		out.flush()
		var ok:=out.get_error()==OK
		out.close()
		note("已导出 "+path.get_file() if ok else "文件写入失败",not ok)
		return
	var file:=FileAccess.open(path,FileAccess.READ)
	if file==null or file.get_length()>240*1024:
		note("请选择可读且不超过 240 KiB 的 JSON 船型",true)
		return
	var parser:=JSON.new()
	if parser.parse(file.get_as_text())!=OK or not parser.data is Dictionary:
		note("船型 JSON 解析失败",true)
		return
	var key: String=game.query("configure",{"class":U.value(hull),"design":parser.data})
	if key!="":
		pending_action="import"


func note(text: String,error:=false) -> void:
	if alert==null:
		return
	alert.text=text
	alert.add_theme_color_override("font_color",U.RED if error else U.GOLD)
