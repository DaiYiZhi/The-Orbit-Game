extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## User inputs for the application-side patched-conic search. Results come
## exclusively from the confirmed simulation session.
const Ui = preload("res://styles/widgets.gd")
var game
var destination: OptionButton
var formation:CheckButton
var group_note:Label
var stops: LineEdit
var days: LineEdit
var altitude: LineEdit
var capture: CheckButton
var finite: CheckButton
var auto_via: CheckButton
var assist_range:=VBoxContainer.new()
var min_assists:LineEdit
var max_assists:LineEdit
var flyby_floor:LineEdit
var beam_width:LineEdit
var allowed:LineEdit
var optimize: CheckButton
var available := {}
const DAY:=86400.
const Names=preload("res://mods/orbit_game/frontend/classic/solar.gd")
var limits=preload("res://mods/orbit_game/frontend/plan_limits.gd").new()
const Search=preload("res://mods/orbit_game/frontend/search_options.gd")
var search=Search.new()
var launch_row:HBoxContainer
var fill_window:Button
var window:=VBoxContainer.new()
var minimum:LineEdit
var maximum:LineEdit
var wait_days:LineEdit
var correction:CheckButton
var fraction:LineEdit
var info:Label
var loading:=false
var advanced:=VBoxContainer.new()
var advanced_button:Button
var _destination_defaults:=false
var _primary:=""
var _defaults:Dictionary={}
var has_preset:=false
var propulsion:=OptionButton.new()
var torch_box:=VBoxContainer.new()
var torch_times:=VBoxContainer.new()
var torch_drive:=VBoxContainer.new()
var torch_caption:Label
var torch_value:LineEdit
var torch_readout:Label
var time_caption:Label
var boost:LineEdit
var brake:LineEdit
var _last_power:=0
var _force_text:="24000"
var _accel_text:="2"
var _normal_days:=""
var _torch_days:=""


func _toggle(text: String, start := false, parent:Control=null) -> CheckButton:
	var button := CheckButton.new()
	button.text=text
	button.button_pressed=start
	button.toggled.connect(func(_value): _changed())
	if parent:
		parent.add_child(button)
	else:
		add_child(button)
	return button


func _changed(_value = null) -> void:
	if loading:
		return
	if formation.button_pressed:
		optimize.set_pressed_no_signal(true)
	optimize.disabled=formation.button_pressed
	stops.editable=not auto_via.button_pressed
	assist_range.visible=auto_via.button_pressed
	var powered:=propulsion.selected>0
	torch_box.visible=powered
	torch_times.visible=propulsion.selected==1
	torch_drive.visible=propulsion.selected>=2
	torch_caption.text="两段恒推力  N" if propulsion.selected==2 else "两段目标加速度  m/s²"
	_time_label(powered)
	days.tooltip_text="翻转与抵达时刻由求解器计算，此处限定最长在途时间" if propulsion.selected>=2 else "从点火到抵达的天数"
	optimize.text="扫描起飞窗口" if powered else "扫描出发窗口与在途时长"
	search.set_powered(powered)
	launch_row.visible=optimize.button_pressed
	fill_window.visible=not powered
	window.visible=optimize.button_pressed and not powered
	limits.objective.get_parent().visible=not powered
	advanced_button.visible=not powered
	if powered:
		advanced.hide()
	auto_via.disabled=powered
	finite.disabled=powered
	correction.disabled=powered or (auto_via.button_pressed and min_assists.text!="0") or (not auto_via.button_pressed and stops.text.strip_edges()!="")
	fraction.editable=correction.button_pressed and not correction.disabled
	fraction.get_parent().visible=fraction.editable
	limits.objective.disabled=powered
	describe()
	game.invalidate()


func _time_label(powered: bool) -> void:
	time_caption.text=(Catalog.t("总航程 天") if propulsion.selected==1 else Catalog.t("航程上限 天") if powered else Catalog.t("参考航程 天"))+Catalog.t("   /   到达高度 km")


func localize() -> void:
	_time_label(propulsion.selected>0)
	for i in destination.item_count:
		var id: String = destination.get_item_metadata(i)
		var title := Catalog.t(Names.NAMES.get(id,game.api.body(id).get("id",id)))
		destination.set_item_text(i,title if title==id else title+" · "+id)
	search.localize()
	search.caption()
	describe()


