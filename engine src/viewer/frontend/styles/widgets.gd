extends RefCounted
## Optional UI toolkit. The viewport has no dependency on this theme.
const INK := Color("#eef5ff")
const MUTED := Color("#a3b6cb")
const CYAN := Color("#77ebd1")
const BLUE := Color("#8bcafa")
const AMBER := Color("#f6bc80")
const ERROR := Color("#ff9a96")
const OUTLINE := Color("#304459")
const PAPER := Color("#101e2ff2")
const WELL := Color("#091524")
static var _typeface: Font


static func typeface() -> Font:
	if _typeface != null:
		return _typeface
	var system := SystemFont.new()
	system.font_names = PackedStringArray(["Noto Sans CJK SC","Microsoft YaHei","DejaVu Sans"])
	const BUNDLED := "res://styles/NotoSansCJK-Regular.ttc"
	if FileAccess.file_exists(BUNDLED):
		var font := FontFile.new()
		if font.load_dynamic_font(BUNDLED)==OK:
			var chinese := FontVariation.new()
			chinese.base_font=font
			chinese.variation_face_index=2
			chinese.fallbacks=[system]
			_typeface=chinese
	if _typeface==null:
		_typeface=system
	return _typeface


static func box(fill: Color, stroke: Color, radius: int, pad: int) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = fill
	style.border_color = stroke
	style.set_border_width_all(1)
	style.set_corner_radius_all(radius)
	style.set_content_margin_all(pad)
	return style


static func build_theme() -> Theme:
	var theme := Theme.new()
	theme.default_font = typeface()
	theme.default_font_size = 14
	theme.set_color("font_color","Label",INK)
	theme.set_color("font_color","LineEdit",INK)
	theme.set_color("caret_color","LineEdit",CYAN)
	theme.set_color("font_placeholder_color","LineEdit",MUTED)
	theme.set_stylebox("normal","LineEdit",box(WELL,OUTLINE,6,6))
	theme.set_stylebox("focus","LineEdit",box(Color.TRANSPARENT,CYAN,6,6))
	theme.set_stylebox("panel","PanelContainer",box(PAPER,OUTLINE,13,13))
	theme.set_stylebox("panel","PopupMenu",box(PAPER,OUTLINE,10,10))
	theme.set_stylebox("hover","PopupMenu",box(Color("#203752"),Color.TRANSPARENT,6,6))
	theme.set_constant("v_separation","PopupMenu",10)
	theme.set_type_variation("Action","Button")
	for kind in ["Button","OptionButton","Action"]:
		var primary: bool = kind == "Action"
		var text := WELL if primary else INK
		theme.set_color("font_color",kind,text)
		theme.set_color("font_focus_color",kind,text)
		theme.set_color("font_hover_color",kind,text)
		theme.set_color("font_pressed_color",kind,text)
		theme.set_color("font_disabled_color",kind,Color("#77899c"))
		for state in ["normal","hover","pressed","disabled","focus"]:
			var bg := CYAN if primary else Color("#1a2d42")
			var border := CYAN if primary else Color("#32485e")
			if state == "hover":
				bg = bg.lightened(.13)
				border = CYAN if primary else BLUE
			elif state == "disabled":
				bg = WELL
				border = Color("#23354a")
			elif state == "focus":
				bg = Color.TRANSPARENT
				border = BLUE
			elif state == "pressed":
				bg = bg.darkened(.2)
			var style := box(bg,border,7,6)
			style.content_margin_left = 10
			style.content_margin_right = 28 if kind == "OptionButton" else 10
			theme.set_stylebox(state,kind,style)
	return theme


static func card(parent: Control, title: String, tint: Color, key: String) -> VBoxContainer:
	if parent.theme == null:
		parent.theme = build_theme()
	var panel := PanelContainer.new()
	panel.name = key
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(panel)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation",9)
	panel.add_child(column)
	var heading := row(column)
	var dot := ColorRect.new()
	dot.color = tint
	dot.custom_minimum_size = Vector2(3,15)
	dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	heading.add_child(dot)
	var text := label(heading,title,INK,16)
	text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	label(heading,key.to_upper(),tint,11)
	return column


static func row(parent: Control, gap := 7) -> HBoxContainer:
	var strip := HBoxContainer.new()
	strip.add_theme_constant_override("separation",gap)
	parent.add_child(strip)
	return strip


static func label(parent: Control, title: String, tint := INK, font_size := 14) -> Label:
	var text := Label.new()
	text.text = title
	text.add_theme_color_override("font_color",tint)
	text.add_theme_font_size_override("font_size",font_size)
	parent.add_child(text)
	return text


static func note(parent: Control) -> Label:
	var text := label(parent,"",MUTED,13)
	text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	text.visible = false
	return text


static func button(parent: Control, title: String, action: Callable, primary := false) -> Button:
	var b := Button.new()
	b.text = title
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if primary:
		b.theme_type_variation = "Action"
	b.pressed.connect(action)
	parent.add_child(b)
	return b


static func edit(parent: Control, initial: String, hint: String) -> LineEdit:
	var field := LineEdit.new()
	field.placeholder_text = hint
	field.tooltip_text = hint
	field.text = initial
	field.select_all_on_focus = true
	field.expand_to_text_length = false
	field.custom_minimum_size.x = 42
	field.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(field)
	return field


static func fields(parent: Control, title: String, defaults: Array, hints: Array) -> Array:
	label(parent,title,MUTED,13)
	var strip := row(parent,5)
	var group: Array = []
	for i in defaults.size():
		group.append(edit(strip,str(defaults[i]),hints[i]))
	return group


static func values(inputs: Array) -> Array:
	var result := []
	for field in inputs:
		var text := str(field.text).strip_edges()
		if not text.is_valid_float() or not is_finite(text.to_float()):
			field.grab_focus()
			return []
		result.append(text.to_float())
	return result
