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
const OFFSETS := [0.,100.,-100.,1000.,-1000.]
var planes: OptionButton
var offset: SpinBox
var axis: Label
var range_key: HBoxContainer
var gradient := TextureRect.new()
var minimum: Label
var maximum: Label
var nearest: Button
var crossing: Button
var previous: Button
var following: Button
var crossing_row: HBoxContainer
var burn_row: HBoxContainer
var burn_mid: Button
var cutoff: Button
var index := 0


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
	setup_profile()
	ui.divider(self)
	r = ui.row(self,4)
	take = ui.expand(ui.button(r,"接管所选",func(): ui.action("pilot",model.selected)))
	compare = ui.expand(ui.button(r,"比较所选",func(): ui.action("target",model.selected)))
	pick = ui.expand(ui.button(r,"设为基准",func(): choose(model.selected,true)))
	status = line(ui.DIM,13)
	r = ui.row(self)
	for key in ["sphere","cone"]:
		var caption: String = "射程球" if key=="sphere" else "位移估算"
		switches[key] = ui.expand(ui.button(r,caption,toggle_geometry.bind(key)))
	advice = line(ui.DIM,13)
	burn_row = ui.row(self,4)
	burn_mid = ui.expand(ui.button(burn_row,"燃烧中点",jump_burn.bind(.5)))
	cutoff = ui.expand(ui.button(burn_row,"关机",jump_burn.bind(1.)))
	ui.expand(ui.button(burn_row,"估算末端",jump_burn.bind(0.)))
	ui.expand(ui.button(burn_row,"取景",frame_section)).tooltip_text = "在主图放大当前位移截面，可用还原视角返回"
	r = ui.row(self)
	ui.expand(ui.button(r,"手动机动",ui.open_plan))
	ui.expand(ui.button(r,"事件记录",ui.show_events))
	hide()


func setup_profile() -> void:
	var r = ui.row(self,5)
	axis = ui.label(r,"基准面  N",ui.TEXT,14)
	planes = ui.options(r,"planes",["过基准","上方 100","下方 100","上方 1000","下方 1000","自定义"],0,func(i):
		if i<OFFSETS.size():
			set_plane(OFFSETS[i])
		else:
			offset.get_line_edit().grab_focus()
			offset.get_line_edit().select_all())
	offset = ui.spin(r,"plane_offset",0.,-1.e12,1.e12,.01,set_plane)
	offset.custom_minimum_size.x = 106
	r = ui.row(self,4)
	for key in ["grid","drops","crossings","proximity"]:
		var caption: String = {"grid":"网格","drops":"垂线","crossings":"穿面点","proximity":"距离分色"}[key]
		switches[key] = ui.expand(ui.button(r,caption,toggle_geometry.bind(key)))
	switches.drops.tooltip_text = "将主要航迹沿 N 轴或固定 Z 轴投到当前基准面。短横线标出垂足，虚线连接投影。"
	range_key = ui.row(self,6)
	var profile = field.near.geometry.profile
	minimum = ui.label(range_key,"",profile.NEAR,13)
	var ramp := GradientTexture1D.new()
	ramp.gradient = Gradient.new()
	ramp.gradient.offsets = PackedFloat32Array([0.,.04,.18,.58,1.])
	ramp.gradient.colors = PackedColorArray([profile.NEAR,profile.NEAR,profile.WARM,profile.FAR,profile.FAR])
	gradient.texture = ramp
	gradient.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	gradient.custom_minimum_size = Vector2(32.,4.)
	gradient.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	range_key.add_child(ui.expand(gradient))
	maximum = ui.label(range_key,"",profile.FAR,13)
	nearest = ui.button(self,"最近点",jump_nearest)
	nearest.clip_text = true
	crossing_row = ui.row(self,4)
	previous = ui.button(crossing_row,"‹",step_crossing.bind(-1))
	crossing = ui.expand(ui.button(crossing_row,"穿面点",step_crossing.bind(0)))
	crossing.clip_text = true
	following = ui.button(crossing_row,"›",step_crossing.bind(1))


func set_plane(value: float) -> void:
	if not is_finite(value):
		return
	model.plot.plane_offset = value
	index = 0
	field.refresh()
	ui.lanes.queue_redraw()
	update()


func jump_nearest() -> void:
	var hit: Dictionary = field.near.geometry.profile.closest
	if not hit.is_empty():
		ui.timeline.pin(hit.time,hit.side,hit.branch)


func frame_section() -> void:
	var geometry = field.near.geometry
	var estimate = geometry.estimate
	if not geometry.envelope or estimate.elapsed<=0.:
		return
	var point: PackedFloat64Array = model.plot.sample(model,model.pilot,estimate.start+estimate.elapsed,"left","base")
	if point.is_empty():
		return
	if saved.is_empty():
		saved = [field.focus,field.camera,field.pan,field.span,field.goal,field.near.frame_pair]
	field.remember_view()
	field.near.frame_pair = false
	field.follow_origin = model.plot.anchor
	field.follow_axes = model.plot.axes
	field.focus = model.plot.anchor
	model.plot.section_focus = Vector3(point[0],point[1],point[2])
	field.pan = Vector2.ZERO
	field.goal = maxf(5.,estimate.radius*4.5)
	field.span = field.goal
	field.refresh()
	update()


func jump_burn(fraction: float) -> void:
	var geometry = field.near.geometry
	if not geometry.envelope:
		return
	var estimate = geometry.estimate
	var dt: float = estimate.burn_s*fraction if fraction>0. else estimate.duration
	var t: float = estimate.start+dt
	var preview: bool = not ui.planner.burn_fit.is_empty() and not model.plot.sample(model,model.pilot,t,"left","draft").is_empty()
	ui.timeline.pin(t,"left","draft" if preview else "base")