func setup(owner_mod) -> void:
	game=owner_mod
	add_theme_constant_override("separation",6)
	formation=_toggle("应用到选中飞船")
	formation.toggled.connect(func(_on):refresh_destinations())
	group_note=Ui.label(self,"",Ui.AMBER,13)
	group_note.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	destination=OptionButton.new()
	destination.fit_to_longest_item=false
	destination.clip_text=true
	destination.item_selected.connect(_destination)
	add_child(destination)
	info=Ui.label(self,"",Ui.CYAN,13)
	info.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	for name in ["常规转移 / 引力借力","火炬 · 指定航程和燃烧时长","火炬 · 指定推力求最快抵达","火炬 · 指定加速度求最快抵达"]:
		propulsion.add_item(name)
	propulsion.fit_to_longest_item=false
	propulsion.clip_text=true
	add_child(propulsion)
	propulsion.item_selected.connect(_propulsion_changed)
	var title_index:=get_child_count()
	var fields := Ui.fields(self,"参考航程 天   /   到达高度 km",[3.5,100],["关闭搜索时固定飞行时间","距离目标天体表面的高度"])
	time_caption=get_child(title_index) as Label
	days=fields[0]
	altitude=fields[1]
	add_child(torch_box)
	torch_box.add_child(torch_times)
	var durations:=Ui.fields(torch_times,"加速天数   /   制动天数",[18,18],["从点火起连续加速","抵达前连续制动"])
	boost=durations[0]
	brake=durations[1]
	torch_box.add_child(torch_drive)
	torch_caption=Ui.label(torch_drive,"",Ui.MUTED,13)
	torch_value=Ui.edit(torch_drive,_force_text,"根据初始质量限制在额定推力以内")
	for input in [boost,brake,torch_value]:
		input.text_changed.connect(_changed)
	torch_readout=Ui.label(torch_box,"",Ui.AMBER,13)
	torch_readout.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	optimize=_toggle("扫描出发窗口与在途时长",true)
	add_child(window)
	var range_fields:=Ui.fields(window,"在途下限 天   /   在途上限 天",["",""],["自动","自动"])
	minimum=range_fields[0]
	maximum=range_fields[1]
	launch_row=Ui.row(self)
	Ui.label(launch_row,"最迟出发 +天",Ui.MUTED,13)
	wait_days=Ui.edit(launch_row,"","相对最早出发，留空自动")
	wait_days.placeholder_text="自动"
	fill_window=Ui.button(launch_row,"填满剩余时间",_full_window)
	for field in [minimum,maximum,wait_days]:
		field.text_changed.connect(_changed)
	add_child(limits)
	limits.setup(game)
	add_child(search)
	search.setup(game,false)
	capture=_toggle("到达后捕获入圆轨道",true)
	advanced_button=Ui.button(self,"途经站、推力与修正 ▾",func():advanced.visible=not advanced.visible)
	add_child(advanced)
	advanced.hide()
	advanced.add_theme_constant_override("separation",6)
	auto_via=_toggle("自动搜索途经天体",false,advanced)
	advanced.add_child(assist_range)
	var bounds:=Ui.fields(assist_range,"借力次数   /   最少、最多",[1,2],["0 允许直达参与比较","至多 6 站，允许回访"])
	min_assists=bounds[0]
	max_assists=bounds[1]
	allowed=Ui.fields(assist_range,"可选天体 ID   /   留空自动",[""],["例如 jupiter, saturn。只搜索与任务同一中心的天体。"])[0]
	var flyby:=Ui.fields(advanced,"最低飞掠高度 km   /   搜索宽度",[100,4],["中间站独立求解高度，与目的地分开","每个天体保留的中间状态数，1 至 64"])
	flyby_floor=flyby[0]
	beam_width=flyby[1]
	Ui.label(advanced,"途经天体 ID   /   按顺序用逗号分隔",Ui.MUTED,13)
	stops=Ui.edit(advanced,"","留空为直达。可按顺序输入最多六个天体 ID")
	stops.placeholder_text="例如 europa, ganymede"
	for control in [days,altitude,stops,min_assists,max_assists,allowed,flyby_floor,beam_width]:
		control.text_changed.connect(_changed)
	finite=_toggle("按额定推力拟合",false,advanced)
	correction=_toggle("直达途中修正",false,advanced)
	var timing:=Ui.row(advanced)
	Ui.label(timing,"修正时刻   /   在途百分比",Ui.MUTED,13)
	fraction=Ui.edit(timing,"85","10 至 95")
	fraction.text_changed.connect(_changed)
	var files:=Ui.row(self)
	Ui.button(files,"保存航线",save_route)
	Ui.button(files,"读取航线",load_route)
	Ui.label(advanced,"未勾选捕获时为飞掠。时间窗口按当前时刻起算，点火前须复核并确认。",Ui.MUTED,13).autowrap_mode=TextServer.AUTOWRAP_WORD_SMART


