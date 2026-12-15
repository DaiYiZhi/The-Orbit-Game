extends Control
const CYAN := Color("#8ad6ff")
const AMBER := Color("#ff995b")
const TEXT := Color("#f4f6f8")
const DIM := Color("#b6c3cf")
const PANEL := Color("#0c1219")
const EDGE := Color("#bdcede38")
const INK := Color("#05070a")
const INPUT := Color("#03070c85")
const Frost = preload("res://mods/orbit_game/frontend/classic/frost.gdshader")
const ChartFrost = preload("res://mods/orbit_game/frontend/classic/chart_frost.gdshader")
var chart_texture: ViewportTexture
var _panel_materials := {}
signal transparency_changed(reduced: bool)
var reduced_transparency := false:
	set(value):
		reduced_transparency = value
		transparency_changed.emit(value)
var parts := {}


func flight_theme() -> Theme:
	var t := Theme.new()
	t.default_font_size = 15
	var font := SystemFont.new()
	font.font_names = PackedStringArray(["Noto Sans CJK SC","Microsoft YaHei","DejaVu Sans"])
	t.default_font = font
	for kind in ["Button","OptionButton","MenuButton"]:
		for state in ["normal","hover","pressed","hover_pressed","disabled","focus"]:
			var lit: bool = state in ["pressed","hover_pressed"]
			var over: bool = state=="hover"
			var ink := Color(CYAN,.62) if lit else Color(TEXT,.36) if over else Color(TEXT,.12)
			var fill := Color(CYAN,.16) if lit else Color(TEXT,.12) if over else Color(TEXT,.055)
			if state=="disabled":
				fill = Color(TEXT,.018)
				ink = Color(TEXT,.07)
			if state=="focus":
				ink = CYAN
				fill = Color.TRANSPARENT
			var box := style(fill,ink,5)
			box.content_margin_left = 9
			box.content_margin_right = 26 if kind=="OptionButton" else 9
			t.set_stylebox(state,kind,box)
		t.set_color("font_color",kind,TEXT)
		t.set_color("font_hover_color",kind,Color.WHITE)
		t.set_color("font_pressed_color",kind,CYAN)
		t.set_color("font_disabled_color",kind,Color("#8996a2"))
	t.set_stylebox("normal","LineEdit",style(INPUT,EDGE,5))
	t.set_stylebox("focus","LineEdit",style(Color.TRANSPARENT,CYAN,5))
	t.set_stylebox("panel","PanelContainer",style(PANEL,EDGE,10))
	for kind in ["Tree","PopupMenu","TextEdit","ItemList"]:
		t.set_stylebox("panel",kind,style(Color("#101720fc") if kind=="PopupMenu" else INPUT,EDGE,4))
		t.set_stylebox("selected",kind,style(Color(CYAN,.16),Color(CYAN,.4),2))
		t.set_stylebox("selected_focus",kind,style(Color(CYAN,.2),Color(CYAN,.65),2))
	for kind in ["VScrollBar","HScrollBar"]:
		for state in ["grabber","grabber_highlight","grabber_pressed"]:
			var bar := style(DIM if state!="grabber" else Color("#95b4cb70"),Color.TRANSPARENT,2)
			bar.set_border_width_all(0)
			t.set_stylebox(state,kind,bar)
	t.set_color("font_selected_color","Tree",CYAN)
	t.set_constant("v_separation","Tree",6)
	for state in ["slider","grabber_area","grabber_area_highlight"]:
		var rail := style(EDGE if state=="slider" else TEXT,Color.TRANSPARENT,1)
		rail.set_border_width_all(0)
		t.set_stylebox(state,"HSlider",rail)
	return t


func style(bg: Color, border: Color = EDGE, pad := 6) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = bg
	s.border_color = border
	s.set_border_width_all(1)
	s.set_corner_radius_all(7)
	s.set_content_margin_all(pad)
	return s


func set_chart_texture(texture: ViewportTexture) -> void:
	chart_texture = texture
	for glass in _panel_materials.values():
		glass.set_shader_parameter("chart",texture)


