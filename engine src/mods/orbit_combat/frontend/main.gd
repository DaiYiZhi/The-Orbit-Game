extends VBoxContainer
## Flight add-on v1. Keep all combat state tied to this one mounted level.
const U=preload("res://mods/orbit_game/frontend/addons/orbit_combat/style.gd")
const Tools=preload("res://mods/orbit_game/frontend/addons/orbit_combat/commands.gd")
const Art=preload("res://mods/orbit_game/frontend/addons/orbit_combat/map.gd")
const Outfit=preload("res://mods/orbit_game/frontend/addons/orbit_combat/outfit.gd")
const Rounds=preload("res://mods/orbit_game/frontend/addons/orbit_combat/rounds.gd")
const EVENTS:={"engage":"演习开始","burst":"发射弹幕","launch":"导弹出舱","expand":"末段分离",
	"pd":"激光拦截","cloud":"弹云穿越","wide":"弹群偏离","laser":"激光击毁","impact":"导弹直击",
	"kill":"战损","collision":"Jolt 接触","surface":"天体阻挡","miss":"导弹错失","drone":"无人机出舱",
	"end":"演习结束","detonate":"导弹爆炸","cancel":"取消齐射",
	"burst_fuze":"近炸","fragments":"破片命中","intercept_launch":"反导出舱","intercept":"导弹拦截",
	"screened":"弹幕被遮挡","neutral":"中立舰受损","friendly":"友军误伤"}
var port: Dictionary
var data: Dictionary={}
var state: Dictionary={}
var catalog: Dictionary={}
var fleet: Dictionary={}
var markers: Dictionary={}
var collateral: Dictionary={}
var selection: Array=[]
var lead:=""
var target:=""
var paused:=false
var pending: Dictionary={}
var shot: Dictionary={}
var trial: Dictionary={}
var history: Array=[]
var last_sequence:=0
var changed:=0
var registered_targets: Dictionary={}
var slots: Dictionary={}
var rows_read:=0
var rows_available:=0
var custom: Dictionary={}
var needs_status:=false
var needs_catalog:=false
var busy:=false
var mounted:=false
var active:=false
var first:=true
var choices: Dictionary={}
var overrides: Dictionary={}
var assignments: Dictionary={}
var overlay=Art.new()
var cmd=Tools.new()
var rounds=Rounds.new()
var editor=Outfit.new()
var intro: VBoxContainer
var combat: VBoxContainer
var controls: VBoxContainer
var title_line: Label
var target_line: Label
var instructions: Label
var total: Label
var label_log: Label
var bay_status: Label
var status: Label
var warning: Label
var marker_button: CheckBox
var red_fire: CheckBox
var assist: CheckBox
var alert: CheckBox
var start_button: Button
var end_button: Button
var all: OptionButton
var blue: OptionButton
var red: OptionButton
var change_single: Button
var focus_button: Button
var nearest_pair: Button
var report:=AcceptDialog.new()
var report_text:=RichTextLabel.new()
var decision:=ConfirmationDialog.new()
var last_error:=""
var last_read:=0
var track:=""
var last_stamp: Array=[]


