extends Control
const CYAN := Color("#9ec3d3")
const AMBER := Color("#ff753d")
const TEXT := Color("#edf0ed")
const DIM := Color("#a2acb0")
const PANEL := Color("#101518")
const EDGE := Color("#384247")
var parts := {}


func style(bg: Color, border: Color = EDGE, pad := 6) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = bg
	s.border_color = border
	s.set_border_width_all(1)
	s.set_corner_radius_all(1)
	s.set_content_margin_all(pad)
	return s


func surface(parent: Node, pad := 12, col := PANEL) -> PanelContainer:
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel",style(col,EDGE,pad))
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


func paint(b: Button, active: bool, col := CYAN) -> void:
	b.add_theme_stylebox_override("normal",style(Color("#1f292c") if active else Color("#101518"),Color("#748188") if active else EDGE))
	b.add_theme_color_override("font_color",col if active else TEXT)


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
