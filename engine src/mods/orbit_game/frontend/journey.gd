extends VBoxContainer
## User inputs for the application-side patched-conic search. Results come
## exclusively from the confirmed simulation session.
const Ui = preload("res://styles/widgets.gd")
var game
var destination: OptionButton
var stops: LineEdit
var days: LineEdit
var altitude: LineEdit
var capture: CheckButton
var finite: CheckButton
var auto_via: CheckButton
var optimize: CheckButton
var available := {}


func _toggle(text: String, start := false) -> CheckButton:
	var button := CheckButton.new()
	button.text=text
	button.button_pressed=start
	button.toggled.connect(func(_value): _changed())
	add_child(button)
	return button


func _changed(_value = null) -> void:
	stops.editable=not auto_via.button_pressed
	game.invalidate()


func setup(owner_mod) -> void:
	game=owner_mod
	add_theme_constant_override("separation",6)
	destination=OptionButton.new()
	destination.fit_to_longest_item=false
	destination.clip_text=true
	destination.item_selected.connect(_changed)
	add_child(destination)
	var fields := Ui.fields(self,"飞行天数   /   到达高度 km",[3.5,100],["搜索的参考飞行时间","距离目标天体表面的高度"])
	days=fields[0]
	altitude=fields[1]
	Ui.label(self,"途经天体 ID   /   按顺序用逗号分隔",Ui.MUTED,13)
	stops=Ui.edit(self,"","留空为直达。可按顺序输入最多六个天体 ID")
	stops.placeholder_text="例如 europa, ganymede"
	for control in [days,altitude,stops]:
		control.text_changed.connect(_changed)
	auto_via=_toggle("自动搜索途经天体")
	optimize=_toggle("搜索出发与飞行时间",true)
	capture=_toggle("到达时捕获入轨",true)
	finite=_toggle("按额定推力拟合")
	var files:=Ui.row(self)
	Ui.button(files,"保存航线",save_route)
	Ui.button(files,"读取航线",load_route)
	Ui.label(self,"规划需要空闲控制器。搜索成功后复核轨迹和接触，可能需要数十秒。",Ui.MUTED,13).autowrap_mode=TextServer.AUTOWRAP_WORD_SMART


func populate() -> void:
	available.clear()
	destination.clear()
	var jovian: bool=game.level.get("level")=="jovian"
	var primary := str(game.level.get("primary",""))
	var planetary: bool=game.level.get("level")=="expedition"
	var preferred := "europa" if jovian else ("venus" if planetary else "moon")
	for b in game.api.bodies:
		var id:=str(b.body_id)
		if b.tags.get("dynamic",false) or id==primary or id=="sun" or float(b.m)<=0.:
			continue
		available[id]=true
		destination.add_item(str(b.id) if str(b.id)==id else str(b.id)+" · "+id)
		destination.set_item_metadata(destination.item_count-1,id)
		if id==preferred:
			destination.select(destination.item_count-1)
	days.text="1" if jovian else ("140" if planetary else "3.5")
	altitude.text="200" if jovian else ("300" if planetary else "100")
	stops.text=""
	stops.editable=true
	auto_via.set_pressed_no_signal(false)
	finite.set_pressed_no_signal(false)
	capture.set_pressed_no_signal(not (jovian or planetary))
	optimize.set_pressed_no_signal(true)


func arguments() -> Dictionary:
	var numbers:=Ui.values([days,altitude])
	if destination.selected<0 or numbers.size()!=2 or numbers[0]<=0. or numbers[1]<=0.:
		game.problem("请检查目的地、飞行天数与到达高度。")
		return {}
	var via: Array[String]=[]
	if not auto_via.button_pressed:
		for part in stops.text.replace("，",",").split(",",false):
			var id:=part.strip_edges().to_lower()
			if not available.has(id) or via.size()>=6:
				game.problem("途经天体不可用或超过六站。")
				return {}
			via.append(id)
	return {"target_id":destination.get_item_metadata(destination.selected),"flight_s":numbers[0]*86400.,
		"altitude_m":numbers[1]*1000.,"via":via,"optimize":optimize.button_pressed,
		"capture":capture.button_pressed,"finite":finite.button_pressed,"auto_via":auto_via.button_pressed}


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
	saved.schema="orbit_game.route.v1"
	var file:=FileAccess.open(_path(),FileAccess.WRITE)
	if file==null:
		game.problem("无法写入航线文件。")
		return false
	file.store_string(JSON.stringify(saved,"",true,true))
	file.flush()
	var ok:=file.get_error()==OK
	file.close()
	if ok:
		game.inform("航线设置已保存。仅保存目标和搜索参数。")
	else:
		game.problem("保存航线失败。")
	return ok


func load_route() -> bool:
	var file:=FileAccess.open(_path(),FileAccess.READ)
	if file==null or file.get_length()>16384:
		game.problem("当前任务没有可读航线。")
		return false
	var data=JSON.parse_string(file.get_as_text())
	file.close()
	if not _valid(data):
		game.problem("航线内容与当前任务不匹配。")
		return false
	game.invalidate()
	for i in destination.item_count:
		if destination.get_item_metadata(i)==data.target_id:
			destination.select(i)
	days.text=str(data.flight_s/86400.)
	altitude.text=str(data.altitude_m/1000.)
	stops.text=", ".join(data.via)
	stops.editable=not data.auto_via
	auto_via.set_pressed_no_signal(data.auto_via)
	capture.set_pressed_no_signal(data.capture)
	optimize.set_pressed_no_signal(data.optimize)
	finite.set_pressed_no_signal(data.finite)
	game.inform("已读入航线设置。请重新搜索、复核并确认。")
	return true


func _valid(data) -> bool:
	if not data is Dictionary or data.get("schema")!="orbit_game.route.v1" or data.get("level")!=game.level.level:
		return false
	if not data.get("target_id") is String or not available.has(data.target_id):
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
	var lines:=["搜索候选  %d   /   航程 %.3f 天"%[int(review.candidates),(float(review.end_s)-float(review.nodes[0].at_s)-float(review.effective_s))/86400.]]
	for station in review.encounters:
		lines.append("%s    T + %.3f 天\n%.2f km   /   %.2f m/s"%[str(station.id),float(station.time_s)/86400.,
				float(station.altitude_m)/1000.,float(station.speed_m_s)])
		if station.turn_rad>0.:
			lines.append("近飞转角  %.2f°"%rad_to_deg(float(station.turn_rad)))
	return "\n".join(lines)