func mount(service: Dictionary, drawing: Control) -> void:
	port=service
	mounted=true
	add_theme_constant_override("separation",7)
	overlay.setup(self,drawing)
	title_line=U.line(self,"",U.BLUE,15,true)
	target_line=U.line(self,"",U.INK,14,true)
	var choose:=U.row(self)
	U.stretch(U.button(choose,"最近敌舰",find_target))
	U.stretch(U.button(choose,"双方取景",frame))
	U.stretch(U.button(choose,"名册",open.bind("roster")))
	intro=U.column(self,8)
	instructions=U.line(intro,"",U.DIM,13,true)
	nearest_pair=U.button(intro,"选取全场最近的一对",func(): query("nearby"),false,"在现有轨道上查找间距最小的两艘船，选中一艘并将另一艘设为战斗目标。保留驾驶权。")
	all=U.choice(intro,{"selection":"当前选舰对抗","world":"全场分为两队"},_range)
	var teams:=U.row(intro)
	U.stretch(U.button(teams,"选中归我方",assign.bind(true)))
	U.stretch(U.button(teams,"选中归敌方",assign.bind(false)))
	U.button(teams,"清空",clear_teams,false,"清空分队标记，保留已编辑的配装")
	U.rule(intro)
	U.line(intro,"战斗配装",U.INK,15)
	var row:=U.row(intro)
	U.line(row,"我方",U.BLUE)
	blue=U.choice(row,{},func(key): _preset("blue",key))
	U.button(row,"编辑",configure.bind("blue"))
	row=U.row(intro)
	U.line(row,"敌方",U.RED)
	red=U.choice(row,{},func(key): _preset("red",key))
	U.button(row,"编辑",configure.bind("red"))
	change_single=U.button(intro,"单舰配装",single)
	red_fire=CheckBox.new()
	red_fire.text="敌方自主交战"
	red_fire.button_pressed=true
	intro.add_child(red_fire)
	assist=CheckBox.new()
	assist.text="我方自动发射导弹"
	assist.tooltip_text="火控有可行交点时，以每舰每批至多 4 枚释放。关闭后仍可手动齐射。"
	intro.add_child(assist)
	start_button=U.button(intro,"开始演习",start,true)
	combat=U.column(self)
	total=U.line(combat,"",U.BLUE,14,true)
	focus_button=U.button(combat,"所选舰船集火当前目标",func(): order("target",{},true),true)
	controls=U.column(combat)
	cmd.setup(self,controls)
	U.rule(combat)
	label_log=U.line(combat,"",U.DIM,13,true)
	row=U.row(combat)
	U.stretch(U.button(row,"战报",summary))
	U.stretch(U.button(row,"本局事件",open.bind("events")))
	end_button=U.button(row,"结束演习",func(): decision.popup_centered())
	combat.hide()
	add_child(decision)
	decision.title="结束演习"
	decision.dialog_text="清除演习武器、在途弹群与战损。已有飞船、无人机、机动和耗油保留，继续当前飞行。"
	decision.confirmed.connect(func(): send("end"))
	row=U.row(self)
	alert=CheckBox.new()
	alert.text="警报暂停"
	alert.focus_mode=Control.FOCUS_NONE
	alert.button_pressed=true
	alert.toggled.connect(func(on):
		if active:
			send("order",{"kind":"pause_rule","enabled":on}))
	row.add_child(alert)
	marker_button=CheckBox.new()
	marker_button.text="射界"
	marker_button.focus_mode=Control.FOCUS_NONE
	marker_button.toggled.connect(func(_v): overlay.refresh())
	row.add_child(marker_button)
	U.button(row,"说明",help)
	warning=U.line(self,"",U.GOLD,13,true)
	status=U.line(self,"",U.DIM,13,true)
	add_child(report)
	report.ok_button_text="返回飞行"
	report_text.custom_minimum_size=Vector2(720,420)
	report_text.selection_enabled=true
	report.add_child(report_text)
	add_child(editor)
	editor.setup(self)
	visibility_changed.connect(_visibility)
	_visibility()


func unmount() -> void:
	mounted=false
	pending.clear()
	overlay.detach()
	editor.hide()
	report.hide()
	decision.hide()
	port.clear()


func _visibility() -> void:
	if not mounted:
		return
	if is_visible_in_tree():
		needs_catalog=catalog.is_empty()
		needs_status=true
	elif editor.visible:
		editor.close()
	overlay.refresh()


func marker(id: String) -> Dictionary:
	return markers.get(id,collateral.get(id,{}))


func engaged() -> bool:
	return active or busy or needs_status


func running() -> bool:
	return active and state.result==""


func selected_round() -> String:
	return rounds.id