func _propulsion_changed(index:int) -> void:
	if _last_power==2:
		_force_text=torch_value.text
	elif _last_power==3:
		_accel_text=torch_value.text
	if index==0 and _last_power!=0:
		_torch_days=days.text
		days.text=_normal_days
	elif index!=0 and _last_power==0:
		_normal_days=days.text
		days.text=_torch_days
	if index>=2:
		torch_value.text=_force_text if index==2 else _accel_text
	_last_power=index
	_changed()


func _destination(_index:int) -> void:
	if loading:
		return
	if propulsion.selected>0:
		_changed()
		return
	var id:String=destination.get_item_metadata(destination.selected)
	var estimate:=_estimate_days(id)
	if id==_defaults.target or (_destination_defaults and estimate<=365.) or (not has_preset and estimate<=365.):
		days.text=str(_defaults.days) if has_preset or id==_defaults.target else str(_reference_days(id))
		capture.set_pressed_no_signal(_defaults.capture)
		for field in [minimum,maximum,wait_days]:
			field.clear()
		correction.set_pressed_no_signal(false)
		_destination_defaults=false
	elif estimate>365.:
		var left:=_remaining()
		days.text=String.num(minf(estimate,maxf(.01,left*.90)),4)
		_full_window()
		_destination_defaults=true
	_changed()


func _estimate_days(id:String) -> float:
	var sun:Dictionary=game.api.body("sun")
	if sun.is_empty() or _primary=="" or _primary=="sun" or _primary=="jupiter" or id=="moon" or sun.m<=0.:
		return 0.
	var f=game.ui.feed
	var a:float=.5*(f.relative(_primary,"sun").length()+f.relative(id,"sun").length())
	return PI*sqrt(a*a*a/(6.67430e-11*sun.m))/DAY


func _reference_days(id:String) -> float:
	var estimate:=_estimate_days(id)
	if estimate<=0.:
		estimate=3.5
	return maxf(600./DAY,minf(estimate,.9*_remaining()))


func _remaining() -> float:
	return maxf(0.,(game.end_time()-float(game.api.time_s))/DAY)


func _full_window() -> void:
	var left:=_remaining()
	if left<=0.:
		return
	var ref:=maxf(.01,days.text.to_float())
	minimum.text=String.num(maxf(.01,minf(left*.05,ref*.2)),5)
	maximum.text=String.num(left,7)
	wait_days.text=String.num(minf(380.,left*.25),5)
	correction.set_pressed_no_signal(ref>365.)
	_changed()


func unavailable_reason() -> String:
	if formation.button_pressed and game.ui.model.fleet_selection.members.is_empty():
		return Catalog.t("请先在名册或星图中选择飞船。")
	if game.level.get("rail","")=="":
		return Catalog.t("请在主菜单「星历与时长」为本关选择 .trk 星历。")
	if _primary=="" or game.api.body(_primary).is_empty():
		return Catalog.t("当前星历缺少驾驶船的出发天体。")
	if destination.selected<0:
		return Catalog.t("星历中没有可用的其他目的地。请选择包含目标天体质量和半径的星历。")
	if game.end_time()-float(game.api.time_s)<600.05:
		return Catalog.t("剩余模拟时间不足。远航至少需要 600 秒在途时间及点火延迟。")
	return ""


func describe() -> void:
	formation.text=Catalog.t("应用到选中飞船  ·  %d 艘")%game.ui.model.fleet_selection.members.size()
	group_note.visible=formation.button_pressed
	group_note.text=Catalog.t("各船独立选窗和计算用油，每船保留一条可行航线。下方预算逐船应用，确认前可检查失败原因。")
	var reason:=unavailable_reason()
	if reason!="":
		info.text=reason
		torch_readout.text=""
		return
	var id:String=destination.get_item_metadata(destination.selected)
	var body:Dictionary=game.api.body(id)
	if body.is_empty():
		return
	var estimate:=_estimate_days(id)
	var mode:=Catalog.t("自动选站") if auto_via.button_pressed else (Catalog.t("直达") if stops.text.strip_edges()=="" else Catalog.t("指定途经站"))
	if correction.button_pressed and not correction.disabled:
		mode+=Catalog.t(" · 途中修正")
	advanced_button.text=Catalog.t("途经站与修正   ·   ")+mode+"  ▾"
	info.text=Catalog.t("可用 %.3f 天  ·  目标半径 %.1f km")%[_remaining(),float(body.r)/1000.]
	if formation.button_pressed:
		info.text+=Catalog.t("\n按各船起点求解，预计出发与抵达时间可能不同。")
		torch_readout.text=Catalog.t("每艘船独立检查额定推力和可用燃料。")
	elif propulsion.selected>0:
		_torch_info(id)
	elif estimate>0.:
		info.text+=Catalog.t("\n两体半椭圆参考 %.1f 天")%estimate
		var estimated_dv:=_estimate_dv(body)
		if estimated_dv>0.:
			info.text+=Catalog.t("   ·   Δv 约 %.0f m/s")%estimated_dv
	if id.ends_with("_barycenter"):
		info.text+=Catalog.t("\n星历以系统质心近似行星位置。")
	if optimize.button_pressed and propulsion.selected==0:
		info.text+="\n"+(Catalog.t("留空按参考航程和停泊周期自动取窗") if maximum.text=="" and wait_days.text=="" else Catalog.t("等待和航程合计不超过剩余时长"))


