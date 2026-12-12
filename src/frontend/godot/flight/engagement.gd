extends VBoxContainer
## Display choices never overwrite the pilot, comparison, drawing reference or plan.
const Geo = preload("res://flight/geometry.gd")
var ui
var model
var field
var frame_label: Label
var roles: Label
var values: Label
var status: Label
var advice: Label
var frame_toggle: Button
var restore_button: Button
var switches := {}
var saved := []
var views := []
var condensed := false
var compare: Button
var take: Button
var pick: Button


func setup(parent) -> void:
	ui = parent
	model = ui.model
	field = ui.field
	var title = ui.row(self)
	ui.label(title,"交战视角",ui.TEXT,18)
	roles = ui.label(title,"",ui.TEXT,14)
	roles.clip_text = true
	roles.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	ui.expand(roles)
	ui.button(title,"×",ui.set_layer.bind("engage",false))
	ui.divider(self)
	values = line(ui.TEXT,14)
	frame_label = line(ui.DIM,13)
	var r = ui.row(self)
	for index in 3:
		views.append(ui.expand(ui.button(r,["随轨 3D","轨道面","面外"][index],orient.bind(index))))
	r = ui.row(self)
	frame_toggle = ui.expand(ui.button(r,"固定轴",toggle_axes))
	restore_button = ui.expand(ui.button(r,"还原视角",restore_view))
	ui.divider(self)
	r = ui.row(self,4)
	take = ui.expand(ui.button(r,"接管所选",func(): ui.action("pilot",model.selected)))
	compare = ui.expand(ui.button(r,"比较所选",func(): ui.action("target",model.selected)))
	pick = ui.expand(ui.button(r,"设为基准",func(): choose(model.selected,true)))
	status = line(ui.DIM,13)
	r = ui.row(self)
	for key in ["grid","sphere","cone"]:
		var caption: String = {"grid":"网格","sphere":"射程球","cone":"可达锥"}[key]
		switches[key] = ui.expand(ui.button(r,caption,toggle_geometry.bind(key)))
	advice = line(ui.DIM,13)
	r = ui.row(self)
	ui.expand(ui.button(r,"手动机动",ui.open_plan))
	ui.expand(ui.button(r,"事件记录",ui.show_events))
	hide()


func line(col: Color, px: int) -> Label:
	var text = ui.label(self,"",col,px)
	text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	return text


func compact(on: bool) -> void:
	if condensed==on:
		return
	condensed = on
	add_theme_constant_override("separation",4 if on else 7)
	if visible:
		update()


func reset() -> void:
	saved = []
	hide()


func activate(enabled: bool) -> void:
	if not enabled:
		if not saved.is_empty():
			restore_view()
		model.plot.reset()
		refresh()
		return
	roles_changed()
	update()


func roles_changed() -> void:
	if not model.plot.active():
		for id in [model.partner,model.pilot]:
			if model.is_ship(id) and model.feed.slots.has(id):
				choose(id,false)
				break
	update()


func choose(id: String, frame: bool) -> void:
	if id.is_empty() or not model.feed.slots.has(id):
		ui.notify("请先从名册或图中选择基准对象")
		return
	model.plot.choose(model,id)
	refresh()
	if frame:
		orient(0)


func refresh() -> void:
	model.tracks_dirty = true
	model.refresh_track()
	field.refresh()
	update()


func toggle_axes() -> void:
	model.plot.rotating = not model.plot.rotating
	field.follow_origin = ""
	model.plot.sync(model)
	refresh()


func toggle_geometry(key: String) -> void:
	model.plot.set(key,not model.plot.get(key))
	field.refresh()
	update()


func orient(index: int) -> void:
	var plot = model.plot
	if not plot.valid:
		return
	if saved.is_empty():
		saved = [field.focus,field.camera,field.pan,field.span,field.goal,field.near.frame_pair]
	var rotation: Basis = [Geo.look(Vector3(.76,-.48,.59),Vector3.BACK,Vector3.UP),
			Basis(Vector3.UP,Vector3.LEFT,Vector3.BACK),Basis(Vector3.UP,Vector3.BACK,Vector3.RIGHT)][index]
	field.camera = plot.axes*rotation
	# Reorienting a framed map must not reset its zoom or pan.
	if field.follow_origin!=plot.anchor:
		var span: float = 50. if model.feed.metric else field.span
		for id in [model.pilot,model.partner]:
			if model.feed.slots.has(id) and id!=plot.anchor:
				span = maxf(span,model.feed.display_relative(id,plot.anchor).length()*3.2)
		if not model.is_ship(plot.anchor):
			span = maxf(span,field.near.local_extent(plot.anchor))
		field.near.frame_pair = false
		field.fly(span,plot.anchor)
	field.follow_origin = plot.anchor
	field.follow_axes = plot.axes
	field.refresh()
	update()