func pick_round(pixel:Vector2,focus:bool) -> bool:
	var key:String=overlay.round_at(pixel)
	if key=="":
		return false
	rounds.select(key)
	if focus:
		focus_round()
	return true


func clear_round() -> void:
	rounds.clear_selection()


func focus_round() -> void:
	rounds.focus_selected()


func predict_round() -> void:
	rounds.forecast()


func context(frame_data: Dictionary) -> void:
	if not mounted:
		return
	var changed_selection: bool=data.get("revision",-1)!=frame_data.revision
	data=frame_data
	paused=data.paused
	if not rounds.trajectory.is_empty() and (not paused or rounds.trajectory.time_s!=data.time):
		rounds.invalidate()
	var stamp:=[data.revision,data.pilot,data.target,data.selected,data.paused,data.live,data.seeking,data.orbit_only]
	if stamp!=last_stamp:
		last_stamp=stamp
		if active:
			rounds.update_controls()
		if active and changed_selection:
			invalidate()
		if changed_selection and active and markers.has(data.selected) and not markers[data.selected].blue and markers[data.selected].hp>0.:
			target=data.selected
		_sync_selection()
		if active:
			if cmd.key!=lead:
				cmd.refresh()
			needs_status=true
	if not shot.is_empty() and shot.get("time_s",-1.)!=data.time:
		invalidate()
	if not trial.is_empty() and (not paused or not data.live or trial.time!=data.time or trial.ids!=selection):
		invalidate()
	if is_visible_in_tree():
		_metrics()


func _sync_selection() -> void:
	var old:=[lead,target]
	selection=[]
	for id in data.selection:
		if (not active and assignments.get(id,true)) or (markers.has(id) and markers[id].blue and markers[id].hp>0.):
			selection.append(id)
	if selection.is_empty() and not active:
		for id in assignments:
			if assignments[id]:
				selection.append(id)
	if selection.is_empty() and data.pilot!="" and ((not active and assignments.get(data.pilot,true)) or (markers.has(data.pilot) and markers[data.pilot].blue and markers[data.pilot].hp>0.)):
		selection.append(data.pilot)
	if selection.is_empty() and active:
		for id in markers:
			if markers[id].blue and markers[id].hp>0.:
				selection.append(id)
				break
	lead=selection.front() if not selection.is_empty() else ""
	if (first or (not active and target==lead)) and lead!="":
		first=false
		target=data.target
		if target=="" or target==lead or port.unit.call(target).is_empty():
			target=port.nearest.call(lead,selection)
	if active and (not markers.has(target) or markers[target].blue or markers[target].hp<=0.):
		target=markers.get(lead,{}).get("target","")
	if old!=[lead,target]:
		invalidate()
		needs_status=active
	if not data.is_empty():
		_metrics()


func _metrics() -> void:
	var a: Array=port.pose.call(lead)
	var b: Array=port.pose.call(target)
	var incoming: String=""
	if a.size()==6 and b.size()==6:
		var d:=U.delta(b,a)
		var v:=U.delta(a,b,3)
		incoming="   ·   "+U.distance(d.length())+"   %+.1f m/s"%v.dot(d.normalized())
	var hp: String=""
	if markers.has(lead):
		hp="    %.0f / %.0f HP"%[markers[lead].hp,markers[lead].max_hp]
	title_line.text=(lead if lead!="" else "请选择飞船")+"   × %d"%selection.size()+hp
	target_line.text="目标   "+(target if target!="" else "未指定")+incoming
	var ready: bool=paused and data.live and not data.seeking and not busy
	if not active:
		var count:=0
		for side in assignments.values():
			if side:
				count+=1
		instructions.text="沿用本关 %d 艘飞船。Tab 选舰或编队，右键指定战斗目标。\n已标记   我方 %d    敌方 %d"%[data.count,count,assignments.size()-count]
		if U.value(all)=="world":
			instructions.text+="\n其余飞船按主星分队，各自选择对方舰船。"
		start_button.disabled=not ready or data.orbit_only or lead=="" or target=="" or lead==target or catalog.is_empty() or assignments.get(target,false)
		nearest_pair.disabled=not ready or not assignments.is_empty()
		start_button.text="全场对抗   ·   %d 艘"%data.count if U.value(all)=="world" else "在当前轨道开始演习"
		change_single.disabled=data.selected=="" or port.unit.call(data.selected).is_empty()
		change_single.text="单舰配装   ·   "+str(data.selected)+("   ✓" if overrides.has(data.selected) else "")
	else:
		end_button.disabled=not ready
		focus_button.disabled=busy or not data.live or target=="" or lead=="" or state.result!=""
		controls.visible=cmd.key==lead and fleet.has(lead) and state.result=="" and data.live
		cmd.timing()
	warning.text="预测回看中，返回当前时刻后可下令" if not data.live else "请关闭「仅轨道」后再演习" if data.orbit_only else "请先暂停" if not paused and not active else ""
	warning.visible=not warning.text.is_empty()
	status.visible=not status.text.is_empty()