func _torch_info(id:String) -> void:
	var ship:Dictionary=game.api.body(game.pilot)
	if ship.is_empty() or game.api.header.get("mass_kg",[]).size()<=int(ship.idx):
		return
	var m:=float(game.api.header.mass_kg[ship.idx])
	var dry:float=float(ship.tags.dry_kg)+maxf(0.,limits.reserve.text.to_float())
	var ve:=float(ship.tags.isp_s)*9.80665
	var rating:=float(ship.tags.thrust_n)
	if m<=dry or dry<=0. or rating<=0.:
		torch_readout.text="无可用推进剂或主机推力。"
		return
	var dist:float=game.ui.feed.relative(id,game.pilot).length()
	var a:float=rating/m
	var reach:float=(m-dry)*ve/rating/DAY
	var line:=Catalog.t("额定 %.2f kN   ·   满推续航 %.4f 天")%[rating*.001,reach]
	if propulsion.selected==1:
		var total:=days.text.to_float()
		var t1:=boost.text.to_float()
		var t2:=brake.text.to_float()
		var gap:=total-t1-t2
		if gap<-.000000001 or minf(t1,t2)<=0.:
			line+=Catalog.t("\n加速和制动时长必须为正，合计不能超过总航程。")
		else:
			var speed:=dist/(maxf(0.,gap)+.5*(t1+t2))/DAY
			line+=Catalog.t("\n滑行 %.4f 天   ·   直线估算 Δv %.2f km/s")%[maxf(0.,gap),2.*speed*.001]
	else:
		var value:=torch_value.text.to_float()
		a=value/m if propulsion.selected==2 else value
		if a<=0. or not is_finite(a) or a*m>rating:
			line+=Catalog.t("\n请输入正值，起始加速度上限 %.5f m/s²。")%(rating/m)
		else:
			var life:float=(m-dry)*ve/(m*a) if propulsion.selected==2 else ve*log(m/dry)/a
			line+=Catalog.t("\n直线参考 %.3f 天   ·   可燃 %.3f 天")%[2.*sqrt(dist/a)/DAY,life/DAY]
	torch_readout.text=line+Catalog.t("\n直达，两段惯性推力。翻转按推力换向处理。")


func _estimate_dv(target:Dictionary) -> float:
	# Hohmann reference, coplanar and circular. It does not gate the solver.
	if auto_via.button_pressed or stops.text.strip_edges()!="" or not altitude.text.is_valid_float():
		return 0.
	var origin:Dictionary=game.api.body(_primary)
	var sun:Dictionary=game.api.body("sun")
	if origin.is_empty() or sun.is_empty() or game.pilot=="":
		return 0.
	var f=game.ui.feed
	var r1:float=f.relative(origin.body_id,"sun").length()
	var r2:float=f.relative(target.body_id,"sun").length()
	var rp:float=f.relative(game.pilot,origin.body_id).length()
	var arrival_radius:=float(target.r)+altitude.text.to_float()*1000.
	if minf(minf(r1,r2),minf(rp,arrival_radius))<=0.:
		return 0.
	var mu_sun:=6.67430e-11*float(sun.m)
	var mu_start:=6.67430e-11*float(origin.m)
	var mu_end:=6.67430e-11*float(target.m)
	var v1:=sqrt(mu_sun/r1)*(sqrt(2.*r2/(r1+r2))-1.)
	var v2:=sqrt(mu_sun/r2)*(1.-sqrt(2.*r1/(r1+r2)))
	var dv:=sqrt(2.*mu_start/rp+v1*v1)-sqrt(mu_start/rp)
	if capture.button_pressed:
		dv+=sqrt(2.*mu_end/arrival_radius+v2*v2)-sqrt(mu_end/arrival_radius)
	return dv


func anchor() -> String:
	if formation.button_pressed:
		var ids:Array=game.ui.model.fleet_selection.members.keys()
		return "" if ids.is_empty() else ids.front()
	return game.pilot


func refresh_destinations() -> void:
	var previous:String=destination.get_item_metadata(destination.selected) if destination.selected>=0 else ""
	_destinations(previous)
	describe()


