extends Control
## Presentation is local to this menu. Scene IDs always come from LocalFlight.
const Config = preload("res://flight/menu_config.gd")
const Art = preload("res://flight/menu_art.gd")
const Editor = preload("res://flight/menu_editor.gd")
var ui
var catalog := []
var scenes := []
var index := 0
var options := []
var result: Label
var trial: Button
var ship_picker: OptionButton
var ship_choices := []
var trial_ship := ""
var start: Button
var config
var art
var custom_path := ""
var current_json := ""
var editor
var _templates := {}
var _pictures := []
var _glass: ShaderMaterial
var _parser := RegEx.new()
var _warning := ""
var _animation_time := 0.


func load_scenes() -> Array:
	var raw := OS.get_environment("THE_ORBIT_GAME_FLIGHT_SCENES")
	var path := OS.get_environment("THE_ORBIT_GAME_FLIGHT_CATALOG_FILE")
	if raw.is_empty() and not path.is_empty():
		var file := FileAccess.open(path,FileAccess.READ)
		if file:
			raw = file.get_as_text()
	if not raw.is_empty():
		var levels = JSON.parse_string(raw)
		if levels is Array and not levels.is_empty():
			return levels
	# The offline tutorial uses the same reviewed data as the launcher.
	var root := OS.get_environment("THE_ORBIT_GAME_EXAMPLES_ROOT")
	if not root.is_empty():
		var file := FileAccess.open(root.path_join("levels/tutorial.json"),FileAccess.READ)
		if file:
			var tutorial = JSON.parse_string(file.get_as_text())
			if tutorial is Dictionary:
				return [tutorial]
	return []


func lookup(id: String) -> Dictionary:
	for scene in catalog:
		if scene.id==id:
			return scene
	return {}


func setup(parent) -> void:
	ui = parent
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	custom_path = OS.get_environment("THE_ORBIT_GAME_FLIGHT_MENU_FILE")
	_parser.compile("\\{([a-z_]+)\\}")
	catalog = load_scenes()
	ui.transparency_changed.connect(update_glass)
	reload_menu()


func reload_menu() -> void:
	if is_instance_valid(editor):
		editor.original = ""
	var raw := builtin()
	if not custom_path.is_empty() and FileAccess.file_exists(custom_path):
		raw = Config.read(custom_path)
	var reason := apply_json(raw)
	if not reason.is_empty():
		if not config:
			var fallback := apply_json(builtin())
			assert(fallback.is_empty(),fallback)
		warn("菜单配置未应用 · "+reason)


func builtin() -> String:
	return JSON.stringify({"schema":"the_orbit_game.flight-menu.v1"},"  ")


func warn(message: String) -> void:
	if result:
		result.text = message
		result.tooltip_text = message


