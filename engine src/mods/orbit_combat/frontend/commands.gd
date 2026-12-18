extends RefCounted
const U = preload("res://mods/orbit_game/frontend/addons/orbit_combat/style.gd")
const STATES := {"tracking":"计算中","ready":"就绪","empty":"无弹","hold":"停火","slew":"转向中",
	"arc":"射界外","reload":"装填中","saving":"节弹等待","no_arc":"无可行解","none":"无目标","saturated":"弹群上限"}
const FIRE := {"economy":"节弹","barrage":"持续","single":"待发一轮","bearing":"定向待发","hold":"停火"}
const DEFENSE := {"screen":"共享防空","self":"仅自卫","attack":"攻击优先"}
const TASK := {"screen":"护航","strike":"突击","manual":"手动"}
var game
var pages := {}
var tabs := {}
var key := ""
var status: Label
var weapons: Label
var aim: Label
var gun: OptionButton
var yaw: LineEdit
var pitch: LineEdit
var flight: LineEdit
var cargo: OptionButton
var mission: OptionButton
var quantity: LineEdit
var inventory: Label
var defend: OptionButton
var priority: OptionButton
var track: OptionButton
var track_button: Button
var release: Button
var cancel: Button
var autopilot: HBoxContainer
var drone_mode: OptionButton
var solve_button: Button
var last_tracks := ""
var operation: OptionButton
var spacing: LineEdit
var burn: Array[LineEdit] = []
var seconds: LineEdit
var delay: LineEdit
var budget: Label
var commit: Button
var preview: Button
var revoke: Button
var current_page := "guns"


func setup(g,parent: VBoxContainer) -> void:
	game=g
	var nav:=U.row(parent)
	for pair in [["guns","火控"],["bay","弹舱"],["move","编队"]]:
		var tab:=U.button(nav,pair[1],page.bind(pair[0]))
		U.stretch(tab)
		tab.toggle_mode=true
		tabs[pair[0]]=tab
		pages[pair[0]]=U.column(parent)
	_build_guns(pages.guns)
	_build_bay(pages.bay)
	_build_motion(pages.move)
	page("guns")


func page(which: String) -> void:
	current_page=which
	for id in pages:
		pages[id].visible=id==which
		tabs[id].set_pressed_no_signal(id==which)


func _build_guns(p: VBoxContainer) -> void:
	status=U.line(p,"",U.DIM,14,true)
	var row:=U.row(p)
	U.line(row,"火炮")
	gun=U.choice(row,{},func(_id): game.invalidate())
	solve_button=U.button(row,"Lambert 试射解",solve,true,"仅预测，不发射。全炮时预览第一座。")
	weapons=U.line(p,"",U.INK,14,true)
	var firing:=U.row(p)
	for pair in [["single","打一轮"],["barrage","持续"],["economy","节弹"],["hold","停火"]]:
		U.stretch(U.button(firing,pair[1],fire.bind(pair[0]),pair[0]=="single"))
	aim=U.line(p,"暂停后试算提前量、散布与射界。",U.GOLD,14,true)
	U.line(p,"射解只计算所选对手。开火后可能误伤友舰与中立船，投影重叠时前舰会遮挡弹幕。",U.DIM,13,true)
	U.rule(p)
	U.line(p,"自由射向   /   惯性系",U.INK,15)
	U.line(p,"方位角 °           仰角 °           试算时间 s",U.DIM,13)
	row=U.row(p)
	yaw=U.entry(row,"0")
	pitch=U.entry(row,"0")
	flight=U.entry(row,"30")
	for entry in [yaw,pitch,flight]:
		entry.text_changed.connect(_edited)
	row=U.row(p)
	U.stretch(U.button(row,"填入当前解",copy_aim))
	U.stretch(U.button(row,"查看弹道",bearing.bind(true)))
	U.stretch(U.button(row,"定向开火",bearing.bind(false)))
	U.line(p,"方位角从 +X 转向 +Y，仰角朝 +Z。定向开火固定射向，不跟随目标。",U.DIM,12,true)
	U.rule(p)
	U.button(p,"天球定向   ·   2",game.open.bind("sky"))


