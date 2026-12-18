extends ColorRect
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Settings are local to the player. Only send options with the catalog and load
## requests, so preview/commit never change a running world's ephemeris.
const UNITS := [86400.,3600.,1.]
const FILE := "user://orbit_game_levels.json"
var game
var options := {"rail_dir":"","levels":{}}
var file_path := FILE
var folder := LineEdit.new()
var track := LineEdit.new()
var duration := LineEdit.new()
var orbit_only:=CheckBox.new()
const THREAD_COUNTS:=[0,1,2,3,4,6]
var rail_threads:=OptionButton.new()
var units := OptionButton.new()
var summary: Label
var heading: Label
var save: Button
var error: Label
var level: Dictionary
var picker := FileDialog.new()


func setup(owner_mod) -> void:
	game=owner_mod
	if game.api._testing:
		file_path="user://orbit_game_test_levels_%s.json"%OS.get_process_id()
	options=read_options()
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	color=Color("#03070cc4")
	hide()
	var ui=game.ui
	var center:=CenterContainer.new()
	add_child(center)
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var panel:=PanelContainer.new()
	panel.add_theme_stylebox_override("panel",ui.style(ui.PANEL,ui.EDGE,24))
	panel.custom_minimum_size.x=680
	center.add_child(panel)
	var box:=VBoxContainer.new()
	box.add_theme_constant_override("separation",9)
	panel.add_child(box)
	var title=ui.row(box)
	heading=ui.expand(ui.label(title,"",ui.TEXT,20))
	heading.clip_text=true
	ui.button(title,"×",hide)
	ui.divider(box)
	ui.label(box,"通用星历目录",ui.TEXT,16)
	_path_row(box,folder,"按关卡 JSON 中的文件名查找外部星历",true)
	ui.divider(box)
	ui.label(box,"本关星历文件",ui.TEXT,16)
	_path_row(box,track,"留空使用关卡默认值，或指定 .trk 文件",false)
	summary=ui.label(box,"",ui.CYAN,14)
	summary.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	summary.custom_minimum_size.y=48
	var row=ui.row(box)
	ui.label(row,"模拟时长")
	duration.placeholder_text="留空沿用默认时长"
	row.add_child(ui.expand(duration))
	for unit in ["天","小时","秒"]:
		units.add_item(unit)
	row.add_child(units)
	ui.button(row,"重置本关",_reset)
	for count in THREAD_COUNTS:
		rail_threads.add_item(str(count))
	rail_threads.tooltip_text="大型星历关卡的积分线程总数，包括主计算线程。自动档按船数选择，上限为 6。"
	row.add_child(rail_threads)
	orbit_only.text="仅轨道（无碰撞）　·　用于任务设计"
	orbit_only.tooltip_text="实况不检测船体和天体接触。机动预览仍按选定范围复核。双船对接练习不可用。"
	box.add_child(orbit_only)
	error=ui.label(box,"",ui.AMBER,14)
	error.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	error.custom_minimum_size.y=25
	var buttons=ui.row(box,12)
	var config=ui.label(buttons,"仅保存到本机",ui.DIM,13)
	config.tooltip_text=ProjectSettings.globalize_path(file_path)
	ui.expand(config)
	ui.button(buttons,"取消",hide)
	save=ui.button(buttons,"保存并刷新",_save,true)
	add_child(picker)
	picker.access=FileDialog.ACCESS_FILESYSTEM
	picker.dir_selected.connect(func(path):folder.text=path;_describe())
	picker.file_selected.connect(func(path):track.text=path;_describe())
	for line in [folder,track,duration]:
		line.text_changed.connect(func(_s):_describe())
		line.text_submitted.connect(func(_s):_save())
	units.item_selected.connect(func(_index):_describe())


