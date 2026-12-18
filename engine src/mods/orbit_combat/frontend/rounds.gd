extends RefCounted
## A tactical inspection is independent of the firing ships and pilot.
## The member ID, not its temporary shared packet, owns the selection.
const U=preload("res://mods/orbit_game/frontend/addons/orbit_combat/style.gd")
var game
var id:=""
var revision:=0
var trajectory:Dictionary={}
var picker:OptionButton
var details:Label
var focus:Button
var predict:Button
var intercept:Button
var guard:Button
var contact:CheckBox
var span:LineEdit
var last_ids:Array=[]
var actions:HBoxContainer
var guard_row:HBoxContainer
var clear_button:Button


func setup(panel,box:VBoxContainer) -> void:
	game=panel
	var row:=U.row(box)
	U.line(row,"在途导弹",U.INK,14)
	picker=U.choice(row,{},select)
	U.button(row,"来袭",incoming,true,"优先选中以当前舰为目标的最近敌弹。")
	actions=U.row(box)
	focus=U.button(actions,"聚焦 F",focus_selected)
	span=U.entry(actions,"30",44.)
	span.tooltip_text="预报秒数，最多 120 秒"
	span.text_changed.connect(func(_value): invalidate())
	U.line(actions,"秒")
	predict=U.button(actions,"预测弹道",forecast,true)
	clear_button=U.button(actions,"取消选择",clear_selection)
	details=U.line(box,"",U.GOLD,13,true)
	guard_row=U.row(box)
	intercept=U.button(guard_row,"拦截此弹 ×1",engage,true,"每艘选中的己方舰发射一枚，使用下方的弹舱型号。")
	guard=U.button(guard_row,"开启自动反导",toggle_guard,false,"所选舰用当前弹型抵御向自己飞来的导弹。共用弹舱库存与准备时间。")
	contact=CheckBox.new()
	contact.text="本次仅碰炸"
	contact.focus_mode=Control.FOCUS_NONE
	contact.tooltip_text="手动发射时关闭近炸。自动反导沿用配装中的引信。"
	box.add_child(contact)
	actions.hide()
	details.hide()


func invalidate() -> void:
	revision+=1
	trajectory={}
	if game.mounted:
		game.overlay.refresh()


func clear_selection() -> void:
	if id=="":
		return
	id=""
	invalidate()
	if game.overlay.follow_id!="":
		game.overlay.stop_follow()
	game.overlay.picked=""
	game.bay_status.hide()
	picker.select(0 if picker.item_count else -1)
	actions.hide()
	details.hide()
	intercept.disabled=true
	if game.mounted:
		game.port.round_changed.call()


func select(key:String) -> void:
	if key=="":
		clear_selection()
		return
	if not game.overlay.member_positions.has(key):
		game.note("该枚导弹已离场")
		return
	if key!=id:
		game.overlay.stop_follow()
		id=key
		invalidate()
	game.cmd.page("bay")
	game.overlay.picked=game.overlay.member_positions[key][0].id
	game.show_tracking(game.overlay.picked)
	U.choose(picker,id)
	update_controls()
	game.port.round_changed.call()


func incoming() -> void:
	var own:Array=game.port.pose.call(game.lead)
	if own.size()<3:
		return
	var candidate:=""
	var priority:=false
	var best:=INF
	for key in game.overlay.member_positions:
		var record:Array=game.overlay.member_positions[key]
		var packet:Dictionary=record[0]
		if packet.blue:
			continue
		var aimed:bool=packet.target==game.lead
		var distance:float=(U.delta(packet.row,own)+record[1]).length_squared()
		if (aimed and not priority) or (aimed==priority and distance<best):
			priority=aimed
			best=distance
			candidate=key
	if candidate=="":
		game.note("没有可拦截的敌方导弹")
	else:
		select(candidate)
		if not priority:
			game.note("暂时没有瞄准本舰的来袭弹，已选最近的敌弹 "+candidate)


func focus_selected() -> void:
	if id=="" or not game.overlay.member_positions.has(id):
		return
	var record:Array=game.overlay.member_positions[id]
	game.track=record[0].id
	game.overlay.follow_id=id
	game.overlay.follow(true)
	game.show_tracking(game.track)


func forecast() -> void:
	if id=="" or not game.active or not game.paused or not game.data.live:
		game.note("请暂停并选中一枚在途导弹")
		return
	if not span.text.is_valid_float() or not is_finite(span.text.to_float()) or span.text.to_float()<.01 or span.text.to_float()>120.:
		game.note("预测时长需在 0.01 至 120 秒之间")
		return
	if game.busy:
		return
	invalidate()
	game.port.show_paths.call()
	game.query("predict_missile",{"missile":id,"version":game.state.version,"horizon_s":span.text.to_float()})
	update_controls()