func _build_bay(p: VBoxContainer) -> void:
	game.rounds.setup(game,p)
	inventory=U.line(p,"",U.INK,14,true)
	game.bay_status=U.line(p,"",U.GOLD,13,true)
	game.bay_status.hide()
	cargo=U.choice(p,{},_cargo_changed)
	var row:=U.row(p)
	U.line(row,"数量 / 每舰")
	quantity=U.entry(row,"8",46.)
	mission=U.choice(row,{"screen":"护航","strike":"突击"})
	row=U.row(p)
	release=U.button(row,"释放载荷",launch,true)
	U.stretch(release)
	cancel=U.button(row,"取消待发",func(): game.order("cancel"))
	autopilot=U.row(p)
	drone_mode=U.choice(autopilot,TASK)
	U.button(autopilot,"指派无人机",func(): game.order("mission",{"mode":U.value(drone_mode)},true))
	U.line(p,"导弹末段自动分离。无人机可以护航、突击，或手动加入编队。",U.DIM,13,true)
	U.rule(p)
	U.line(p,"激光与点防御",U.INK,15)
	defend=U.choice(p,DEFENSE)
	row=U.row(p)
	U.line(row,"瞄准")
	priority=U.choice(row,{"seeker":"导引头","drive":"发动机","warhead":"战斗部","hull":"弹体","weakest":"最弱部件"})
	U.button(row,"应用",_defense)
	U.line(p,"共享防空会拦截邻舰来袭导弹，空闲时照射敌舰。攻击优先会放弃防空。",U.DIM,13,true)
	U.rule(p)
	U.line(p,"追踪在途弹群",U.INK,15)
	track=U.choice(p,{},func(id):
		game.clear_round()
		game.show_tracking(id))
	row=U.row(p)
	track_button=U.button(row,"跟踪弹群",_track)
	U.stretch(track_button)
	U.stretch(U.button(row,"双方取景",game.frame))


func _build_motion(p: VBoxContainer) -> void:
	U.line(p,"领舰随轨坐标   /   Δv",U.INK,15)
	operation=U.choice(p,{"burn":"同向燃烧","line":"变阵   ·   横队","column":"变阵   ·   纵队","screen":"变阵   ·   梯队","wedge":"变阵   ·   楔队"},_motion_type)
	U.line(p,"径向 R             顺轨 T             法向 N     m/s",U.DIM,13)
	var row:=U.row(p)
	for value in ["0","0","35"]:
		var e:=U.entry(row,value)
		e.text_changed.connect(_edited)
		burn.append(e)
	row=U.row(p)
	for preset in [["抬高",40,0,0],["减速",0,-55,0],["横移",0,0,45],["反向",0,0,-45]]:
		U.stretch(U.button(row,preset[0],_preset.bind(preset)))
	U.line(p,"燃烧 / 变阵 s    额外等待 s    队距 m",U.DIM,13)
	row=U.row(p)
	seconds=U.entry(row,"8")
	delay=U.entry(row,"0")
	spacing=U.entry(row,"1200")
	for e in [seconds,delay,spacing]:
		e.text_changed.connect(_edited)
	U.rule(p)
	preview=U.button(p,"复核所选舰船",review_request,true)
	budget=U.line(p,"",U.GOLD,14,true)
	row=U.row(p)
	commit=U.button(row,"确认执行",confirm,true)
	U.stretch(commit)
	revoke=U.button(row,"放弃",game.invalidate)
	U.line(p,"燃烧按各舰当前质量换算推力；变阵用两次脉冲，第一艘为领舰。复核只计算已确认的运动，无法预知未来的攻击。",U.DIM,13,true)
	U.button(p,"打开编队远航",game.open.bind("formation"))
	U.button(p,"驾驶船机动   ·   M",game.open.bind("plan"))
	clear_preview()


func clear_preview() -> void:
	if budget==null:
		return
	budget.text="请暂停并复核。更改参数、选舰或推进时钟会使预览失效。"
	aim.text="暂停后试算提前量、散布与射界。"
	commit.disabled=true
	revoke.disabled=true


func _edited(_text: String) -> void:
	game.invalidate()


func _motion_type(mode: String) -> void:
	for e in burn:
		e.editable=mode=="burn"
	spacing.editable=mode!="burn"
	seconds.text="8" if mode=="burn" else "45"
	game.invalidate()


func _preset(params: Array) -> void:
	U.choose(operation,"burn")
	_motion_type("burn")
	for i in 3:
		burn[i].text=str(params[i+1])


func _defense() -> void:
	game.order("defense",{"mode":U.value(defend),"priority":U.value(priority)})


func _cargo_changed(type: String) -> void:
	if not _ready_ship():
		return
	var ship: Dictionary=game.fleet[game.lead]
	for item in ship.cargo:
		if item.id==type:
			quantity.text=str(maxi(1,mini(item.count,mini(ship.salvo_limit,2 if item.drone else 8))))
	refresh()