func open(key: String) -> void:
	port.panel.call(key)


func note(text: String, error:=false) -> void:
	status.text=text
	status.visible=not text.is_empty()
	status.add_theme_color_override("font_color",U.RED if error else U.DIM)
	if error:
		last_error=text
		if editor.visible:
			editor.note(text,true)
	if error or not is_visible_in_tree():
		port.notify.call(text)


func assign(blue_side: bool) -> void:
	if data.selection.is_empty():
		note("请先在原名册或星图中选择舰船")
		return
	for id in data.selection:
		assignments[id]=blue_side
	if not blue_side and not data.selection.is_empty():
		target=data.selection.front()
	if blue_side and assignments.get(target,false):
		target=port.nearest.call(lead,assignments.keys())
	_sync_selection()


func clear_teams() -> void:
	assignments.clear()
	_sync_selection()


func _range(_id: String) -> void:
	_metrics()


func _preset(key: String,id: String) -> void:
	if id=="@custom" and custom.has(key):
		choices[key]=custom[key]
		return
	for d in catalog.classes:
		if d.id==id:
			choices[key]=d
			break


func configure(key: String) -> void:
	if choices.has(key):
		editor.open(key,choices[key])


func single() -> void:
	var id: String=data.selected
	if id!="" and choices.has("blue"):
		editor.open(id,overrides.get(id,choices["red" if id==target or not assignments.get(id,true) else "blue"]))


func assign_design(slot: String,design: Dictionary) -> void:
	if slot in ["blue","red"]:
		choices[slot]=design
		custom[slot]=design
		var picker:=blue if slot=="blue" else red
		var options: Dictionary={}
		for d in catalog.classes:
			options[d.id]=d.name
		options["@custom"]=design.name+" · 已改"
		U.reset_options(picker,options,"@custom")
	else:
		overrides[slot]=design
	note("已应用配装   ·   "+design.name)
	_metrics()


func start() -> void:
	if start_button.disabled:
		return
	var teams: Dictionary=assignments.duplicate()
	for id in selection:
		if id!=target:
			teams[id]=true
	teams[lead]=true
	teams[target]=false
	var roster: Dictionary={}
	for id in overrides:
		roster[id]={"design":overrides[id]}
	send("start",{"protocol":2,"blue":{"design":choices.blue},"red":{"design":choices.red},
		"lead":lead,"target":target,"teams":teams,"roster":roster,"all":U.value(all)=="world",
		"enemy_active":red_fire.button_pressed,"assist":assist.button_pressed,"auto_pause":alert.button_pressed})


