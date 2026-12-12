extends MarginContainer

var ui
var scenes := []
var index := 0
var options := []
var scene_scroll := ScrollContainer.new()
var detail_scroll := ScrollContainer.new()
var detail := VBoxContainer.new()
var result: Label
var trial: Button
var start: Button


func load_scenes() -> Array:
	var raw := OS.get_environment("CDE2_FLIGHT_SCENES")
	var path := OS.get_environment("CDE2_FLIGHT_CATALOG_FILE")
	if raw.is_empty() and not path.is_empty():
		var catalog := FileAccess.open(path,FileAccess.READ)
		if catalog:
			raw = catalog.get_as_text()
	if not raw.is_empty():
		var levels = JSON.parse_string(raw)
		if levels is Array and not levels.is_empty():
			return levels
	# The offline tutorial uses the same reviewed data as the launcher.
	var root := OS.get_environment("CDE2_EXAMPLES_ROOT")
	if not root.is_empty():
		var file := FileAccess.open(root.path_join("levels/tutorial.json"),FileAccess.READ)
		if file:
			var tutorial = JSON.parse_string(file.get_as_text())
			if tutorial is Dictionary:
				return [tutorial]
	return []


func lookup(id: String) -> Dictionary:
	for scene in scenes:
		if scene.id==id:
			return scene
	return {}


func setup(parent) -> void:
	ui = parent
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for side in ["left","right","top","bottom"]:
		add_theme_constant_override("margin_"+side,50 if side in ["left","right"] else 34)
	var home := VBoxContainer.new()
	home.add_theme_constant_override("separation",20)
	add_child(home)
	var header = ui.row(home,16)
	ui.label(header,"CDE²",ui.TEXT,31)
	ui.expand(ui.label(header,"   /   轨道模拟器    ORBITAL SIMULATOR",ui.DIM,17))
	ui.button(header,"连接实况",ui.ask_live)
	ui.button(header,"设置",ui.settings)
	ui.button(header,"退出",get_tree().quit)
	ui.divider(home)
	var main = ui.row(home,54)
	main.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var left := VBoxContainer.new()
	main.add_child(left)
	left.custom_minimum_size.x = 358
	left.add_theme_constant_override("separation",10)
	ui.label(left,"SCENARIOS",ui.DIM,14)
	ui.label(left,"选择场景",ui.TEXT,32)
	left.add_child(scene_scroll)
	scene_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scene_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var list := VBoxContainer.new()
	list.add_theme_constant_override("separation",10)
	scene_scroll.add_child(list)
	ui.expand(list)
	scenes = load_scenes()
	for i in scenes.size():
		var b = ui.button(list,"%02d     %s"%[i+1,scenes[i].title],choose.bind(i))
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.clip_text = true
		b.tooltip_text = scenes[i].title
		b.custom_minimum_size.y = 54
		b.add_theme_font_size_override("font_size",19)
		options.append(b)
	ui.label(left,"↑ ↓   选择场景        Enter   开始模拟",ui.DIM,14)
	var errors := OS.get_environment("CDE2_FLIGHT_LEVEL_ERRORS").strip_edges()
	if not errors.is_empty():
		var warning = ui.label(left,errors.replace("\n","  ").left(60),ui.AMBER,13)
		warning.clip_text = true
		warning.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		warning.tooltip_text = errors
	var panel = ui.surface(main,24)
	ui.expand(panel)
	panel.add_child(detail_scroll)
	detail_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	detail_scroll.add_child(detail)
	ui.expand(detail)
	detail.add_theme_constant_override("separation",12)
	ui.divider(home)
	var bottom = ui.row(home,12)
	result = ui.label(bottom,"",ui.AMBER,15)
	result.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.expand(result)
	trial = ui.button(bottom,"    预览交会基准    ",launch.bind(true))
	ui.paint(trial,true,ui.AMBER)
	trial.add_theme_font_size_override("font_size",19)
	start = ui.button(bottom,"       开始模拟       ↵    ",launch,true)
	start.add_theme_font_size_override("font_size",19)
	if scenes.is_empty():
		trial.hide()
		start.disabled = true
		result.text = "未找到可用场景，请从 Operator 启动。"
		return
	choose(0)


func choose(i: int) -> void:
	if scenes.is_empty():
		return
	index = wrapi(i,0,scenes.size())
	for j in scenes.size():
		ui.paint(options[j],j==index,ui.AMBER)
	scene_scroll.ensure_control_visible.call_deferred(options[index])
	detail_scroll.scroll_vertical = 0
	ui.clear(detail)
	var scene: Dictionary = scenes[index]
	trial.visible = scene.has("benchmark")
	start.text = "    自由驾驶    ↵    " if trial.visible else "       开始模拟       ↵    "
	ui.label(detail,"初始部署",ui.TEXT,23)
	ui.label(detail,"%s    /    %s"%[scene.epoch,scene.reference],ui.DIM,15)
	var text = ui.label(detail,"%s    ·    %s 艘"%[scene.summary,int(scene.count)],ui.TEXT,16)
	text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var data: Array = scene.get("altitudes_km",[])
	if scene.has("regions"):
		for region in scene.regions:
			var line = ui.row(detail)
			ui.expand(ui.label(line,region.get("label",region.primary),ui.CYAN,16))
			ui.label(line,"%d 艘"%region.count,ui.TEXT,16)
	elif not data.is_empty():
		var chart := Control.new()
		chart.custom_minimum_size.y = 140
		detail.add_child(chart)
		chart.draw.connect(func(): histogram(chart,data))
	if trial.visible:
		var plan: Dictionary = scene.benchmark
		var route := PackedStringArray()
		for shot in plan.camera:
			route.append(shot.label)
		var path = ui.label(detail,"%s 秒  /  %s"%[String.num(plan.stop_s)," → ".join(route)],ui.AMBER,16)
		path.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		var tip = ui.label(detail,"确认后以 1× 运行，记录帧间隔、物理耗时和锁定结果。Esc 可退出。",ui.DIM,15)
		tip.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.divider(detail)
	ui.label(detail,"场景目标",ui.TEXT,21)
	if scene.goals.is_empty():
		ui.label(detail,"自由模拟，无强制目标",ui.DIM,16)
	for goal in scene.goals:
		ui.label(detail,"·  "+str(goal),ui.TEXT,16).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART


func histogram(chart: Control, data: Array) -> void:
	var low := floorf(data.min()/100.)*100.
	var step := maxf(1.,ceilf((data.max()-low)/600.)*100.)
	var counts := [0,0,0,0,0,0]
	for value in data:
		counts[clampi(int((value-low)/step),0,5)] += 1
	for i in 6:
		var y := i*22.+15.
		chart.draw_string(get_theme_default_font(),Vector2(0,y),"%d–%d km"%[low+i*step,low+(i+1)*step],0,125,13,ui.DIM)
		for j in counts[i]:
			var x: float = 126.+j*(chart.size.x-168.)/maxi(1,counts.max())
			chart.draw_line(Vector2(x,y-10.),Vector2(x,y),ui.AMBER if i==0 else ui.TEXT,2)
		chart.draw_string(get_theme_default_font(),Vector2(chart.size.x-30,y),str(counts[i]),0,30,13,ui.TEXT)


func launch(run_trial := false) -> void:
	if scenes.is_empty():
		return
	var scene: Dictionary = scenes[index]
	if not run_trial or scene.has("benchmark"):
		ui.enter(scene.id,run_trial)