func _destinations(previous:String) -> void:
	available.clear()
	destination.clear()
	var ship:=anchor()
	_primary=str(game.api.body(ship).get("tags",{}).get("primary",""))
	var preset:Dictionary=game.level.get("transfer",{})
	var preferred:String=previous if previous!="" else preset.get("target","")
	var mixed:=false
	if formation.button_pressed:
		for member in game.ui.model.fleet_selection.members:
			if game.ui.model.primary(member)!=_primary:
				mixed=true
				break
	var choice:=-1
	var nearest:=INF
	for b in game.api.bodies:
		var id:=str(b.body_id)
		if b.tags.get("dynamic",false) or (id==_primary and not mixed) or id=="sun" or float(b.m)<=0. or float(b.r)<=0.:
			continue
		available[id]=true
		var label_text:=Catalog.t(Names.NAMES.get(id,b.id))
		destination.add_item(label_text if label_text==id else label_text+" · "+id)
		destination.set_item_metadata(destination.item_count-1,id)
		var distance:float=game.relative(ship,id).length() if ship!="" and id!=_primary else INF
		if choice<0 or id==preferred or distance<nearest:
			choice=destination.item_count-1
			nearest=-1. if id==preferred else distance
	destination.select(choice)


func populate() -> void:
	loading=true
	formation.set_pressed_no_signal(false)
	_destination_defaults=false
	advanced.hide()
	_destinations("")
	var preset:Dictionary=game.level.get("transfer",{})
	var preferred:String=preset.get("target","")
	var choice:=destination.selected
	has_preset=available.has(preferred)
	var selected_id:String=destination.get_item_metadata(choice) if choice>=0 else ""
	_defaults=preset if has_preset else {
		"target":selected_id,"days":_reference_days(selected_id) if choice>=0 else 3.5,
		"altitude_km":100.,"capture":false,"optimize":true}
	days.text=str(_defaults.days)
	altitude.text=str(_defaults.altitude_km)
	stops.text=""
	var defaults:Dictionary=game.level.planning.assists
	min_assists.text=str(int(defaults.min))
	max_assists.text=str(int(defaults.max))
	allowed.clear()
	flyby_floor.text=str(defaults.flyby_floor_m/1000.)
	beam_width.text=str(int(defaults.beam_width))
	stops.editable=true
	auto_via.set_pressed_no_signal(false)
	finite.set_pressed_no_signal(false)
	capture.set_pressed_no_signal(_defaults.capture)
	optimize.set_pressed_no_signal(_defaults.optimize)
	_last_power=1 if _defaults.get("torch",false) else 0
	propulsion.select(_last_power)
	_normal_days=days.text
	_torch_days=days.text if _last_power>0 else "40"
	boost.text=str(_defaults.boost_days) if _last_power>0 else "18"
	brake.text=str(_defaults.brake_days) if _last_power>0 else "18"
	_force_text="24000"
	_accel_text="2"
	torch_value.text=_force_text
	limits.restore({})
	search.restore({})
	for field in [minimum,maximum,wait_days]:
		field.clear()
	correction.set_pressed_no_signal(false)
	fraction.text="85"
	loading=false
	if not has_preset and choice>=0 and _estimate_days(selected_id)>365.:
		_full_window()
	_changed()