func designate(id: String) -> void:
	if active and (not markers.has(id) or markers[id].blue or markers[id].hp<=0.):
		note("请选择仍在作战的敌舰",true)
		return
	if not active and assignments.has(id) and assignments[id]:
		note("这艘船已标记为我方，请先重新分队。",true)
		return
	if lead==id and not active and data.pilot!=id:
		selection=[data.pilot]
		lead=data.pilot
	if id==lead or id=="":
		note("请选择另一艘飞船作为目标")
		return
	target=id
	selection.erase(id)
	invalidate()
	needs_status=active
	_metrics()


func find_target() -> void:
	if not active:
		designate(port.nearest.call(lead,selection))
		return
	var a: Array=port.pose.call(lead)
	var best:=INF
	var pick:=""
	if a.size()<6:
		return
	for id in markers:
		if markers[id].hp<=0. or markers[id].blue:
			continue
		var b: Array=port.pose.call(id)
		if b.size()<6:
			continue
		var d:=U.delta(b,a).length_squared()
		if d<best:
			best=d
			pick=id
	if pick!="":
		designate(pick)


func frame() -> void:
	overlay.stop_follow()
	if lead!="" and target!="":
		port.frame.call([lead,target])


func invalidate() -> void:
	changed+=1
	shot={}
	trial={}
	cmd.clear_preview()
	overlay.refresh()


func request(verb: String,args: Dictionary={}) -> String:
	if not mounted:
		return ""
	if busy and verb!="status":
		note("请等待上一条指令")
		return ""
	var body:=args.duplicate(true)
	if active:
		body.sortie=state.sortie
	if JSON.stringify(body,"",false,true).to_utf8_buffer().size()>252*1024:
		note("配置超过 252 KiB，请减少单舰配装",true)
		return ""
	var key: String=port.send.call(verb,body)
	if key=="":
		note("请返回实况并等待当前操作完成",true)
		return ""
	pending[key]={"verb":verb,"edit":changed,"editor":editor.edit,"time":data.time,"selection":data.revision,
		"round":rounds.revision,"sortie":state.get("sortie",0),"kind":body.get("kind","")}
	if verb!="status":
		busy=true
		last_error=""
	return key


func send(verb: String,args: Dictionary={}) -> String:
	return request(verb,args)


func query(verb: String,args: Dictionary={}) -> String:
	return request(verb,args)


func order(kind: String,args: Dictionary={},use_target:=false) -> String:
	var values:={"kind":kind,"ships":selection.duplicate()}
	values.merge(args,true)
	if use_target:
		values.target=target
	return send("order",values)


func owns(id: String) -> bool:
	return pending.has(id)


func operation(id: String) -> String:
	return pending[id].verb


func receive(packet: Dictionary) -> void:
	var key: String=packet.request_id
	var req: Dictionary=pending[key]
	pending.erase(key)
	var verb: String=req.verb
	if verb!="status":
		busy=false
	if verb=="configure" and editor.edit!=req.editor:
		return
	if verb=="predict_missile":
		rounds.update_controls()
		if not active or req.round!=rounds.revision or req.sortie!=state.sortie or req.time!=data.time or not data.live or not paused:
			return
	if verb in ["preview","solve","nearby"] and (req.edit!=changed or req.time!=data.time or req.selection!=data.revision or not data.live or not paused):
		_metrics()
		return
	if not packet.ok:
		note(str(packet.get("error","战斗操作失败")),true)
		return
	var r: Dictionary=packet.result
	match verb:
		"catalog":
			if r.get("protocol")!=2:
				note("战斗配装版本不匹配",true)
				return
			catalog=r
			var options: Dictionary={}
			for c in r.classes:
				options[c.id]=c.name
			for box in [blue,red]:
				U.reset_options(box,options)
			choices={"blue":r.classes.front(),"red":r.classes.front()}
		"configure":
			editor.validated(r)
		"nearby":
			port.choose_pair.call(r.lead,r.target)
			designate(r.target)
			note("已选中 "+r.lead+"，最近对手 "+r.target+" 相距 "+U.distance(r.distance_m))
		"start":
			needs_status=true
			note("演习开始   ·   %d 艘   ·   沿用飞行时间栏"%r.participants)
		"predict_missile":
			rounds.accept(r)
		"status":
			ingest(r)
		"end":
			invalidate()
			ingest({"active":false})
			note("演习已结束，保留本局飞行状态")
		"order","deploy":
			if req.kind in ["missiles","intercept"]:
				rounds.contact.button_pressed=false
			needs_status=true
			invalidate()
			note("指令已接收" if verb=="order" else "已释放 %d 架无人机，Tab 名册可选"%r.deployed)
		"solve":
			shot=r
			shot.time_s=req.time
			cmd.solution(r)
			overlay.refresh()
		"preview":
			trial=r
			trial.time=data.time
			trial.ids=selection.duplicate()
			cmd.review(r)
			overlay.refresh()
		"confirm":
			invalidate()
			note("编队机动已确认，可从「机动路线」查看")
	_metrics()


