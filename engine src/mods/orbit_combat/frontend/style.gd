extends RefCounted
# All controls inherit the normal flight theme.
const INK := Color("f4f6f8")
const DIM := Color("b6c3cf")
const BLUE := Color("8ad6ff")
const RED := Color("ff8678")
const GOLD := Color("ff995b")
const EDGE := Color("bdcede38")

static func stretch(node: Control) -> Control:
	node.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	return node


static func column(parent: Node, gap := 6) -> VBoxContainer:
	var c := VBoxContainer.new()
	c.add_theme_constant_override("separation",gap)
	parent.add_child(c)
	return c


static func row(parent: Node, gap := 6) -> HBoxContainer:
	var c := HBoxContainer.new()
	c.add_theme_constant_override("separation",gap)
	parent.add_child(c)
	return c


static func scroll(parent: Node) -> VBoxContainer:
	var wrap := ScrollContainer.new()
	wrap.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	wrap.size_flags_vertical = Control.SIZE_EXPAND_FILL
	parent.add_child(wrap)
	var body := column(wrap,8)
	stretch(body)
	return body


static func line(parent: Node, text := "", tint := INK, font_size := 14, wrap := false) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_color_override("font_color",tint)
	label.add_theme_font_size_override("font_size",font_size)
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	if wrap:
		label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		label.custom_minimum_size.x = 1
	parent.add_child(label)
	return label


static func rule(parent: Node) -> void:
	var bar := ColorRect.new()
	bar.custom_minimum_size.y = 1.
	bar.color = EDGE
	parent.add_child(bar)


static func button(parent: Node, text: String, action: Callable, primary := false, tip := "") -> Button:
	var b := Button.new()
	b.text = text
	b.tooltip_text = tip
	b.focus_mode = Control.FOCUS_NONE
	b.custom_minimum_size.y = 32
	if primary:
		b.add_theme_color_override("font_color",BLUE)
	b.pressed.connect(action)
	parent.add_child(b)
	return b


static func choice(parent: Node, options: Dictionary, handler: Callable=Callable()) -> OptionButton:
	var o := OptionButton.new()
	o.fit_to_longest_item = false
	o.clip_text = true
	o.focus_mode = Control.FOCUS_NONE
	o.custom_minimum_size = Vector2(65,32)
	parent.add_child(o)
	stretch(o)
	reset_options(o,options)
	if handler.is_valid():
		o.item_selected.connect(func(_index): handler.call(value(o)))
	return o


static func reset_options(o: OptionButton, options: Dictionary, active := "") -> void:
	o.clear()
	for key in options:
		o.add_item(options[key])
		o.set_item_metadata(o.item_count-1,key)
		if key==active:
			o.select(o.item_count-1)


static func value(o: OptionButton) -> String:
	return str(o.get_selected_metadata()) if o.selected>=0 else ""


static func choose(o: OptionButton, key: String) -> void:
	for i in o.item_count:
		if o.get_item_metadata(i)==key:
			o.select(i)
			return


static func entry(parent: Node, text: String, width := 65.) -> LineEdit:
	var e := LineEdit.new()
	e.text = text
	e.custom_minimum_size.x = width
	e.alignment = HORIZONTAL_ALIGNMENT_RIGHT
	e.select_all_on_focus = true
	e.expand_to_text_length = false
	e.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	e.text_submitted.connect(func(_s): e.release_focus())
	parent.add_child(e)
	return e


static func wipe(parent: Node) -> void:
	for child in parent.get_children():
		parent.remove_child(child)
		child.queue_free()


static func vector(a: Array) -> Vector3:
	return Vector3(a[0],a[1],a[2])


static func delta(a: Array,b: Array,k := 0) -> Vector3:
	return Vector3(float(a[k])-float(b[k]),float(a[k+1])-float(b[k+1]),float(a[k+2])-float(b[k+2]))


static func distance(m: float) -> String:
	if absf(m)>=1.e10:
		return "%.3f AU"%(m/149597870700.)
	if absf(m)>=1.e6:
		return "%.0f km"%(m*.001)
	if absf(m)>=1000.:
		return "%.2f km"%(m*.001)
	return "%.1f m"%m


static func clock(t: float) -> String:
	var cs := roundi(maxf(t,0.)*100.)
	return "%02d:%02d.%02d"%[floori(cs/6000.),floori(cs/100.)%60,cs%100]


static func readout(t: float) -> String:
	if t>=999999.:
		return "—"
	return "%.1f s"%t if t<90. else "%.1f 分"%(t/60.)