func arguments() -> Dictionary:
	var reason:=unavailable_reason()
	if reason!="":
		game.problem(reason)
		return {}
	var numbers:=Ui.values([days,altitude])
	if destination.selected<0 or numbers.size()!=2 or numbers[0]<=0. or numbers[1]<=0.:
		game.problem(Catalog.t("请检查目的地、飞行天数与到达高度。"))
		return {}
	var via: Array[String]=[]
	if propulsion.selected==0 and not auto_via.button_pressed:
		for part in stops.text.replace("，",",").split(",",false):
			var id:=part.strip_edges().to_lower()
			if not available.has(id) and available.has(id+"_barycenter"):
				id+="_barycenter"
			if not available.has(id) or via.size()>=6:
				game.problem(Catalog.t("途经天体不可用或超过六站。"))
				return {}
			via.append(id)
	var args:Dictionary=limits.arguments(formation.button_pressed)
	if args.is_empty():
		return {}
	var controls:Dictionary=search.arguments()
	if controls.is_empty():
		return {}
	args.merge(controls)
	if optimize.button_pressed and wait_days.text.strip_edges()!="":
		if not wait_days.text.is_valid_float() or wait_days.text.to_float()<0. or not is_finite(wait_days.text.to_float()*DAY):
			game.problem(Catalog.t("最迟出发等待天数须为非负数。"))
			return {}
		args.wait_s=wait_days.text.to_float()*DAY
	if numbers[0]*DAY<600.:
		game.problem(Catalog.t("参考航程至少 600 秒。"))
		return {}
	if propulsion.selected>0:
		args.objective="earliest" if propulsion.selected>=2 else "min_dv"
		if propulsion.selected==1 and numbers[0]*DAY>game.end_time()-game.api.time_s-game.editor.delay.text.to_float():
			game.problem(Catalog.t("总航程和点火延迟超出本关剩余时长。"))
			return {}
		args.merge({"torch":true,"target_id":destination.get_item_metadata(destination.selected),
			"flight_s":numbers[0]*DAY,"altitude_m":numbers[1]*1000.,"via":[],
			"optimize":optimize.button_pressed,"capture":capture.button_pressed,"finite":false,"auto_via":false})
		if propulsion.selected==1:
			var phases:=Ui.values([boost,brake])
			if phases.size()!=2 or minf(phases[0],phases[1])<=0. or phases[0]+phases[1]>numbers[0]+1.e-12:
				game.problem(Catalog.t("加速、制动时长均须大于零，合计不能超过总航程。"))
				return {}
			args.burn_duration_s=phases[0]*DAY
			args.brake_duration_s=phases[1]*DAY
		else:
			var drive:=Ui.values([torch_value])
			if drive.is_empty() or drive[0]<=0.:
				game.problem(Catalog.t("请填写正的推力或加速度。"))
				return {}
			var own:Dictionary=game.api.body(anchor())
			var mass:=float(game.api.header.mass_kg[own.idx])
			var initial_force:float=drive[0] if propulsion.selected==2 else drive[0]*mass
			if not formation.button_pressed and initial_force>float(own.tags.thrust_n):
				game.problem(Catalog.t("点火推力超过本船额定值 %.3f N。")%float(own.tags.thrust_n))
				return {}
			args["thrust_n" if propulsion.selected==2 else "acceleration_m_s2"]=drive[0]
		return args
	if optimize.button_pressed:
		for field in [minimum,maximum,wait_days]:
			if field.text.strip_edges()=="":
				continue
			if not field.text.is_valid_float() or not is_finite(field.text.to_float()*DAY) or field.text.to_float()<0.:
				game.problem(Catalog.t("请检查出发窗口和在途时间，单位为天。"))
				return {}
		if maximum.text!="" or minimum.text!="" or numbers[0]>365.:
			var upper:=maximum.text.to_float() if maximum.text!="" else minf(_remaining(),float(numbers[0])*1.16)
			var lower:=minimum.text.to_float() if minimum.text!="" else maxf(600./DAY,minf(numbers[0],upper)*.12)
			if lower*DAY<600. or lower>upper or lower>=_remaining():
				game.problem(Catalog.t("在途下限须至少 600 秒，小于剩余时间，且不超过上限。"))
				return {}
			args.min_flight_s=lower*DAY
			args.max_flight_s=upper*DAY
		if not args.has("wait_s") and args.has("max_flight_s"):
			args.wait_s=minf(380.,_remaining()*.25)*DAY
	if auto_via.button_pressed or not via.is_empty():
		var policy:Dictionary=game.level.planning
		if not flyby_floor.text.is_valid_float() or not is_finite(flyby_floor.text.to_float()*1000.) or flyby_floor.text.to_float()<0.:
			game.problem(Catalog.t("最低飞掠高度须为非负数。"))
			return {}
		if not beam_width.text.is_valid_int() or beam_width.text.to_int()<1 or beam_width.text.to_int()>policy.beam_limit:
			game.problem(Catalog.t("搜索宽度须在 1 至 %d 之间。")%int(policy.beam_limit))
			return {}
		args.flyby_floor_m=flyby_floor.text.to_float()*1000.
		args.beam_width=beam_width.text.to_int()
		if auto_via.button_pressed:
			if not min_assists.text.is_valid_int() or not max_assists.text.is_valid_int() or min_assists.text.to_int()<0 or max_assists.text.to_int()<min_assists.text.to_int() or max_assists.text.to_int()>policy.max_assists:
				game.problem(Catalog.t("借力次数须在 0 至 %d 之间，最少次数不能超过最多次数。")%int(policy.max_assists))
				return {}
			args.min_assists=min_assists.text.to_int()
			args.max_assists=max_assists.text.to_int()
			var pool:Array[String]=[]
			for part in allowed.text.replace("，",",").split(",",false):
				var id:=part.strip_edges().to_lower()
				if id=="":
					continue
				if not available.has(id) and available.has(id+"_barycenter"):
					id+="_barycenter"
				if not pool.has(id):
					pool.append(id)
			if not pool.is_empty():
				args.assist_bodies=pool
	if correction.button_pressed and not correction.disabled:
		if not fraction.text.is_valid_float() or not (fraction.text.to_float()>=10. and fraction.text.to_float()<=95.):
			game.problem(Catalog.t("中途修正时刻须在航程的 10% 至 95% 之间。"))
			return {}
		args.correction_fraction=fraction.text.to_float()*.01
	args.merge({"target_id":destination.get_item_metadata(destination.selected),"flight_s":numbers[0]*DAY,
		"altitude_m":numbers[1]*1000.,"via":via,"optimize":optimize.button_pressed,
		"capture":capture.button_pressed,"finite":finite.button_pressed,"auto_via":auto_via.button_pressed})
	return args