func apply_json(raw: String) -> String:
	var next = Config.new()
	if not next.parse(raw):
		return next.error
	var image_error: String = next.load_images(custom_path.get_base_dir())
	if not image_error.is_empty():
		next.root.free()
		return image_error
	var filter: Dictionary = next.values.scenes
	var visible_scenes := []
	var by_id := {}
	for scene in catalog:
		if not filter.hidden.has(scene.id):
			by_id[scene.id] = scene
	for id in filter.order+by_id.keys():
		if by_id.has(id):
			visible_scenes.append(by_id[id])
			by_id.erase(id)
	if not catalog.is_empty() and visible_scenes.is_empty():
		next.root.free()
		return "请至少保留一个场景"
	var preferred: String = filter.first
	if config and config.values.scenes==filter and not scenes.is_empty():
		preferred = scenes[index].id
	if config:
		remove_child(config.root)
		config.root.queue_free()
	config = next
	scenes = visible_scenes
	current_json = raw
	art = Art.new()
	art.setup(config.values)
	art.backdrop_image = next.textures.get(next.values.background.image)
	options.clear()
	_templates.clear()
	_pictures.clear()
	result = config.items.Result
	start = config.items.Start
	trial = config.items.Trial
	var style: Dictionary = config.values.style
	var local_theme := Theme.new()
	var font := SystemFont.new()
	font.font_names = PackedStringArray(style.fonts)
	local_theme.default_font = font
	local_theme.default_font_size = roundi(style.button_size*style.font_scale)
	config.root.theme = local_theme
	add_child(config.root)
	move_child(config.root,0)
	ship_picker = OptionButton.new()
	ship_picker.fit_to_longest_item = false
	ship_picker.custom_minimum_size.x = 192.
	ship_picker.tooltip_text = "渡舟试飞的 SC-01 · 载入个人船型的完整硬件和外观"
	ship_picker.item_selected.connect(func(i): trial_ship = "" if i==0 else ship_choices[i-1])
	start.get_parent().add_child(ship_picker)
	start.get_parent().move_child(ship_picker,start.get_index())
	update_ship_choices(ship_choices)
	for item in config.items.values():
		init_control(item)
	var prototype: Button = config.items.SceneItem
	var container := prototype.get_parent()
	var first := prototype.get_index()
	var selected := 0
	for i in scenes.size():
		var button := prototype.duplicate() as Button
		var fields := scene_words(scenes[i],i)
		button.text = render(prototype.text,fields)
		button.tooltip_text = render(prototype.tooltip_text,fields)
		button.pressed.connect(activate.bind(render(prototype.get_meta("action","choose"),fields),i))
		container.add_child(button)
		container.move_child(button,first+i)
		options.append(button)
		if scenes[i].id==preferred:
			selected = i
	prototype.hide()
	_warning = OS.get_environment("THE_ORBIT_GAME_FLIGHT_LEVEL_ERRORS").strip_edges()
	config.items.Warning.tooltip_text = _warning
	update_glass(ui.reduced_transparency)
	choose(selected)
	queue_redraw()
	return ""


func init_control(item: Control) -> void:
	var style: Dictionary = config.values.style
	var ink: Color = art.ink(item.get_meta("ink","text"))
	var visible_by_default := item.visible or item.has_meta("when")
	item.set_meta("shown",item.get_meta("enabled_in_menu",visible_by_default))
	item.visible = item.get_meta("shown")
	if item is Button or item is Label:
		var px: int = item.get_theme_font_size("font_size") if item.has_theme_font_size_override("font_size") else style.button_size
		item.add_theme_font_size_override("font_size",roundi(px*style.font_scale))
		item.add_theme_color_override("font_color",ink)
		if item!=config.items.SceneItem and item!=result:
			_templates[item] = [item.text,item.tooltip_text]
	elif item is ColorRect:
		item.color = ink
	if item is Button:
		item.focus_mode = Control.FOCUS_NONE
		style_button(item)
		if item!=config.items.SceneItem:
			item.pressed.connect(activate.bind(item.get_meta("action",""),-1))
	var image: Texture2D = config.textures.get(item.get_meta("image",""))
	if image:
		if item is TextureRect:
			item.texture = image
		elif item is Button:
			item.icon = image
			item.expand_icon = true
		else:
			var picture := TextureRect.new()
			picture.texture = image
			picture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			picture.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
			picture.mouse_filter = Control.MOUSE_FILTER_IGNORE
			item.add_child(picture)
			picture.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	elif item.has_meta("art") and item.get_meta("art")!="none":
		item.draw.connect(art.draw.bind(item))
		_pictures.append(item)
		if item.get_meta("art")=="histogram":
			item.custom_minimum_size.y = maxf(item.custom_minimum_size.y,config.values.art.bins*config.values.art.chart_font_size*1.5)
	if item==config.items.Card:
		var box: StyleBoxFlat = ui.style(art.palette.panel,art.palette.border,int(style.panel_padding))
		box.set_corner_radius_all(int(style.panel_radius))
		item.add_theme_stylebox_override("panel",box)
		_glass = ShaderMaterial.new()
		_glass.shader = ui.Frost
		_glass.set_shader_parameter("blur_px",float(style.blur))


func update_glass(reduced: bool) -> void:
	if config:
		config.items.Card.material = _glass if config.values.style.glass and not reduced else null