func _resync() -> void:
	slots.clear()
	registered_targets.clear()
	needs_status=true


func ingest(r: Dictionary) -> void:
	var delta: bool=r.get("rows_since",0)>0
	if r.active:
		if delta and (not active or r.sortie!=state.sortie or r.rows_since!=state.version or r.participants!=slots.size()):
			_resync()
			return
		rows_read+=r.rows.size()
		rows_available+=int(r.participants)
		for row in r.rows+r.collateral:
			if not registered_targets.has(row[0]):
				registered_targets[row[0]]=port.unit.call(row[0]).get("generation",-1)
			if registered_targets[row[0]]!=row[1]:
				_resync()
				note("战斗数据与当前名册代际不匹配",true)
				return
		if delta:
			for row in r.rows:
				if not slots.has(row[0]):
					_resync()
					return
		elif r.participants!=r.rows.size():
			_resync()
			return
	var prior:=state
	active=r.active
	state=r
	intro.visible=not active
	combat.visible=active
	if not active:
		rounds.clear_selection()
		rounds.last_ids=[]
		rounds.picker.clear()
		rounds.contact.button_pressed=false
		markers.clear()
		slots.clear()
		registered_targets.clear()
		collateral.clear()
		port.roster_refresh.call()
		fleet.clear()
		cmd.key=""
		track=""
		history.clear()
		last_sequence=0
		overlay.clear()
		first=true
		assignments.clear()
		_sync_selection()
		return
	# Keep complete rows for the inspector. Only the changed markers
	# need rebuilding, even when several weapon ticks arrived together.
	var dirty: bool=not delta or collateral.size()!=r.collateral.size()
	if not delta:
		markers.clear()
		slots.clear()
	for row in state.rows:
		if delta:
			prior.rows[slots[row[0]]]=row
			dirty=dirty or row[3]!=markers[row[0]].hp
		else:
			slots[row[0]]=slots.size()
		var tint:=U.BLUE if row[2] else U.RED
		var value: float=row[3]*100./row[4]
		markers[row[0]]={"generation":row[1],"blue":row[2],"hp":row[3],"max_hp":row[4],"integrity":value,
			"color":tint,"target":row[5],"power":row[6],"beam":row[7]}
	if delta:
		state.rows=prior.rows
	collateral.clear()
	for row in r.collateral:
		collateral[row[0]]={"generation":row[1],"hp":row[2],"max_hp":row[3],"integrity":row[2]*100./row[3],"color":U.GOLD}
	if dirty or not collateral.is_empty():
		port.roster_refresh.call()
	fleet.clear()
	for v in state.ships:
		fleet[v.id]=v
	_sync_selection()
	if not fleet.has(lead) and lead!="":
		needs_status=true
	total.text="我方 %d   /   敌方 %d    导弹 %d    在途 %d 批"%[state.blue,state.red,state.missiles_in_flight,state.packets.size()]
	if state.result!="":
		total.text=state.reason+"   ·   可继续飞行"
	alert.set_pressed_no_signal(state.auto_pause)
	for e in state.events:
		if int(e.seq)<=last_sequence:
			continue
		last_sequence=int(e.seq)
		if e.kind in ["order","burst"]:
			continue
		var text: String=EVENTS.get(e.kind,e.kind)
		var entry: String=e.source+"  "+e.target
		match e.kind:
			"cloud": entry+="   %.2f 发   %.1f HP"%[e.detail,e.amount]
			"fragments": entry+="   %.2f 片   %.1f HP"%[e.detail,e.amount]
			"burst_fuze": entry+="   %.1f m   ×%d"%[e.detail,e.amount]
			"screened": entry+="   穿过 %.2f 发   遮挡 %.2f 发"%[e.amount,e.detail]
			"impact","laser","neutral","friendly": entry+="   %.1f HP"%e.amount
			"launch","drone","expand","intercept_launch": entry+="   ×%d"%e.amount
			"wide": entry+="   偏离 "+U.distance(e.amount)
		var stamp: String="%.5f"%e.time_s if e.kind in ["burst_fuze","fragments","intercept"] else "%.2f"%e.time_s
		history.push_front("%s    %s    %s"%[stamp,text,entry])
		if history.size()>96:
			history.pop_back()
		if e.kind in ["kill","impact","end","expand","launch","pd","drone","neutral","friendly","burst_fuze","intercept","intercept_launch"]:
			port.event.call(e.time_s,text,entry)
	label_log.text="\n".join(history.slice(0,3))
	overlay.update(state)
	cmd.refresh()
	rounds.refresh()
	show_tracking(overlay.picked)