func _track() -> void:
	var id:=U.value(track)
	if game.track!="" and id==game.track:
		game.overlay.stop_follow()
		tracking()
	else:
		game.follow(id)


func tracking() -> void:
	if game.overlay.picked!="" and not track.get_popup().visible:
		U.choose(track,game.overlay.picked)
	track_button.disabled=track.item_count==0
	track_button.text="停止跟踪" if game.track!="" and U.value(track)==game.track else "跟踪弹群"


func _ready_ship() -> bool:
	return game.active and not game.busy and game.data.live and game.state.result=="" and key==game.lead and game.fleet.has(key)


func _valid(entries: Array) -> bool:
	for e in entries:
		if not e.text.is_valid_float() or not is_finite(e.text.to_float()):
			game.note("请输入有限数值",true)
			e.grab_focus()
			return false
	return true


func review_request() -> void:
	if not _valid(burn+[seconds,delay,spacing]):
		return
	game.invalidate()
	var mode:=U.value(operation)
	var duration:=seconds.text.to_float()
	var first:=float(game.data.time)+delay.text.to_float()+.25
	var args:={"ships":game.selection,"effective_s":first,"duration_s":duration,
		"rtn_m_s":[burn[0].text.to_float(),burn[1].text.to_float(),burn[2].text.to_float()]}
	if mode!="burn":
		var gap:=spacing.text.to_float()
		if gap<=0. or game.selection.size()<2:
			game.note("请至少选中两艘己方舰船，填入正间距。",true)
			return
		args.slots_m=[]
		for i in game.selection.size():
			var side:=1. if i%2 else -1.
			var span:=floorf((i+1.)/2.)*gap
			match mode:
				"line": args.slots_m.append([0.,0.,span*side])
				"column": args.slots_m.append([0.,-i*gap,0.])
				"screen": args.slots_m.append([side*span,0.,span*.35])
				"wedge": args.slots_m.append([0.,-span*.65,span*side])
	game.send("preview",args)


func review(result: Dictionary) -> void:
	var rows:=PackedStringArray()
	rows.append("已复核    %s  →  %s"%[U.clock(result.start_s),U.clock(result.finish_s)])
	for item in result.ships:
		rows.append("%s   Δv %.1f m/s    耗油 %.2f kg"%[item.id,item.dv_m_s,item.cost_kg])
	if result.slot_error_m>0.:
		rows.append("最大站位偏差 "+U.distance(result.slot_error_m))
	budget.text="\n".join(rows)
	timing()


func confirm() -> void:
	if not game.trial.is_empty() and game.trial.ids==game.selection:
		game.send("confirm",{"ships":game.selection,"token":game.trial.token,"confirmed":true})


func timing() -> void:
	solve_button.disabled=not game.paused or gun.item_count==0 or game.busy
	preview.disabled=not game.paused or game.busy or not game.active
	commit.disabled=preview.disabled or game.trial.is_empty() or game.trial.ids!=game.selection
	revoke.disabled=game.trial.is_empty()


func solve() -> void:
	if not _ready_ship():
		return
	var args:=_aim_args()
	game.query("solve",args)


func _aim_args() -> Dictionary:
	var args: Dictionary={"ship":game.lead,"target":game.target}
	if U.value(gun)!="":
		args.gun=U.value(gun)
	return args


func solution(s: Dictionary) -> void:
	if not s.valid:
		aim.text="%.0f 秒内未找到可行轨道，可改用自由射向。"%s.horizon_s
		return
	aim.text="%s   %.2f s    偏差 %s\n1σ  %.1f × %.1f m    投影 %.1f m²\n期望命中 %.2f 发   ·   %s"%[
		s.gun,s.flight_s,U.distance(s.miss_m),s.sigma_m[0],s.sigma_m[1],s.area_m2,s.expected,
		"转动 %.2f s"%s.traverse_s if s.in_arc else "射界外"]
	game.overlay.refresh()


func copy_aim() -> void:
	if not game.shot.get("valid",false):
		game.note("请先计算 Lambert 试射解")
		return
	var n:=U.vector(game.shot.aim)
	yaw.text="%.6f"%rad_to_deg(atan2(n.y,n.x))
	pitch.text="%.6f"%rad_to_deg(asin(clampf(n.z,-1.,1.)))
	flight.text="%.4f"%game.shot.flight_s