func style_button(b: Button) -> void:
	var theme_style: Dictionary = config.values.style
	var variant: String = b.get_meta("variant","normal")
	var p: Dictionary = art.palette
	var accent: Color = p[variant] if variant in ["primary","accent"] else art.ink(b.get_meta("ink","text"))
	var bg: Color = Color(accent,.14) if variant in ["primary","accent"] else Color.TRANSPARENT if variant=="flat" else p.button
	var edge: Color = Color(accent,.62) if variant in ["primary","accent"] else Color.TRANSPARENT if variant=="flat" else p.button_edge
	for state in ["normal","hover","pressed","hover_pressed"]:
		var box: StyleBoxFlat = ui.style(bg if state=="normal" else p.hover,edge if state=="normal" else accent,int(theme_style.button_padding))
		box.set_corner_radius_all(int(theme_style.button_radius))
		box.content_margin_left += 4
		box.content_margin_right += 4
		b.add_theme_stylebox_override(state,box)
	b.add_theme_color_override("font_color",accent)
	b.add_theme_color_override("font_hover_color",p.text)
	b.add_theme_color_override("font_pressed_color",p.primary)


func scene_words(scene: Dictionary, i: int) -> Dictionary:
	var words: Dictionary = config.values.text
	var plan: Dictionary = scene.get("benchmark",{})
	var fields := {"number":"%02d"%(i+1),"id":scene.get("id",""),"summary":scene.get("summary",""),
		"epoch":scene.get("epoch",""),"reference":scene.get("reference",""),"count":int(scene.get("count",0)),
		"stop_s":String.num(plan.get("stop_s",0.)),"errors":_warning.replace("\n","  "),
		"metric":words.burn if plan.get("kind")=="fleet_burn" else words.rendezvous}
	fields.title = config.values.scenes.titles.get(fields.id,scene.get("title",""))
	fields.summary = config.values.scenes.summaries.get(fields.id,fields.summary)
	var route := PackedStringArray()
	for shot in plan.get("camera",[]):
		route.append(shot.label)
	fields.route = words.route_separator.join(route)
	var regions := PackedStringArray()
	for region in scene.get("regions",[]):
		regions.append(render(words.region,{"label":region.get("label",region.primary),"count":int(region.count)}))
	fields.regions = "\n".join(regions)
	var goals := PackedStringArray()
	for goal in scene.get("goals",[]):
		goals.append(render(words.goal,{"goal":goal}))
	fields.goals = words.no_goals if goals.is_empty() else "\n".join(goals)
	return fields


func render(pattern: String, fields: Dictionary) -> String:
	# Substituted data is plain text and is never evaluated a second time.
	var text := ""
	var last := 0
	for token in _parser.search_all(pattern):
		text += pattern.substr(last,token.get_start()-last)+str(fields.get(token.get_string(1),token.get_string()))
		last = token.get_end()
	return text+pattern.substr(last)


func update_ship_choices(choices: Array) -> void:
	if not ship_picker or (ship_choices==choices and ship_picker.item_count>0):
		return
	ship_choices = choices
	ship_picker.clear()
	ship_picker.add_item("SC-01 · 内置渡舟")
	for kind in choices:
		ship_picker.add_item("个人 · "+kind.trim_prefix("personal:"))
	if not choices.has(trial_ship):
		trial_ship = ""
	ship_picker.select(choices.find(trial_ship)+1)
	ship_picker.visible = not choices.is_empty() and not scenes.is_empty() and index<scenes.size() and scenes[index].id=="ferry"