func summary() -> void:
	if not active:
		return
	var s: Dictionary=state.stats
	report.title="演习战报   ·   "+U.clock(state.t)
	var lines:=PackedStringArray()
	lines.append("%s    ·    %d 艘参战    ·    火控轮询 %d 艘次"%[total.text,state.rows.size(),state.evaluations])
	lines.append("双方共计   弹幕 %d 发    期望命中 %.2f 发    导弹 %d / 直击 %d    拦截 %d    损伤 %.1f HP"%[
		s.rounds,s.expected,s.launched,s.hits,s.pd,s.damage])
	lines.append("天体阻挡 %d 次    ·    每个弹云或每枚导弹计一次"%s.blocked)
	lines.append("误伤合计    友军 %.2f HP    中立舰 %.2f HP"%[s.friendly_hp,s.neutral_hp])
	lines.append("近炸 %d 次    破片 %d / 期望命中 %.2f    反导发射 %d / 击落 %d"%[
		s.bursts,s.fragments,s.fragment_hits,s.interceptors,s.missile_kills])
	for id in collateral:
		lines.append("中立    %s    HP %.1f / %.1f"%[id,collateral[id].hp,collateral[id].max_hp])
	for v in fleet.values():
		var t: Dictionary=v.stats
		lines.append("%s  %s    HP %.1f    输出 %.1f    导弹 %d / 命中 %d    拦截 %d"%[v.id,v.class_name,v.hp,t.damage,t.launched,t.hits,t.pd])
	lines.append("\n近期记录")
	report_text.text="\n".join(lines)+"\n"+"\n".join(history)
	report_text.scroll_to_line(0)
	report.popup_centered_clamped()