func step_crossing(step: int) -> void:
	var hits: Array = field.near.geometry.profile.crossings
	if not hits.is_empty():
		index = posmod(index+step,hits.size())
		var hit: Dictionary = hits[index]
		ui.timeline.pin(hit.time,hit.side,hit.branch)


func update_profile() -> void:
	var plot = model.plot
	var data = field.near.geometry.profile
	var active: bool = plot.valid and model.review.event_frame.is_empty() and model.feed.replay.is_empty()
	var unit := "m" if model.feed.metric else "u"
	axis.text = "基准面  "+("N" if plot.rotating else "Z")
	planes.tooltip_text = "相对 "+plot.anchor+" 沿"+("轨道法向 N" if plot.rotating else "固定 Z 轴")+"偏移，正值向上。只移动网格和穿面判据。"
	offset.tooltip_text = planes.tooltip_text
	offset.suffix = unit
	planes.disabled = not plot.valid
	offset.editable = plot.valid
	if not offset.get_line_edit().has_focus():
		offset.set_value_no_signal(plot.plane_offset)
		planes.select(OFFSETS.find(plot.plane_offset) if OFFSETS.has(plot.plane_offset) else OFFSETS.size())
	var valid: bool = active and not data.closest.is_empty()
	var title := "预览" if data.branch=="draft" else "原轨"
	range_key.visible = valid and plot.proximity and data.varied()
	if range_key.visible:
		minimum.text = ui.distance_text(data.closest.distance)
		maximum.text = ui.distance_text(data.farthest)
		gradient.tooltip_text = "剩余预测中 "+data.subject+" 与 "+data.reference+" 的同刻三维中心距。红近、橙中、白远，颜色随预测范围变化。"
	nearest.visible = active and plot.proximity
	nearest.disabled = not valid
	nearest.text = "请重新预览以包含比较船" if data.branch=="draft" and model.partner!="" and not model.review.draft.has(model.partner) else "暂无同刻距离样本"
	if valid:
		var hit: Dictionary = data.closest
		nearest.text = "%s最近  %s    T+%.2f s"%[title,ui.distance_text(hit.distance),hit.time]
		nearest.tooltip_text = data.subject+" 与 "+data.reference+" 的预测最近点，单击定位到该时刻"
	crossing_row.visible = active and plot.crossings
	var n: int = data.crossings.size()
	previous.disabled = n<2
	following.disabled = n<2
	crossing.disabled = n==0
	crossing.text = "当前预测内无穿面点" if data.has_track else "等待相对轨迹"
	if n>0:
		index = mini(index,n-1)
		var hit: Dictionary = data.crossings[index]
		crossing.text = "%s  %s  T+%.2f s   %d/%d"%[data.subject,"↑ 上穿" if hit.rising else "↓ 下穿",hit.time,index+1,n]
		crossing.tooltip_text = title+"穿过当前基准面，单击定位，左右切换穿面点"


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
	index = 0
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
	index = 0
	refresh()
	if frame:
		orient(0)


func refresh() -> void:
	model.tracks_dirty = true
	model.refresh_track()
	field.refresh()
	ui.lanes.queue_redraw()
	update()


func toggle_axes() -> void:
	index = 0
	model.plot.section_focus = Vector3.ZERO
	model.plot.rotating = not model.plot.rotating
	field.follow_origin = ""
	model.plot.sync(model)
	refresh()


func toggle_geometry(key: String) -> void:
	model.plot.set(key,not model.plot.get(key))
	field.refresh()
	ui.lanes.queue_redraw()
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
	if field.follow_origin!=plot.anchor or not plot.section_focus.is_zero_approx():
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
	model.plot.section_focus = Vector3.ZERO
	if saved[0]!="" and not model.known(saved[0]):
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
	update_profile()
	roles.text = "%s    /    %s"%[model.pilot if model.pilot!="" else "未接管",model.partner if model.partner!="" else "未比较"]
	roles.tooltip_text = "本舰 / 比较对象   "+roles.text
	take.disabled = not model.controllable.has(model.selected) or model.pilot==model.selected
	compare.disabled = not f.slots.has(model.selected) or model.selected in [model.partner,model.pilot]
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
		b.disabled = not plot.valid or (key=="sphere" and not field.near.geometry.radius>0.) or (key=="cone" and not f.metric)
		var enabled: bool = not b.disabled and plot.get(key)
		if not b.has_meta("lit") or b.get_meta("lit")!=enabled:
			ui.paint(b,enabled,ui.TEXT)
			b.set_meta("lit",enabled)
	var hints := PackedStringArray()
	if plot.valid and plot.rotating and not f.tracks.has(plot.primary):
		hints.append("无主星预测，切到固定轴可查看已有轨迹")
	elif plot.valid and not f.tracks.has(plot.anchor):
		hints.append("等待基准轨迹")
	switches.sphere.tooltip_text = "未提供射程" if switches.sphere.disabled else "显示当前场景提供的范围"
	var estimate = field.near.geometry.estimate
	burn_row.visible = plot.valid and plot.cone and field.near.geometry.envelope
	burn_mid.disabled = estimate.burn_s*.5>estimate.duration
	cutoff.disabled = estimate.burn_s>estimate.duration
	if plot.valid and plot.cone and not estimate.caption.is_empty():
		hints.append(estimate.caption)
	advice.text = "\n".join(hints)
	advice.tooltip_text = estimate.tooltip
	switches.cone.tooltip_text = estimate.tooltip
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