func _path() -> String:
	var slot: String=game.level.level
	if game.api._testing:
		slot="test_%s"%OS.get_process_id()
	return "user://orbit_route_%s.json"%slot


func save_route() -> bool:
	var saved:=arguments()
	if saved.is_empty():
		return false
	saved.level=game.level.level
	var delay:String=game.editor.delay.text
	if not delay.is_valid_float() or not is_finite(delay.to_float()) or delay.to_float()<.05:
		game.problem(Catalog.t("请检查最早出发延迟。"))
		return false
	saved.delay_s=delay.to_float()
	saved.schema="orbit_game.route.v1"
	var ok:=preload("res://mods/orbit_game/frontend/local_json.gd").save(_path(),saved)
	if ok:
		game.inform(Catalog.t("航线设置已保存。仅保存目标和搜索参数。"))
	else:
		game.problem(Catalog.t("保存航线失败。"))
	return ok


func load_route() -> bool:
	var file:=FileAccess.open(_path(),FileAccess.READ)
	if file==null or file.get_length()>16384:
		game.problem(Catalog.t("当前任务没有可读航线。"))
		return false
	var data=JSON.parse_string(file.get_as_text())
	file.close()
	if not _valid(data):
		game.problem(Catalog.t("航线内容与当前任务不匹配。"))
		return false
	game.invalidate()
	loading=true
	for i in destination.item_count:
		if destination.get_item_metadata(i)==data.target_id:
			destination.select(i)
	days.text=str(data.flight_s/86400.)
	altitude.text=str(data.altitude_m/1000.)
	stops.text=", ".join(data.via)
	stops.editable=not data.auto_via
	auto_via.set_pressed_no_signal(data.auto_via)
	var defaults:Dictionary=game.level.planning.assists
	min_assists.text=str(int(data.get("min_assists",defaults.min)))
	max_assists.text=str(int(data.get("max_assists",defaults.max)))
	allowed.text=", ".join(data.get("assist_bodies",[]))
	beam_width.text=str(int(data.get("beam_width",defaults.beam_width)))
	flyby_floor.text=str(float(data.get("flyby_floor_m",defaults.flyby_floor_m))/1000.)
	capture.set_pressed_no_signal(data.capture)
	optimize.set_pressed_no_signal(data.optimize)
	finite.set_pressed_no_signal(data.finite)
	_last_power=0
	if data.get("torch",false):
		_last_power=2 if data.has("thrust_n") else (3 if data.has("acceleration_m_s2") else 1)
		_torch_days=days.text
		if _last_power==1:
			boost.text=String.num(float(data.burn_duration_s)/DAY,10)
			brake.text=String.num(float(data.brake_duration_s)/DAY,10)
		else:
			torch_value.text=str(data.get("thrust_n",data.get("acceleration_m_s2")))
	else:
		_normal_days=days.text
	propulsion.select(_last_power)
	limits.restore(data)
	search.restore(data)
	if data.has("delay_s"):
		game.editor.delay.text=str(data.delay_s)
	for pair in [[minimum,"min_flight_s"],[maximum,"max_flight_s"],[wait_days,"wait_s"]]:
		pair[0].text=String.num(float(data[pair[1]])/DAY,10) if data.has(pair[1]) else ""
	correction.set_pressed_no_signal(data.has("correction_fraction"))
	fraction.text=String.num(float(data.get("correction_fraction",.85))*100.,5)
	loading=false
	_changed()
	game.inform(Catalog.t("已读入航线设置。请重新搜索、复核并确认。"))
	return true


