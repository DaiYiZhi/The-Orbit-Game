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
var limb := GradientTexture2D.new()


func _ready() -> void:
	# A soft atmospheric edge behind the wireframe. Keep the sharp lines
	# separate so they are rasterized at the current window resolution.
	var light := Gradient.new()
	light.colors = PackedColorArray([Color("#070b11"),Color("#0d151f"),Color("#1c2b3a"),
			Color("#435d73"),Color("#25384a"),Color("#111c28"),Color("#06090e")])
	light.offsets = PackedFloat32Array([0.,.68,.785,.80,.817,.89,1.])
	limb.fill = GradientTexture2D.FILL_RADIAL
	limb.fill_from = Vector2(.5,.5)
	limb.fill_to = Vector2(1.,.5)
	limb.width = 1024
	limb.height = 1024
	limb.gradient = light


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO,size),Color("#06090e"))
	var horizon := size*Vector2(1.06,1.75)
	var radius := size.y*1.43
	var half := Vector2.ONE*radius*1.25
	draw_texture_rect(limb,Rect2(horizon-half,half*2.),false)
	var stars := RandomNumberGenerator.new()
	stars.seed = 421
	for i in int(size.x*size.y/7100.):
		var p := Vector2(stars.randf(),stars.randf())*size
		var alpha := stars.randf_range(.18,.48)*smoothstep(280.,530.,p.x)
		var dot := stars.randf_range(.45,1.15)
		if p.distance_to(horizon)>radius and alpha>0.:
			draw_circle(p,dot,Color(.78,.86,.95,alpha),true,-1.,true)
	draw_arc(horizon,radius,PI,TAU,384,Color(.79,.90,1.,.44),1.,true)
	# Tilted orbits sweep from below the list through the glass detail pane.
	for i in 3:
		var path := PackedVector2Array()
		for j in 193:
			var a := lerpf(PI,TAU,j/192.)
			var offset := Vector2(cos(a)*(.63+.07*i),sin(a)*(.30+.15*i))
			path.append(size*(Vector2(.90,1.08)+offset.rotated(-.29)))
		var ink := Color(.74,.84,.94,.24-.045*i)
		draw_polyline(path,ink,1.,true)
		var point := path[53+i*28]
		draw_arc(point,6.,0.,TAU,24,ink,1.,true)
		draw_circle(point,2.,Color(.84,.92,1.,.74),true,-1.,true)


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
	var logo := Control.new()
	logo.custom_minimum_size = Vector2(56,44)
	logo.draw.connect(func(): orbit_mark(logo))
	header.add_child(logo)
	ui.label(header,"CDE²",ui.TEXT,31)
	ui.expand(ui.label(header,"   /   轨道模拟器    ORBITAL SIMULATOR",ui.DIM,16))
	ui.button(header,"连接实况",ui.ask_live)
	ui.flat_key(ui.button(header,"设置",ui.settings))
	ui.flat_key(ui.button(header,"退出",get_tree().quit))
	ui.divider(home)
	var main = ui.row(home,54)
	main.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var left := VBoxContainer.new()
	main.add_child(left)
	left.custom_minimum_size.x = 358
	left.add_theme_constant_override("separation",10)
	ui.label(left,"SCENARIOS",ui.DIM,13)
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
	var panel = ui.surface(main,26,ui.PANEL,true)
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
		var current: bool = j==index
		var frame = ui.style(Color(ui.AMBER,.055) if current else Color.TRANSPARENT,ui.AMBER if current else ui.EDGE,14)
		frame.border_width_left = 3 if current else 0
		frame.border_width_top = 1 if current else 0
		frame.border_width_right = 1 if current else 0
		options[j].add_theme_stylebox_override("normal",frame)
		options[j].add_theme_color_override("font_color",ui.AMBER if current else ui.TEXT)
	scene_scroll.ensure_control_visible.call_deferred(options[index])
	detail_scroll.scroll_vertical = 0
	ui.clear(detail)
	var scene: Dictionary = scenes[index]
	trial.visible = scene.has("benchmark")
	start.text = "    自由驾驶    ↵    " if trial.visible else "       开始模拟       ↵    "
	var headline = ui.row(detail,18)
	var deployment := VBoxContainer.new()
	deployment.add_theme_constant_override("separation",10)
	headline.add_child(ui.expand(deployment))
	ui.label(deployment,"初始部署     /     %d 艘"%scene.count,ui.TEXT,22)
	var epoch = ui.label(deployment,"%s    /    %s"%[scene.epoch,scene.reference],ui.DIM,14)
	epoch.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var text = ui.label(deployment,scene.summary,ui.TEXT,16)
	var diagram := Control.new()
	diagram.custom_minimum_size = Vector2(190,123)
	diagram.mouse_filter = MOUSE_FILTER_IGNORE
	headline.add_child(diagram)
	diagram.draw.connect(func(): orbit_mark(diagram,true))
	text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var data: Array = scene.get("altitudes_km",[])
	if scene.has("regions"):
		for region in scene.regions:
			var line = ui.row(detail)
			ui.expand(ui.label(line,region.get("label",region.primary),ui.CYAN,16))
			ui.label(line,"%d 艘"%region.count,ui.TEXT,16)
	elif not data.is_empty():
		ui.label(detail,"轨道高度分布     /     每格一艘",ui.DIM,14)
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


# One orbital emblem in two sizes. It is separate from the deployment
# histogram and deliberately carries no simulated coordinates or object IDs.
func orbit_mark(canvas: Control, globe := false) -> void:
	var c := canvas.size*.5
	var r := 39. if globe else 13.
	var ink: Color = ui.DIM if globe else ui.TEXT
	if globe:
		for i in range(-2,3):
			var angle := i*PI/6.
			var lat := PackedVector2Array()
			var lon := PackedVector2Array()
			for j in 61:
				var a := j*PI/60.
				lat.append(c+Vector2(cos(angle)*cos(a),sin(angle)).rotated(-.32)*r)
				lon.append(c+Vector2(sin(angle)*sin(a),cos(a)).rotated(-.32)*r)
			canvas.draw_polyline(lat,ui.EDGE,1.,true)
			canvas.draw_polyline(lon,ui.EDGE,1.,true)
		for i in 48:
			var d := Vector2.RIGHT.rotated(i*TAU/48.)
			canvas.draw_line(c+d*49.,c+d*(55. if i%6==0 else 51.),ui.EDGE,1.)
	canvas.draw_arc(c,r,0.,TAU,96,ink,1.3,true)
	var orbit := PackedVector2Array()
	for i in 121:
		var a := TAU*i/120.
		orbit.append(c+Vector2(cos(a)*2.,sin(a)*.45).rotated(-.38)*r)
	canvas.draw_polyline(orbit,ink,1.2,true)
	canvas.draw_circle(orbit[51],4. if globe else 3.,ui.AMBER,true,-1.,true)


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
			chart.draw_line(Vector2(x,y-10.),Vector2(x,y),ui.TEXT,2)
		chart.draw_string(get_theme_default_font(),Vector2(chart.size.x-30,y),str(counts[i]),0,30,13,ui.TEXT)


func launch(run_trial := false) -> void:
	if scenes.is_empty():
		return
	var scene: Dictionary = scenes[index]
	if not run_trial or scene.has("benchmark"):
		ui.enter(scene.id,run_trial)