func read_options() -> Dictionary:
	var value:={"rail_dir":"","levels":{}}
	if not FileAccess.file_exists(file_path):
		return value
	var data=JSON.parse_string(FileAccess.get_file_as_string(file_path))
	if not data is Dictionary:
		return value
	var directory=str(data.get("rail_dir",""))
	if directory.is_absolute_path():
		value.rail_dir=directory
	if data.get("levels") is Dictionary:
		for id in data.levels:
			var source=data.levels[id]
			if not source is Dictionary:
				continue
			var entry:={}
			var path:=str(source.get("rail_path",""))
			if path.is_absolute_path():
				entry.rail_path=path
				entry.sha256=str(source.get("sha256",""))
			var seconds:=str(source.get("duration_s","")).to_float()
			if is_finite(seconds) and seconds>0.:
				entry.duration_s=seconds
			if source.get("orbit_only") is bool and source.orbit_only:
				entry.orbit_only=true
			var threads=source.get("rail_threads",0)
			if (threads is int or threads is float) and threads>0 and threads<=6 and threads==int(threads) and int(threads) in THREAD_COUNTS:
				entry.rail_threads=int(threads)
			if not entry.is_empty():
				value.levels[id]=entry
	return value


func _path_row(box:Control,line:LineEdit,hint:String,directory:bool) -> void:
	var row=game.ui.row(box)
	line.placeholder_text=hint
	line.clear_button_enabled=true
	row.add_child(game.ui.expand(line))
	game.ui.button(row,"浏览…",func():
		picker.clear_filters()
		picker.title="选择星历目录" if directory else "选择星历文件"
		picker.file_mode=FileDialog.FILE_MODE_OPEN_DIR if directory else FileDialog.FILE_MODE_OPEN_FILE
		if not directory:
			picker.add_filter("*.trk","Hermite v2 星历")
		var start:=folder.text if directory or line.text=="" else line.text.get_base_dir()
		if not start.is_empty() and DirAccess.dir_exists_absolute(start):
			picker.current_dir=start
		picker.popup_centered_clamped(Vector2i(860,550)))


func open(scene:Dictionary) -> void:
	if scene.is_empty() or game.menu.busy:
		return
	level=scene
	for i in THREAD_COUNTS.size():
		var count: int = THREAD_COUNTS[i]
		rail_threads.set_item_text(i,Catalog.t("线程　自动") if count==0 else Catalog.t("线程　%d")%count)
	heading.text=Catalog.t(scene.title)+Catalog.t("  /  星历与时长")
	folder.text=options.rail_dir
	var saved:Dictionary=options.levels.get(scene.id,{})
	orbit_only.disabled=scene.has("contact_pair") or not scene.has("orbit_only")
	orbit_only.button_pressed=not orbit_only.disabled and saved.get("orbit_only",false)
	rail_threads.visible=scene.has("rail_threads") and scene.get("count",0)>=256 and scene.get("rail","")!=""
	rail_threads.select(maxi(0,THREAD_COUNTS.find(int(saved.get("rail_threads",0)))))
	track.text=saved.get("rail_path","")
	var seconds:=float(saved.get("duration_s",0.))
	units.select(0 if seconds==0. or fmod(seconds,86400.)==0. else (1 if fmod(seconds,3600.)==0. else 2))
	duration.text=String.num(seconds/UNITS[units.selected],9) if seconds>0. else ""
	_describe()
	show()
	duration.grab_focus()
	duration.select_all()


func _reset() -> void:
	track.clear()
	duration.clear()
	orbit_only.button_pressed=false
	rail_threads.select(0)
	units.select(0)
	_describe()


static func interval(seconds:float) -> String:
	if seconds<=0.:
		return Catalog.t("不限时")
	return String.num(seconds/86400.,5).trim_suffix(".0")+Catalog.t(" 天") if seconds>=86400. else String.num(seconds,6).trim_suffix(".0")+Catalog.t(" 秒")