func restore_view() -> void:
	if saved.is_empty():
		return
	field.follow_origin = ""
	if saved[0]!="" and not model.feed.slots.has(saved[0]):
		field.home()
	else:
		field.focus = saved[0]
		field.camera = saved[1]
		field.pan = saved[2]
		field.span = saved[3]
		field.goal = saved[4]
		field.near.frame_pair = saved[5]
	saved = []
	field.refresh()
	update()


func update() -> void:
	var plot = model.plot
	var f = model.feed
	roles.text = "%s    /    %s"%[model.pilot if model.pilot!="" else "未接管",model.partner if model.partner!="" else "未比较"]
	roles.tooltip_text = "本舰 / 比较对象   "+roles.text
	take.disabled = not model.controllable.has(model.selected) or model.pilot==model.selected
	compare.disabled = model.selected=="" or model.selected in [model.partner,model.pilot]
	pick.disabled = not f.slots.has(model.selected)
	pick.tooltip_text = "以所选对象为绘图基准，并居中取景"
	var state: Dictionary = f.frame.get("engagement",{})
	if state.get("body_id","")!=model.pilot or state.get("target_id","")!=model.partner:
		state = {}
	var report: String = {"firing":"射击中","ceasefire":"停火"}.get(state.get("status",""),"未提供交战状态")
	status.text = "实况    /    "+report
	frame_toggle.text = "切至固定轴" if plot.rotating else "切至随轨轴"
	frame_toggle.disabled = not plot.active() or plot.primary==""
	restore_button.disabled = saved.is_empty()
	for b in views:
		b.disabled = not plot.valid
	views[0].text = "随轨 3D" if plot.rotating else "固定 3D"
	views[1].text = "轨道面" if plot.rotating else "XY 面"
	views[2].text = "面外" if plot.rotating else "YZ 面"
	if plot.valid:
		frame_label.text = "基准  "+plot.anchor+(" 原轨" if plot.anchor==model.pilot else "")+("   /   RTN · "+plot.primary if plot.rotating else "   /   固定 XYZ")
	elif plot.active():
		frame_label.text = plot.reason
	else:
		frame_label.text = "在名册接管本舰并选择比较对象，或选中任一对象设为基准。"
	for key in switches:
		var b: Button = switches[key]
		b.disabled = not plot.valid or (key=="sphere" and not field.near.geometry.radius>0.)
		var enabled: bool = not b.disabled and plot.get(key)
		if not b.has_meta("lit") or b.get_meta("lit")!=enabled:
			ui.paint(b,enabled,ui.TEXT)
			b.set_meta("lit",enabled)
	var hints := PackedStringArray()
	if plot.valid and plot.rotating and not f.tracks.has(plot.primary):
		hints.append("无主星预测，切到固定轴可查看已有轨迹")
	elif plot.valid and not f.tracks.has(plot.anchor):
		hints.append("等待基准轨迹")
	if switches.sphere.disabled:
		hints.append("未提供射程")
	if field.near.geometry.envelope and plot.cone and ui.planner.visible:
		hints.append("锥面为 Δv × 时间估算")
	elif plot.cone:
		hints.append("有效脉冲节点可显示估算锥")
	advice.text = "  ·  ".join(hints)
	var r = model.review
	if not r.event_frame.is_empty():
		values.text = "事件回看   T+%.3f s  /  %s"%[r.event_frame.time_s,r.event_frame.kind]
		if not r.event_frame.has("positions_m") and not r.event_frame.has("snapshot"):
			values.text += "\n无同刻舰位"
		return
	var own: String = model.pilot
	var other: String = model.partner
	if own=="" or other=="" or own==other:
		values.text = "选择不同的本舰和比较对象以查看相对读数"
		return
	var row: Dictionary = r.relative(model,own,other,r.branch)
	if row.is_empty():
		values.text = "该时刻缺少双方同刻样本"
		return
	var distance: float = row.p.length()
	var sep := "     /     " if condensed else "\n"
	var caption: String = "中心距   "+ui.distance_text(distance)
	if row.has("v"):
		caption += sep+"惯性速度差   "+ui.distance_text(row.v.length())+"/s"
		if distance>0.:
			var rate: float = row.p.dot(row.v)/distance
			caption += sep+"距离变化率   "+("−" if rate<0. else "+")+ui.distance_text(absf(rate))+"/s"
	values.text = caption