func _valid(data) -> bool:
	if not data is Dictionary or data.get("schema")!="orbit_game.route.v1" or data.get("level")!=game.level.level:
		return false
	if not data.get("target_id") is String or not available.has(data.target_id):
		return false
	if not search.valid(data):
		return false
	if data.get("objective","min_dv") not in limits.KEYS:
		return false
	for key in ["min_assists","max_assists","beam_width","flyby_floor_m"]:
		if not data.has(key):
			continue
		var x=data[key]
		if not (x is int or x is float) or not is_finite(x) or x<0.:
			return false
		if key!="flyby_floor_m" and (x!=floor(x) or x>64):
			return false
	if not data.get("assist_bodies",[]) is Array:
		return false
	if data.get("min_assists",1)>data.get("max_assists",2) or data.get("max_assists",2)>game.level.planning.max_assists or data.get("beam_width",4)<1:
		return false
	for id in data.get("assist_bodies",[]):
		if not id is String:
			return false
	if not data.get("torch",false) is bool:
		return false
	if data.get("torch",false):
		var drive_modes:=int(data.has("thrust_n"))+int(data.has("acceleration_m_s2"))
		if drive_modes>1 or (drive_modes==0 and not (data.has("burn_duration_s") and data.has("brake_duration_s"))):
			return false
		for key in ["thrust_n","acceleration_m_s2","burn_duration_s","brake_duration_s"]:
			if data.has(key) and (not (data[key] is float or data[key] is int) or not is_finite(data[key]) or data[key]<=0.):
				return false
	for key in ["budget_m_s","reserve_kg","wait_s","min_flight_s","max_flight_s","correction_fraction"]:
		if data.has(key) and (not (data[key] is int or data[key] is float) or not is_finite(data[key]) or data[key]<0.):
			return false
	for k in ["auto_via","capture","optimize","finite"]:
		if not data.get(k) is bool:
			return false
	for k in ["flight_s","altitude_m"]:
		var x=data.get(k)
		if not (x is int or x is float) or not is_finite(x) or x<=0.:
			return false
	if not data.get("via") is Array or data.via.size()>6 or (data.auto_via and not data.via.is_empty()):
		return false
	for id in data.via:
		if not id is String or not available.has(id):
			return false
	return true


func summary(review: Dictionary) -> String:
	if review.get("torch",false):
		var start:=float(review.effective_s)+float(review.nodes[0].at_s)
		var boost_end:=float(review.boost_end_s)
		var braking:=float(review.brake_start_s)
		var end:=float(review.end_s)
		var report:=PackedStringArray()
		report.append(Catalog.t("点火 T+%.6f 天    抵达 T+%.6f 天")%[start/DAY,end/DAY])
		report.append(Catalog.t("加速 %.5f 天   ·   初始 %.3f kN")%[(boost_end-start)/DAY,float(review.boost_n)*.001])
		report.append(Catalog.t("滑行 %.5f 天   ·   推力换向 %.2f°")%[(braking-boost_end)/DAY,rad_to_deg(review.turn_rad)])
		report.append(Catalog.t("制动 T+%.6f 天   ·   持续 %.5f 天")%[braking/DAY,(end-braking)/DAY])
		report.append(Catalog.t("制动初始 %.3f kN   ·   余油 %.2f kg")%[review.brake_n*.001,review.remaining_kg])
		report.append(Catalog.t("到达高度 %.3f km   ·   相对速度 %.3f m/s")%[review.altitude_m*.001,review.relative_speed_m_s])
		report.append(Catalog.t("已复核 %d 个推力段，使用惯性方向。")%review.nodes.size())
		return "\n".join(report)
	var lines:=[Catalog.t("搜索候选  %d   /   航程 %.3f 天")%[int(review.candidates),(float(review.end_s)-float(review.nodes[0].at_s)-float(review.effective_s))/86400.]]
	lines.append(Catalog.t("首次点火 T+%.5f 天  ·  抵达 T+%.5f 天")%[(review.nodes[0].at_s+review.effective_s)/DAY,review.end_s/DAY])
	lines.append(limits.report(review).strip_edges())
	for node in review.nodes:
		var value:float=sqrt(float(node.vector[0])**2+float(node.vector[1])**2+float(node.vector[2])**2)
		var action:String=Catalog.t("脉冲 %.3f m/s")%value if node.duration_s==0. else Catalog.t("推力 %.1f N × %.2f s")%[value,node.duration_s]
		lines.append(Catalog.t("%s   T+%.6f 天   %s")%[node.id,(review.effective_s+node.at_s)/DAY,action])
	if review.get("limited_baseline",false):
		lines.append(Catalog.t("长航程仅显示点火前的无机动对照线。"))
	for station in review.encounters:
		lines.append(Catalog.t("%s    T + %.3f 天\n%.2f km   /   %.2f m/s")%[Catalog.t(Names.NAMES.get(station.id,station.id)),float(station.time_s)/86400.,
				float(station.altitude_m)/1000.,float(station.speed_m_s)])
		if station.turn_rad>0.:
			lines.append(Catalog.t("近飞区间转角  %.2f°")%rad_to_deg(float(station.turn_rad)))
			lines.append(Catalog.t("初估渐近转角 %.2f° / 上限 %.2f°\n入出余速差 %+.2f m/s")%[
					rad_to_deg(station.required_turn_rad),rad_to_deg(station.max_turn_rad),station.vinf_mismatch_m_s])
	return "\n".join(lines)