func _describe() -> void:
	var selected:=track.text.strip_edges()
	var directory:=folder.text.strip_edges()
	var coverage:=float(level.get("default_coverage_s",0.))
	var file:=str(level.get("default_rail",""))
	var note:=Catalog.t("默认星历  ")+file if file!="" else Catalog.t("本关默认使用局部初态")
	var issue:=""
	if directory!="" and (not directory.is_absolute_path() or not DirAccess.dir_exists_absolute(directory)):
		issue=Catalog.t("通用目录不存在，请重新选择或清空目录。")
	if selected!="":
		var input:=FileAccess.open(selected,FileAccess.READ) if selected.is_absolute_path() and selected.get_extension()=="trk" else null
		if not input:
			issue=Catalog.t("请指定可读取的 .trk 星历文件。")
		else:
			var magic:=input.get_buffer(8).get_string_from_ascii()
			var size:=input.get_32()
			var header=null
			if magic in ["TOG_TRK2","CDE2TRK2"] and size>0 and size<=4194304:
				header=JSON.parse_string(input.get_buffer(size).get_string_from_utf8())
			input.close()
			if not header is Dictionary or not str(header.get("t_end_seconds","")).is_valid_float():
				issue=Catalog.t("无法读取 Hermite v2 星历头。")
			else:
				coverage=float(header.t_end_seconds)
				var unit:Dictionary=header.get("units",{}) if header.get("units") is Dictionary else {}
				var position:=str(unit.get("position",""))
				var radius:=str(unit.get("radius",position))
				if position not in ["cm","m","km"] or radius not in ["cm","m","km"] or unit.get("velocity")!=position+"/s" or unit.get("time")!="s" or unit.get("mass")!="kg":
					issue=Catalog.t("星历单位不匹配。请检查位置、速度、半径、秒和千克。")
				note=Catalog.t("%s   ·   %s   ·   %d 个天体\n位置 %s   ·   速度 %s   ·   半径 %s   →   物理计算 m / s")%[selected.get_file(),header.get("epoch",""),int(header.get("body_count",0)),position,unit.get("velocity",""),radius]
	if duration.text.strip_edges()!="":
		var seconds:=duration.text.to_float()*float(UNITS[units.selected])
		if not duration.text.strip_edges().is_valid_float() or not is_finite(seconds) or seconds<=0.:
			issue=Catalog.t("模拟时长须为正数，留空可恢复默认。")
		elif coverage>0. and seconds>coverage:
			issue=Catalog.t("所选星历只覆盖 %s，请缩短模拟时长或更换文件。")%interval(coverage)
	summary.text=note+Catalog.t("\n可用范围  ")+interval(coverage)+Catalog.t("    ·    达到设定时长后自动暂停")
	if issue=="" and level.has("contact_pair"):
		error.text=Catalog.t("本关保持局部自由漂移，星历只提供天体背景。")
	else:
		error.text=issue
	save.disabled=issue!=""


func _save() -> void:
	_describe()
	if save.disabled or game.menu.busy:
		return
	var candidate:=options.duplicate(true)
	candidate.rail_dir=folder.text.strip_edges()
	var entry:={}
	if orbit_only.button_pressed and not orbit_only.disabled:
		entry.orbit_only=true
	if rail_threads.visible and rail_threads.selected>0:
		entry.rail_threads=THREAD_COUNTS[rail_threads.selected]
	var path:=track.text.strip_edges()
	if path!="":
		entry.rail_path=path
		entry.sha256=FileAccess.get_sha256(path)
		if entry.sha256.length()!=64:
			error.text="无法计算文件摘要，请检查文件是否可读。"
			return
	if duration.text.strip_edges()!="":
		entry.duration_s=duration.text.to_float()*float(UNITS[units.selected])
	if entry.is_empty():
		candidate.levels.erase(level.id)
	else:
		candidate.levels[level.id]=entry
	if not preload("res://mods/orbit_game/frontend/local_json.gd").save(file_path,candidate):
		error.text="保存失败，之前的设置仍保留。"
		return
	options=candidate
	hide()
	game.catalog()