func accept(result:Dictionary) -> void:
	if result.missile!=id or result.sortie!=game.state.sortie or result.version!=game.state.version:
		return
	trajectory=result
	game.cmd.page("bay")
	var height:=100.
	for point in result.path:
		height=maxf(height,2.6*U.vector(point).length())
	if result.has("shell"):
		height=maxf(height,2.6*(U.vector(result.shell.center_m).length()+result.shell.radius_m))
	game.track=game.overlay.member_positions[id][0].id
	game.overlay.follow_id=id
	game.overlay.follow(true,height)
	update_controls()
	game.overlay.refresh()


func engage() -> void:
	if id=="" or not game.cmd._ready_ship() or not game.overlay.member_positions.has(id):
		return
	var item:Array=game.overlay.member_positions[id]
	if item[0].blue:
		game.note("只能拦截敌方导弹")
		return
	game.order("intercept",{"missile":id,"craft":U.value(game.cmd.cargo),"count":1,"contact_only":contact.button_pressed})


func toggle_guard() -> void:
	if not game.cmd._ready_ship():
		return
	var armed:bool=game.fleet[game.lead].guard!=""
	game.order("guard",{"craft":"" if armed else U.value(game.cmd.cargo)})


func update_controls() -> void:
	var item:Array=game.overlay.member_positions.get(id,[])
	actions.visible=not item.is_empty()
	details.visible=not item.is_empty()
	var ready:bool=game.cmd._ready_ship()
	var available:=false
	var armed:=false
	var is_missile:=false
	if game.fleet.has(game.lead):
		var hull:Dictionary=game.fleet[game.lead]
		armed=hull.guard!=""
		for payload in hull.cargo:
			if payload.id==U.value(game.cmd.cargo) and not payload.drone:
				is_missile=true
				available=payload.count>0 and hull.queued==0 and hull.tubes_s<=0.
				break
		guard_row.visible=not hull.drone and (armed or is_missile)
		contact.visible=is_missile
	guard.text="关闭自动反导" if armed else "开启自动反导"
	guard.disabled=not ready or not (armed or is_missile)
	intercept.disabled=not ready or not available or item.is_empty() or item[0].blue
	predict.disabled=not game.paused or not game.data.live or game.busy
	if item.is_empty():
		return
	var p:Dictionary=item[0]
	var m:Dictionary=item[2]
	var desc:="反导" if p.interceptor else "对舰"
	details.text="%s   ·   %s %s → %s   ·   %.1f HP\n%s"%[
		id,"我方" if p.blue else "敌方",desc,p.target,m.hp,
		"近炸 %.1f m   ·   %d 片 × %.2f HP"%[p.fuse_m,p.fragments,p.fragment_damage_hp] if p.fuse_m>0. else "仅碰炸"]
	if not trajectory.is_empty():
		var reason:String={"pass":"越过目标","horizon":"预报终点","budget":"已截短","fuse":"预计触发近炸"}.get(trajectory.reason,"")
		details.text+="\n%s  +%.2f s    最近 %s\n预报末端余油 %.2f kg    ·    主星随动"%[
			reason,trajectory.flight_s,U.distance(trajectory.closest_m),trajectory.fuel_kg]
		if trajectory.has("shell"):
			var shell:Dictionary=trajectory.shell
			details.text+=("\n炸后 %.2f ms 抵达   ·   期望 %.2f 片\n预计损伤 %.2f HP   ·   未计遮挡"%[
				shell.delay_s*1000.,shell.expected,shell.damage_hp]) if shell.delay_s>=0. else "\n预报范围内球壳未扫中目标"


func refresh() -> void:
	var members:Dictionary=game.overlay.member_positions
	if id!="" and not members.has(id):
		clear_selection()
		game.note("所选导弹已离场，已释放跟踪")
	if not trajectory.is_empty() and (trajectory.version!=game.state.version or trajectory.sortie!=game.state.sortie):
		invalidate()
	if not picker.get_popup().visible and (members.keys()!=last_ids or picker.item_count==0):
		last_ids=members.keys()
		var items:={"":"选择弹号或点击星图"}
		for side in [false,true]:
			for key in members:
				var p:Dictionary=members[key][0]
				if p.blue==side:
					items[key]=("我方 " if p.blue else "敌方 ")+key+"   "+p.owner+" → "+p.target
		U.reset_options(picker,items,id)
	if id!="":
		game.overlay.picked=members[id][0].id
	update_controls()
