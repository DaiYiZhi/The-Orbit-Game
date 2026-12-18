extends ConfirmationDialog
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## A frozen set of reviewed flights. Only the explicit button authorizes
## the successful IDs, in the order returned by the backend.
var game
var summary:=Label.new()
var table:=Tree.new()
var detail:=RichTextLabel.new()
var flights:Array=[]
var approved:Array=[]
var search_id:=""
var token:=""
var basis:={}
var expires:=0
var request:=""
var target:=""
var selected:=""


func setup(owner_mod) -> void:
	game=owner_mod
	title="编队远航 · 确认执行范围"
	cancel_button_text="返回修改"
	dialog_hide_on_ok=false
	var layout:=VBoxContainer.new()
	layout.add_theme_constant_override("separation",10)
	add_child(layout)
	summary.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	layout.add_child(summary)
	table.columns=7
	table.hide_root=true
	table.column_titles_visible=true
	table.select_mode=Tree.SELECT_ROW
	table.size_flags_vertical=Control.SIZE_EXPAND_FILL
	var titles:=["航天器","复核","出发 T+天","抵达 T+天","Δv m/s","用油 kg","余油 kg"]
	for i in titles.size():
		table.set_column_title(i,titles[i])
		table.set_column_expand_ratio(i,8 if i==1 else 14)
	layout.add_child(table)
	table.item_selected.connect(_inspect)
	detail.custom_minimum_size.y=113
	detail.selection_enabled=true
	layout.add_child(detail)
	confirmed.connect(_approve)
	canceled.connect(reset)


func reset() -> void:
	hide()
	token=""
	search_id=""
	request=""
	selected=""
	flights=[]
	approved=[]
	basis={}
	table.clear()


func present(job:String,data:Dictionary) -> void:
	reset()
	search_id=job
	token=data.token
	basis=game._stamp()
	expires=Time.get_ticks_msec()+119000
	flights=data.flights
	target=data.target
	var root:=table.create_item()
	var total:=0.
	for i in flights.size():
		var flight:Dictionary=flights[i]
		var row:=table.create_item(root)
		row.set_metadata(0,i)
		row.set_text(0,flight.body_id)
		if flight.has("reason"):
			row.set_text(1,Catalog.t("跳过"))
			row.set_custom_color(1,Color("#ffae73"))
			for j in table.columns:
				row.set_tooltip_text(j,Catalog.reason(flight.reason))
			continue
		approved.append(flight.body_id)
		total+=float(flight.fuel_kg)
		row.set_text(1,Catalog.t("可行"))
		row.set_custom_color(1,Color("#62e8d9"))
		row.set_text(2,"%.6f"%(flight.departure_s/86400.))
		row.set_text(3,"%.6f"%(flight.arrival_s/86400.))
		for j in 3:
			row.set_text(j+4,"%.2f"%[flight.delta_v_m_s,flight.fuel_kg,flight.remaining_kg][j])
	var contacts:String={"all":Catalog.t("已检查整队与其他物体的接触"),"surfaces":Catalog.t("仅检查天体接触，未检查船间碰撞"),"off":Catalog.t("规划未检查碰撞")}[data.contact_mode]
	summary.text=Catalog.t("%s  ·  %.2f km  ·  %s     可行 %d / %d 艘，跳过 %d 艘，合计用油 %.2f kg\n%s。选中一行查看节点或失败原因。确认后保持暂停。")%[
		game.ui.model.label(target),data.altitude_m/1000.,"捕获" if data.capture else "飞掠",
		approved.size(),flights.size(),flights.size()-approved.size(),total,contacts]
	ok_button_text=Catalog.t("没有可执行航线") if approved.is_empty() else Catalog.t("仅确认 %d 艘可行飞船")%approved.size()
	get_ok_button().disabled=approved.is_empty() or token==""
	popup_centered_clamped(Vector2i(895,505))
	get_cancel_button().grab_focus()
	if root.get_first_child():
		root.get_first_child().select(0)


func _inspect() -> void:
	if not table.get_selected():
		return
	var row:Dictionary=flights[table.get_selected().get_metadata(0)]
	selected=row.body_id
	if row.has("reason"):
		detail.text=Catalog.t("%s   ·   已跳过\n%s")%[selected,Catalog.reason(row.reason)]
		return
	detail.text=Catalog.t("%s   ·   正在读取机动节点…")%selected
	request=game.api.send("app.query",{"verb":"formation.detail","args":{"search_id":search_id,"body_id":selected}})


func receive(packet:Dictionary) -> void:
	request=""
	if not packet.ok:
		detail.text="复核已失效，请重新规划。"
		get_ok_button().disabled=true
		return
	var data:Dictionary=packet.result
	if data.body_id!=selected:
		return
	var route:=PackedStringArray()
	for id in data.via:
		route.append(game.ui.model.label(id))
	var lines:=PackedStringArray(["%s    %s"%[selected," → ".join(route)]])
	for node in data.nodes:
		var value:float=Vector3(node.vector[0],node.vector[1],node.vector[2]).length()
		var action:=Catalog.t("脉冲 %.3f m/s")%value if node.duration_s==0. else Catalog.t("推力 %.2f N × %.3f s")%[value,node.duration_s]
		lines.append("%s   T+%.3f s   %s"%[node.id,node.at_s,action])
	detail.text="\n".join(lines)
	detail.scroll_to_line(0)


func _process(_delta:float) -> void:
	if visible and game._pending=="" and (Time.get_ticks_msec()>=expires or not game.api.paused or game._stamp()!=basis):
		reset()
		game.problem(Catalog.t("编队复核已过期或实况已改变，请重新预览。"))


func _approve() -> void:
	if get_ok_button().disabled or not game._pending.is_empty():
		return
	if token=="" or not game.api.paused or game._stamp()!=basis or Time.get_ticks_msec()>=expires:
		reset()
		game.problem(Catalog.t("请重新复核编队。"))
		return
	var key:String=game._send("formation.commit",{"search_id":search_id,"token":token,"confirmed":true,"approved":approved})
	if key!="":
		get_ok_button().disabled=true
		hide()


func committed(result:Dictionary) -> void:
	var last:=0.
	for flight in flights:
		if flight.has("reason"):
			continue
		game._arrivals[flight.body_id]={"end_s":flight.arrival_s,"target":target}
		game.ui.model.plan_ends[flight.body_id]=flight.arrival_s
		last=maxf(last,flight.arrival_s)
	game._select_arrival()
	if game.ui.comparison.ids.is_empty():
		game.ui.comparison.pin()
	var count:int=result.approved.size()
	var skipped:=flights.size()-count
	reset()
	game.invalidate()
	game.inform(Catalog.t("已安排 %d 艘，跳过 %d 艘。最晚抵达 T+%.5f 天。")%[count,skipped,last/86400.])
