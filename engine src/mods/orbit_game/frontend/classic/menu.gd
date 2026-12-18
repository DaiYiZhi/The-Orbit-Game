extends Control
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## The game Mod supplies the scene catalog and per-level launch settings.
const Config = preload("res://mods/orbit_game/frontend/classic/menu_config.gd")
const Art = preload("res://mods/orbit_game/frontend/classic/menu_art.gd")
const Editor = preload("res://mods/orbit_game/frontend/classic/menu_editor.gd")
var ui
var catalog := []
var scenes := []
var index := 0
var options := []
var result: Label
var trial: Button
var ship_picker: OptionButton
var level_options:Button
var ship_choices := []
var busy := false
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


func lookup(id: String) -> Dictionary:
	for scene in catalog:
		if scene.id==id:
			return scene
	return {}


func setup(parent) -> void:
	ui = parent
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	custom_path = ProjectSettings.globalize_path("user://flight-menu.json")
	_parser.compile("\\{([a-z_]+)\\}")
	catalog = ui.game.levels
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
		warn(Catalog.t("菜单配置未应用 · ")+reason)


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
		return Catalog.t("请至少保留一个场景")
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
	if config.items.has("Header"):
		var picker: OptionButton = ui.game.api.locale.picker()
		config.items.Header.add_child(picker,false,Node.INTERNAL_MODE_BACK)
	move_child(config.root,0)
	ship_picker = OptionButton.new()
	ship_picker.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	ship_picker.fit_to_longest_item = false
	ship_picker.custom_minimum_size.x = 192.
	ship_picker.tooltip_text = "选择已导出的船型。个人型号可在独立网页设计器中编辑。"
	start.get_parent().add_child(ship_picker)
	start.get_parent().move_child(ship_picker,start.get_index())
	level_options=ui.button(start.get_parent(),"星历与时长",func():ui.game.settings.open(scenes[index]))
	start.get_parent().move_child(level_options,ship_picker.get_index())
	level_options.disabled=busy or scenes.is_empty()
	update_ship_choices(ui.game.ships)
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
		button.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		button.tooltip_text = render(prototype.tooltip_text,fields)
		button.pressed.connect(activate.bind(render(prototype.get_meta("action","choose"),fields,false),i))
		container.add_child(button)
		container.move_child(button,first+i)
		options.append(button)
		if scenes[i].id==preferred:
			selected = i
	prototype.hide()
	_warning = ""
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
	var fields := {"number":"%02d"%(i+1),"id":scene.get("id",""),"summary":Catalog.t(scene.get("summary","")),
		"epoch":Catalog.t(scene.get("epoch","")),"reference":scene.get("reference",""),"count":int(scene.get("count",0)),
		"stop_s":String.num(plan.get("stop_s",0.)),"errors":_warning.replace("\n","  "),
		"metric":Catalog.t(words.burn if plan.get("kind")=="fleet_burn" else words.rendezvous)}
	fields.title = config.values.scenes.titles.get(fields.id,Catalog.t(scene.get("title","")))
	fields.summary = config.values.scenes.summaries.get(fields.id,fields.summary)
	var route := PackedStringArray()
	for shot in plan.get("camera",[]):
		route.append(Catalog.t(shot.label))
	fields.route = words.route_separator.join(route)
	var regions := PackedStringArray()
	for region in scene.get("regions",[]):
		regions.append(render(words.region,{"label":Catalog.t(region.get("label",region.primary)),"count":int(region.count)}))
	fields.regions = "\n".join(regions)
	var goals := PackedStringArray()
	for goal in scene.get("goals",[]):
		goals.append(render(words.goal,{"goal":Catalog.t(goal)}))
	fields.goals = Catalog.t(words.no_goals) if goals.is_empty() else "\n".join(goals)
	return fields


func render(pattern: String, fields: Dictionary, localize_text := true) -> String:
	# Substituted data is plain text and is never evaluated a second time.
	var text := ""
	var last := 0
	if localize_text:
		pattern = Catalog.t(pattern)
	for token in _parser.search_all(pattern):
		text += pattern.substr(last,token.get_start()-last)+str(fields.get(token.get_string(1),token.get_string()))
		last = token.get_end()
	return text+pattern.substr(last)


func update_ship_choices(choices: Array) -> void:
	ship_picker.clear()
	ship_picker.add_item(Catalog.t("沿用场景船型"))
	ship_picker.set_item_metadata(0,"")
	for ship in choices:
		var prefix:=Catalog.t("个人 · ") if str(ship.id).begins_with("personal:") else ""
		ship_picker.add_item(prefix+str(ship.name))
		ship_picker.set_item_metadata(ship_picker.item_count-1,str(ship.id))
	ship_picker.select(0)


func localize() -> void:
	if not config:
		return
	var prototype: Button = config.items.SceneItem
	for i in options.size():
		var fields := scene_words(scenes[i],i)
		options[i].text = render(prototype.text,fields)
		options[i].tooltip_text = render(prototype.tooltip_text,fields)
	var selected := ship_picker.selected
	update_ship_choices(ui.game.ships)
	if selected>=0 and selected<ship_picker.item_count:
		ship_picker.select(selected)
	choose(index)
	set_loading(busy)


func populate() -> void:
	var previous:String=ship_picker.get_item_metadata(ship_picker.selected) if ship_picker and ship_picker.selected>=0 else ""
	catalog=ui.game.levels
	reload_menu()
	for i in ship_picker.item_count:
		if ship_picker.get_item_metadata(i)==previous and not ship_picker.is_item_disabled(i):
			ship_picker.select(i)
			break
	set_loading(false)


func error(text: String, _retry := false) -> void:
	warn(text)


func set_loading(value: bool) -> void:
	busy=value
	if not start:
		return
	for b in options:
		b.disabled=value
	ship_picker.disabled=value
	level_options.disabled=value or scenes.is_empty()
	if not scenes.is_empty():
		choose(index)
	if value:
		warn(Catalog.t("正在装配场景…"))


func choose(i: int) -> void:
	index = wrapi(i,0,scenes.size()) if not scenes.is_empty() else 0
	var scene: Dictionary = scenes[index] if not scenes.is_empty() else {}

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
			item.disabled = (action in ["start","trial"] and (busy or not scene.get("available",false))) or (action=="trial" and not benchmark)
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
	ship_picker.visible = scene.get("allow_ship_selection",true)
	ship_picker.set_item_text(0,Catalog.t("沿用场景船型"))
	for spec in ui.game.ships:
		if spec.id==scene.get("pilot_ship",""):
			ship_picker.set_item_text(0,Catalog.t("默认 · ")+str(spec.name))
			break
	for k in ship_picker.item_count:
		var restricted:bool=str(ship_picker.get_item_metadata(k)).begins_with("personal:") and not scene.get("allow_personal_ships",false)
		ship_picker.set_item_disabled(k,restricted)
		if restricted and ship_picker.selected==k:
			ship_picker.select(0)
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
	warn(Catalog.reason(str(scene.get("reason",""))))
	if scene.get("available",false):
		var duration:=float(scene.get("duration_s",0.))
		var rail:=str(scene.get("rail",""))
		result.text=(rail+"    ·    " if rail!="" else "")+Catalog.t("模拟时长  ")+ui.game.settings.interval(
				duration if duration>0. else float(scene.get("coverage_s",0.)))
		result.tooltip_text=result.text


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
		"live": ui.help()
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
			warn(Catalog.t("场景不可用 · ")+id)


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
	if not busy and scene.get("available",false) and (not run_trial or scene.has("benchmark")):
		ui.enter(scene.id,run_trial)