func bearing(predict: bool) -> void:
	if not _ready_ship():
		return
	if not _valid([yaw,pitch,flight]):
		return
	var a:=deg_to_rad(yaw.text.to_float())
	var b:=deg_to_rad(pitch.text.to_float())
	var axis:=[cos(b)*cos(a),cos(b)*sin(a),sin(b)]
	if predict:
		if not game.paused:
			game.note("试算前请先暂停")
			return
		var params:=_aim_args()
		params.direction=axis
		params.horizon_s=flight.text.to_float()
		game.query("solve",params)
	else:
		game.order("guns",{"mode":"bearing","direction":axis,"gun":U.value(gun)})


func fire(mode: String) -> void:
	if _ready_ship():
		game.order("guns",{"mode":mode,"gun":U.value(gun)},mode!="hold")


func launch() -> void:
	if not _ready_ship():
		return
	if not quantity.text.is_valid_int() or quantity.text.to_int()<1:
		game.note("请输入正整数数量",true)
		return
	var ship: Dictionary=game.fleet[game.lead]
	for item in ship.cargo:
		if item.id!=U.value(cargo):
			continue
		if item.drone:
			game.send("deploy",{"ships":game.selection,"craft":item.id,"mission":U.value(mission),
				"target":game.target,"count":quantity.text.to_int()})
		else:
			game.order("missiles",{"craft":item.id,"count":quantity.text.to_int(),"contact_only":game.rounds.contact.button_pressed},true)
		return


func _configure(v: Dictionary) -> void:
	var guns: Dictionary={}
	if not v.mounts.is_empty():
		guns[""]="全部火炮"
	for m in v.mounts:
		guns[m.id]=m.id
	U.reset_options(gun,guns)
	var items: Dictionary={}
	for c in v.cargo:
		items[c.id]=c.name+"   /   "+("无人机" if c.drone else "导弹")
	U.reset_options(cargo,items)
	U.choose(defend,v.defense)
	U.choose(priority,v.priority)
	U.choose(drone_mode,v.mission)
	autopilot.visible=v.drone
	quantity.text=str(mini(8,int(v.salvo_limit)))


func refresh() -> void:
	if key!=game.lead:
		gun.get_popup().hide()
		cargo.get_popup().hide()
	if not game.fleet.has(game.lead):
		key=""
		release.disabled=true
		cancel.disabled=true
		return
	var v: Dictionary=game.fleet[game.lead]
	if key!=game.lead:
		key=game.lead
		_configure(v)
	var list:=PackedStringArray()
	for m in v.mounts:
		list.append("%s    %s    %d 发   %.1f s\n偏角 %.1f° / %.1f°    期望 %.2f 发"%[m.id,STATES.get(m.state,m.state),m.rounds,m.reload_s,m.offset_deg,m.arc_deg,m.estimate])
	weapons.text="\n".join(list) if not list.is_empty() else "未安装火炮"
	status.text="%s    ·    %s\n激光输出 %.2f HP/s    自身阈值 %.2f"%[FIRE.get(v.guns,v.guns),
		DEFENSE.get(v.defense,""),v.laser_hp_s,v.laser_threshold_hp_s]
	inventory.text="弹舱   %d / %d     导弹 %d    无人机 %d\n每批最多 %d   ·   %s"%[
		v.drones+v.missiles,v.capacity,v.missiles,v.drones,v.salvo_limit,
		"待发 %d 枚"%v.queued if v.queued>0 else "准备 %.1f s"%v.tubes_s if v.tubes_s>0 else "就绪"]
	if v.drone:
		inventory.text="无人机   ·   "+TASK.get(v.mission,"")+"   /   母舰 "+v.carrier
	else:
		inventory.text+="\n在途导弹空位   %d / %d"%[game.state.missile_limit-game.state.missiles_in_flight,game.state.missile_limit]
	release.disabled=true
	mission.visible=false
	cancel.disabled=v.queued<=0
	for c in v.cargo:
		if c.id==U.value(cargo):
			release.text=("释放无人机" if c.drone else "发射导弹")+"    /    %d"%c.count
			release.disabled=c.count<=0 or v.queued>0 or v.tubes_s>0 or (c.drone and not game.paused)
			mission.visible=c.drone
	var options: Dictionary={}
	for p in game.state.packets:
		if p.missile or options.size()<48 or p.id==game.track or p.id==game.overlay.picked:
			options[p.id]="%s   %s → %s   ·   ×%d"%[p.id,p.owner,p.target,ceil(p.count)]
	var hash_key:=str(options.hash())
	if hash_key!=last_tracks and not track.get_popup().visible:
		last_tracks=hash_key
		U.reset_options(track,options,U.value(track))
	tracking()
	timing()
	game.rounds.update_controls()