func help() -> void:
	report.title="战斗扩展"
	report_text.text="""在当前飞行中暂停，按 5 打开战斗指挥。
Tab 选择参战舰船，也可以调回已保存的编队。用「选中归我方」和「选中归敌方」分队，或选择全场对抗。右键舰船可设为战斗目标。没有指定时可选最近舰。
开始演习不会改动已确认的机动。驾驶船仍从天球定向，按 M 改变轨道。时间栏可暂停、变速、步进、预测。回看时隐藏实况战斗标记。
点选导弹后按 F 或双击聚焦，暂停后点击「预测导弹」。弹舱可按弹号选择，点「来袭」优先选威胁本舰的敌弹。选中敌弹后点「拦截此弹」，或开启自动反导。近炸破片也会造成误伤。
射解只看射手和目标。开火后友军和中立舰都会受损。前舰只挡住弹幕中穿过自身投影的部分，后舰仍可能被其余弹丸击中。
手动射向按惯性系方向发射。自动火控按当前观测搜索固定炮速解，目标可以机动。激光每个周期连续衰减至 ¼，越过阈值才扣完整伤害。
在弹舱页选择导弹或无人机。数量按每舰计算，待发导弹下一节拍出舱。无人机出舱后在原名册接管。分离前导弹共用一条航迹，任何部件归零即爆炸。
演习结束或停止后，飞行继续。演习中的失能仅影响战斗控制，已确认轨道和耗油不会回滚。"""
	report.popup_centered_clamped()


func follow(id: String) -> void:
	if overlay.packets.has(id):
		rounds.clear_selection()
		track=id
		overlay.follow(true)
		show_tracking(id)


func show_tracking(id: String) -> void:
	var changed_packet: bool=id!=overlay.picked
	overlay.picked=id
	var p: Dictionary=overlay.packets.get(id,{})
	bay_status.visible=not p.is_empty()
	if p.is_empty():
		bay_status.text=""
	elif p.missile:
		var member: Dictionary=p.members.front()
		# Show one real member, preferring the one closest to losing a part.
		var lowest:=INF
		for m in p.members:
			if m.id==rounds.id:
				member=m
				break
			var health: float=m.hp
			for part in m.parts:
				health=minf(health,part.hp)
			if health<lowest:
				member=m
				lowest=health
		var parts:=PackedStringArray()
		for part in member.parts:
			var name: String={"drive":"发动机","seeker":"导引头","warhead":"战斗部"}.get(part.id,part.id)
			parts.append("%s %.1f"%[name,part.hp])
		var phase: String={"terminal":"末制导","coast":"滑行","search":"搜索交点"}.get(p.phase,"巡航" if p.expanded else "共享航迹")
		bay_status.text="%s    %s ×%d    Δv %.1f m/s\n预计 %s    脱靶估计 %s\n%s    弹体 %.1f HP    燃料 %.2f kg\n%s"%[
			p.id,phase,p.count,p.dv_m_s,U.readout(p.eta_s),U.distance(p.miss_m),
			member.id,member.hp,p.fuel_kg,"   ".join(parts)]
	else:
		if changed_packet and p.footprints>0:
			needs_status=true
		bay_status.text="%s   余量 %.2f / %d 发    飞行 %.2f s\n%d 个受弹投影   ·   已分配 %.2f 发"%[
			p.id,p.count,p.emitted,state.t-p.created_s,p.footprints,p.emitted-p.count]
	cmd.tracking()
	overlay.refresh()


func roster_changed() -> void:
	_resync()
	invalidate()


func snapshot() -> void:
	if not active:
		return
	if not trial.is_empty() and (not paused or trial.time!=data.time):
		invalidate()
	needs_status=true
	if not paused and pending.is_empty() and Time.get_ticks_msec()>=last_read+90:
		_read()


func _read() -> void:
	if not pending.is_empty():
		return
	var ids: Array=[]
	for id in [lead,target,data.pilot,data.selected]+selection:
		if id!="" and not ids.has(id):
			ids.append(id)
		if ids.size()>=12:
			break
	var args:={"detail":ids,"since":last_sequence,"packet":overlay.picked}
	if active and slots.size()>=256:
		args.rows_since=state.version
	if query("status",args)!="":
		last_read=Time.get_ticks_msec()
		needs_status=false


func _process(_dt: float) -> void:
	if not mounted or not (needs_status or needs_catalog) or data.is_empty() or not pending.is_empty() or not port.idle.call():
		return
	if needs_catalog:
		needs_catalog=false
		query("catalog")
	elif needs_status and paused:
		_read()