func frost(p: PanelContainer, pad: int, floating := false, menu_panel := false) -> void:
	# The background is drawn by the panel itself. Its children never
	# inherit the blur, and no mouse-opaque rectangle is put over them.
	var box := style(PANEL,Color("#3b4957"),pad)
	box.set_corner_radius_all(14 if floating else 10)
	p.add_theme_stylebox_override("panel",box)
	var glass: ShaderMaterial = null if menu_panel else _panel_materials.get(floating)
	if glass==null:
		glass = ShaderMaterial.new()
		glass.shader = Frost if menu_panel else ChartFrost
		glass.set_shader_parameter("blur_px",3.2 if floating else 1.7)
		if not menu_panel:
			glass.set_shader_parameter("chart",chart_texture)
			_panel_materials[floating] = glass
	p.material = null if reduced_transparency else glass
	var apply_material := func(reduced): p.material = null if reduced else glass
	transparency_changed.connect(apply_material)
	p.tree_exiting.connect(func(): transparency_changed.disconnect(apply_material),CONNECT_ONE_SHOT)


func surface(parent: Node, pad := 12, floating := false, menu_panel := false) -> PanelContainer:
	var p := PanelContainer.new()
	frost(p,pad,floating,menu_panel)
	parent.add_child(p)
	return p


func row(parent: Node, gap := 6) -> HBoxContainer:
	var r := HBoxContainer.new()
	r.add_theme_constant_override("separation",gap)
	parent.add_child(r)
	return r


func expand(c: Control) -> Control:
	c.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return c


func label(parent: Node, value := "", color := TEXT, font_size := 14) -> Label:
	var l := Label.new()
	l.text = value
	l.add_theme_color_override("font_color",color)
	l.add_theme_font_size_override("font_size",font_size)
	parent.add_child(l)
	return l


func button(parent: Node, value: String, callback: Callable, active := false) -> Button:
	var b := Button.new()
	b.text = value
	b.focus_mode = Control.FOCUS_NONE
	b.pressed.connect(callback)
	parent.add_child(b)
	paint(b,active)
	return b


func flat_key(b: Button) -> void:
	var box := style(Color.TRANSPARENT,Color.TRANSPARENT,5)
	box.content_margin_left = 10.
	box.content_margin_right = 10.
	b.add_theme_stylebox_override("normal",box)
	b.add_theme_color_override("font_color",Color("#d8dce1"))


func paint(b: Button, active: bool, col := CYAN) -> void:
	if active:
		var frame := style(Color(col,.14),Color(col,.62),5)
		frame.content_margin_left = 9.
		frame.content_margin_right = 9.
		b.add_theme_stylebox_override("normal",frame)
		b.add_theme_color_override("font_color",col)
	else:
		b.remove_theme_stylebox_override("normal")
		b.remove_theme_color_override("font_color")


func options(parent: Node, key: String, values: Array, active: int, callback: Callable) -> OptionButton:
	var o := OptionButton.new()
	o.fit_to_longest_item = false
	o.clip_text = true
	o.focus_mode = Control.FOCUS_NONE
	o.custom_minimum_size.x = 76
	expand(o)
	for entry in values:
		o.add_item(str(entry))
	if not values.is_empty():
		o.select(clampi(active,0,values.size()-1))
	o.item_selected.connect(callback)
	parent.add_child(o)
	parts[key] = o
	return o


func spin(parent: Node, key: String, value: float, low: float, high: float, step: float, callback: Callable) -> SpinBox:
	var x := SpinBox.new()
	x.min_value = low
	x.max_value = high
	x.step = step
	x.value = value
	x.custom_minimum_size.x = 94
	x.value_changed.connect(callback)
	parent.add_child(x)
	parts[key] = x
	return x


func divider(parent: Node) -> void:
	var bar := ColorRect.new()
	bar.custom_minimum_size.y = 1
	bar.color = EDGE
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(bar)


func metric(parent: Node, key: String, caption: String, color := TEXT, large := false) -> void:
	var r := row(parent)
	expand(label(r,caption,DIM,13))
	parts[key] = label(r,"—",color,19 if large else 14)


func note(parent: Node, key: String, words: String, col := DIM) -> Label:
	var l := label(parent,words,col,12)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parts[key] = l
	return l
