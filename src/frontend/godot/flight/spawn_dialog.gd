extends ConfirmationDialog
## Inputs are relative to a named reference. Convert into stream units once.
var ui
var anchor: String
var reference: String
var gm: float
var custom := CheckButton.new()
var ship_name := LineEdit.new()
var fields := {}
var elements := GridContainer.new()
var issue := Label.new()
var vectors := GridContainer.new()


func number(parent: Control, key: String, caption: String, value: float, minimum: float) -> void:
	var group := VBoxContainer.new()
	parent.add_child(group)
	ui.label(group,caption)
	var field := SpinBox.new()
	field.min_value = minimum
	field.max_value = 1.e12
	field.step = .000001
	field.value = value
	field.custom_minimum_size.x = 140
	group.add_child(field)
	fields[key] = field


func setup(window, body: String, gravity: float) -> void:
	ui = window
	reference = body
	anchor = ui.model.instance
	gm = gravity
	title = "创建实况飞船 · "+ui.model.label(reference)
	ok_button_text = "创建飞船"
	cancel_button_text = "取消"
	var box := VBoxContainer.new()
	add_child(box)
	ship_name.text = "ship-%d"%Time.get_ticks_msec()
	box.add_child(ship_name)
	custom.text = "自定义相对位置与速度"
	box.add_child(custom)
	elements.columns = 3
	box.add_child(elements)
	var minimum := maxf(.001,(ui.model.radius(reference)+10.)*.001)
	var r := maxf(minimum*1.1,100.)
	number(elements,"distance","半长轴 / km",r,.001)
	number(elements,"ecc","偏心率 [0, 1)",0.,0.)
	number(elements,"inc","倾角 / °",0.,-360.)
	number(elements,"raan","升交点赤经 / °",0.,-360.)
	number(elements,"argp","近心点幅角 / °",0.,-360.)
	number(elements,"anomaly","真近点角 / °",0.,-360.)
	number(elements,"dt","相位偏移 / s",0.,-1.e12)
	for key in ["inc","raan","argp","anomaly"]:
		fields[key].max_value = 360.
	ui.label(elements,"偏心率为零时\n按圆轨道注入。",ui.DIM,13)
	vectors.columns = 3
	box.add_child(vectors)
	for key in ["x","y","z"]:
		number(vectors,key,key.to_upper()+" / km",r if key=="x" else 0.,-1.e12)
	for key in ["vx","vy","vz"]:
		number(vectors,key,key+" / m/s",sqrt(gm/(r*1000.)) if gm>0 and key=="vy" else 0.,-1.e12)
	var mass := HBoxContainer.new()
	box.add_child(mass)
	number(mass,"dry_mass_kg","干质量 / kg",850.,1.)
	number(mass,"fuel_mass_kg","燃料 / kg",100.,0.)
	number(mass,"radius","半径 / m",5.5,.001)
	box.add_child(issue)
	issue.add_theme_color_override("font_color",ui.AMBER)
	custom.toggled.connect(func(on):
		elements.visible = not on
		vectors.visible = on
		reset_size())
	vectors.hide()
	custom.button_pressed = gm <= 0.
	custom.disabled = gm <= 0.
	dialog_hide_on_ok = false
	confirmed.connect(create)
	ui.feed.lost.connect(queue_free)
	visibility_changed.connect(func():
		if not visible:
			queue_free())


func packet() -> Dictionary:
	var feed = ui.feed
	var scale: float = feed.scale
	var position_scale := float(feed.info.get("position_scale",1.))
	var radius_scale := float(feed.info.get("radius_scale",position_scale))/position_scale
	var key := ship_name.text.strip_edges()
	var data := {"group":"ship","body_id":key,"display_name":key,"frame_mode":"reference",
			"frame_body_id":reference,"frame_idx":int(feed.bodies[reference].idx),
			"dry_mass_kg":fields.dry_mass_kg.value,"fuel_mass_kg":fields.fuel_mass_kg.value,
			"radius":fields.radius.value*radius_scale/scale}
	if custom.button_pressed:
		for component in ["x","y","z","vx","vy","vz"]:
			data[component] = fields[component].value*(1000. if component.length()==1 else 1.)/scale
	else:
		var state := preload("res://flight/orbital_elements.gd").state(gm,ui.model.radius(reference),
				fields.distance.value*1000.,fields.ecc.value,fields.inc.value,fields.raan.value,
				fields.argp.value,fields.anomaly.value,fields.dt.value)
		if state.is_empty():
			return {}
		for component in state:
			data[component] = state[component]/scale
	return data


func create() -> void:
	if anchor!=ui.model.instance or not ui.feed.ready or not ui.feed.metric or not ui.feed.bodies.has(reference):
		issue.text = "实况已变化，请重新创建"
		return
	if ship_name.text.strip_edges().is_empty():
		issue.text = "请输入飞船名称"
		return
	var payload := packet()
	if payload.is_empty():
		issue.text = "请输入椭圆根数，近心点须高于参考体表面。"
		return
	if ui.feed.command("add_body",payload).is_empty():
		issue.text = "连接不可用"
		return
	hide()
	ui.notify("已发送创建请求")