func choose(i: int) -> void:
	index = wrapi(i,0,scenes.size()) if not scenes.is_empty() else 0
	var scene: Dictionary = scenes[index] if not scenes.is_empty() else {}
	ship_picker.visible = not ship_choices.is_empty() and scene.get("id")=="ferry"
	var fields := scene_words(scene,index)
	var benchmark := scene.has("benchmark")
	var fleet: bool = scene.get("benchmark",{}).get("kind")=="fleet_burn"
	art.altitudes = scene.get("altitudes_km",[])
	var flags := {"always":true,"benchmark":benchmark,"regular":not benchmark,"fleet_burn":fleet,
		"errors":not _warning.is_empty(),"empty":scene.is_empty(),"goals":not scene.get("goals",[]).is_empty(),
		"regions":scene.has("regions"),"histogram":not scene.has("regions") and not art.altitudes.is_empty()}
	for item in config.items.values():
		if item==config.items.SceneItem:
			continue
		item.visible = item.get_meta("shown") and flags.get(item.get_meta("when","always"),false)
		if item is Button:
			var action: String = item.get_meta("action","")
			item.disabled = (action=="start" and scene.is_empty()) or (action=="trial" and not benchmark)
	for item in _templates:
		var pattern: String = _templates[item][0]
		if benchmark:
			pattern = item.get_meta("benchmark_text",pattern)
		if fleet:
			pattern = item.get_meta("fleet_text",pattern)
		item.text = render(pattern,fields)
		if item!=config.items.Warning:
			item.tooltip_text = render(_templates[item][1],fields)
	for picture in _pictures:
		picture.queue_redraw()
	if scenes.is_empty():
		warn(config.values.text.no_scenes)
		return
	var theme_style: Dictionary = config.values.style
	for j in options.size():
		var b: Button = options[j]
		var condition: String = b.get_meta("when","always")
		b.visible = b.get_meta("shown") and flags.get(condition,false)
		var selected := index==j
		var accent: Color = art.palette.accent
		var frame: StyleBoxFlat = ui.style(Color(accent,theme_style.selection_alpha) if selected else Color.TRANSPARENT,accent if selected else art.palette.edge,int(theme_style.selection_padding))
		frame.set_corner_radius_all(int(theme_style.button_radius))
		frame.border_width_left = int(theme_style.selection_width) if selected else 0
		frame.border_width_top = 1 if selected else 0
		frame.border_width_right = 1 if selected else 0
		b.add_theme_stylebox_override("normal",frame)
		b.add_theme_color_override("font_color",accent if selected else art.ink(b.get_meta("ink","text")))
	if options[index].visible and config.items.SceneScroll.is_ancestor_of(options[index]):
		config.items.SceneScroll.ensure_control_visible.call_deferred(options[index])
	config.items.DetailScroll.scroll_vertical = 0


func activate(action: String, item_index := -1) -> void:
	if item_index>=0 and action!="choose":
		choose(item_index)
	match action:
		"choose": choose(item_index)
		"previous": choose(index-1)
		"next": choose(index+1)
		"start": launch()
		"trial": launch(true)
		"settings": ui.settings()
		"live": ui.ask_live()
		"quit": get_tree().quit()
		"help": ui.help()
		"reload": reload_menu()
		"customize": customize()
		_:
			var id := action.substr(action.find(":")+1)
			for i in scenes.size():
				if scenes[i].id==id:
					choose(i)
					if action.begins_with("launch:"):
						launch()
					return
			warn("场景不可用 · "+id)


func handle_key(e: InputEventKey) -> bool:
	if is_instance_valid(editor) and editor.visible:
		if e.keycode==KEY_ESCAPE and not e.echo:
			editor.hide()
			return true
		return false
	if e.keycode==KEY_F6:
		if not e.echo: customize()
		return true
	if e.keycode==KEY_F5:
		if not e.echo: reload_menu()
		return true
	if e.ctrl_pressed or e.meta_pressed or e.alt_pressed:
		return false
	var action: String = config.bindings.get(e.keycode,"")
	if action.is_empty():
		return false
	if not e.echo or action in ["previous","next"]:
		activate(action)
	return true


func customize() -> void:
	if not is_instance_valid(editor):
		editor = Editor.new()
		add_child(editor)
		editor.setup(self)
	editor.open()


func _draw() -> void:
	if art:
		art.background(self)


func _process(delta: float) -> void:
	if not art or not visible or ui.field.instant:
		return
	if not art.backdrop.marker_speed and not art.art.marker_speed:
		return
	_animation_time += delta
	if _animation_time<1./30.:
		return
	art.elapsed += _animation_time
	_animation_time = 0.
	if art.backdrop.marker_speed:
		queue_redraw()
	if art.art.marker_speed:
		for picture in _pictures:
			if picture.get_meta("art")!="histogram":
				picture.queue_redraw()


func launch(run_trial := false) -> void:
	if scenes.is_empty():
		return
	var scene: Dictionary = scenes[index]
	if not run_trial or scene.has("benchmark"):
		ui.enter(scene.id,run_trial)
