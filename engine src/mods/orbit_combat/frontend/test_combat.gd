extends RefCounted
## Probe the package's own controls in an authenticated OrbitGame session.
var p
var deadline:=0


func result(ok: bool,label: String) -> Dictionary:
	return {"ok":ok,"message":label+" "+p.last_error}


func settle() -> bool:
	var quiet:=0
	while Time.get_ticks_msec()<deadline:
		await p.get_tree().process_frame
		if p.last_error!="":
			return false
		if not p.needs_catalog and not p.needs_status and not p.busy and p.pending.is_empty() and p.port.idle.call():
			quiet+=1
			if quiet>=3:
				return true
		else:
			quiet=0
	return false


func shot(id: String) -> void:
	var path:=OS.get_environment("ORBIT_COMBAT_TEST_SHOTS")
	if path=="" or DisplayServer.get_name()=="headless":
		return
	await p.get_tree().create_timer(.65).timeout
	await RenderingServer.frame_post_draw
	if p.get_viewport().get_texture().get_image().save_png(path.path_join(id+".png"))!=OK:
		push_error("Unable to write "+id)


func switch_ship() -> bool:
	var other:=""
	for id in p.markers:
		if p.markers[id].blue and not p.fleet.has(id) and not p.port.unit.call(id).auxiliary:
			other=id
			break
	if other=="":
		return false
	var lead: String=p.lead
	var target: String=p.target
	var cmd=p.cmd
	# Switch before the new hull's inventory has arrived. Late popup events
	# cannot order a launch from either the old hull or the next one.
	cmd.page("bay")
	p.port.choose_pair.call(other,target)
	if p.lead!=other or cmd.key!="" or not cmd.release.disabled:
		return false
	cmd._cargo_changed("ray")
	cmd.launch()
	if not p.pending.is_empty() or not await settle() or cmd.key!=other or p.fleet[other].queued!=0:
		return false
	cmd.page("guns")
	cmd.solve_button.pressed.emit()
	if not p.busy:
		return false
	p.port.choose_pair.call(lead,target)
	return await settle() and p.shot.is_empty() and cmd.key==lead and p.lead==lead


func track_visible() -> bool:
	if p.track=="" or not p.overlay.packets.has(p.track):
		return false
	var view: Dictionary=p.port.viewport.call()
	var pack: Dictionary=p.overlay.packets[p.track]
	if view.is_empty() or view.focus!=pack.owner or not p.bay_status.text.contains("发动机"):
		return false
	var point: Vector2=p.overlay.project(p.overlay.display_point(pack,view.time))
	var error: float=point.distance_to(view.size*.5)
	print("ORBIT_COMBAT_FOLLOW id=",p.track," display_s=",view.time," packet_s=",p.state.packet_time_s," px=",error)
	if not is_finite(error) or error>1.:
		return false
	await shot("tracking")
	p.cmd.track_button.pressed.emit()
	if p.track!="":
		return false
	p.cmd.page("guns")
	p.frame()
	return true


func run(panel,stage: String) -> Dictionary:
	p=panel
	deadline=Time.get_ticks_msec()+15000
	if stage=="cycle_target":
		var ids:=["SC-02","SC-04","SC-06","SC-08"]
		var current: int=ids.find(p.target)
		for k in ids.size():
			var id: String=ids[(current+1+k)%ids.size()]
			if id!=p.target and not p.markers[id].blue and p.markers[id].hp>0.:
				p.designate(id)
				return result(p.target==id,"live retarget")
		return result(false,"no other enemy")
	if stage=="switch_view":
		if p.track!="":
			p.frame()
			return result(p.track=="","reframed")
		for item in p.state.packets:
			if item.missile and item.owner==p.lead:
				p.follow(item.id)
				return result(p.track==item.id,"tracking launched missiles")
		return result(false,"missing tracked ship")
	if stage=="order_live":
		p.cmd.page("bay")
		for item in p.state.packets:
			if item.missile and item.owner==p.lead:
				p.cmd.U.choose(p.cmd.track,item.id)
				p.cmd.track_button.pressed.emit()
				break
		if p.track=="":
			return result(false,"live missile tracking")
		var key: String=p.order("guns",{"mode":"hold"})
		return result(key!="" and not p.paused,"issued live cease fire")
	if not await settle():
		return result(false,"waiting for combat panel")
	var cmd=p.cmd
	match stage:
		"inspect":
			var picker:OptionButton=p.rounds.picker
			cmd.U.choose(picker,"M4")
			picker.item_selected.emit(picker.selected)
			if p.rounds.id!="M4" or not p.rounds.intercept.disabled or not p.bay_status.text.contains("M4 "):
				return result(false,"compact missile identity or friendly fire")
			return result(true,"selected fourth missile")
		"member_pixel":
			var info:Dictionary=p.port.viewport.call()
			var point:Vector2=p.overlay.project(p.overlay.member_point("M4",info.time))
			if point.distance_to(info.size*.5)>1. or p.overlay.follow_id!="M4":
				return result(false,"focused individual offset")
			await shot("member")
			var next:Vector2=p.overlay.project(p.overlay.member_point("M6",info.time))
			return {"ok":next.is_finite() and next.distance_to(point)>1.,"message":"member pixel","pixel":next}
		"guided_path":
			var preview:Dictionary=p.rounds.trajectory
			if preview.is_empty() or preview.missile!="M6" or preview.path.size()<3 or preview.flight_s<=0. or p.state.missiles_in_flight!=8:
				return result(false,"guided preview")
			print("ORBIT_MISSILE selected=",preview.missile," samples=",preview.path.size()," seconds=",preview.flight_s," fuel=",preview.fuel_kg)
			await shot("missile-path")
			# A second prediction may finish after another missile is picked.
			p.rounds.predict.pressed.emit()
			if not p.busy:
				return result(false,"second missile forecast did not start")
			p.rounds.select("M7")
			if not await settle() or not p.rounds.trajectory.is_empty() or p.rounds.id!="M7":
				return result(false,"stale missile forecast restored")
			return result(true,"trajectory inspection")
		"counter":
			cmd.page("bay")
			p.rounds.incoming()
			if p.rounds.id=="" or p.rounds.intercept.disabled:
				return result(false,"select enemy missile")
			p.rounds.guard.pressed.emit()
			if not await settle() or p.fleet[p.lead].guard=="":
				return result(false,"automatic interception")
			p.rounds.guard.pressed.emit()
			if not await settle() or p.fleet[p.lead].guard!="":
				return result(false,"disarm automatic interception")
			await shot("intercept")
			p.rounds.intercept.pressed.emit()
			if not await settle() or p.fleet[p.lead].queued_missile!=p.rounds.id:
				return result(false,"select interceptor")
			return result(true,"queued interceptor")
		"counter_live":
			for item in p.state.packets:
				if item.missile and item.interceptor and item.owner==p.lead:
					print("ORBIT_COUNTER tracking=",item.target," own=",item.id," fuse=",item.fuse_m)
					return result(item.target==p.rounds.id and p.fleet[p.lead].stats.interceptors==1,"flying interceptor")
			return result(false,"interceptor never launched")
		"fuze":
			p.alert.button_pressed=false
			p.red_fire.button_pressed=false
			if p.rounds.contact.button_pressed:
				return result(false,"contact override survived end")
			p.start_button.pressed.emit()
			if not await settle() or not p.active:
				return result(false,"restart for fuze")
			cmd.page("guns")
			cmd.fire("hold")
			if not await settle():
				return result(false,"hold guns for fragment test")
			cmd.page("bay")
			cmd.quantity.text="1"
			cmd.release.pressed.emit()
			return result(await settle(),"launch proximity")
		"shell_path":
			p.rounds.select("M1")
			p.rounds.predict.pressed.emit()
			if not await settle() or not p.rounds.trajectory.has("shell"):
				return result(false,"missing predicted shell")
			var shell:Dictionary=p.rounds.trajectory.shell
			if shell.delay_s<=0. or shell.expected<=0. or p.state.stats.bursts!=0 or p.state.stats.fragments!=0:
				return result(false,"preview changed live state or missed shell")
			print("ORBIT_SHELL delay_ms=",shell.delay_s*1000.," radius=",shell.radius_m," predicted=",shell.expected)
			await shot("shell-preview")
			return result(true,"hollow shell")
		"fuze_report":
			if p.rounds.id!="" or not p.rounds.trajectory.is_empty() or p.track!="":
				return result(false,"expired missile stayed selected")
			if p.state.stats.bursts!=1 or p.state.stats.fragments!=p.choices.blue.bay.cargo[0].craft.warhead.fragment_count or p.state.stats.fragment_hits<=0 or p.state.stats.hits!=0:
				return result(false,"unexpected proximity report "+str(p.state.stats))
			print("ORBIT_FUZE fragments=",p.state.stats.fragments," hits=",p.state.stats.fragment_hits," direct=",p.state.stats.hits)
			p.summary()
			await shot("fragments")
			p.report.hide()
			return result(true,"fragment report")
		"pacing_ready":
			p.send("order",{"kind":"mission","mode":"manual","ships":["UAV-1-1","UAV-1-2"]})
			return result(await settle(),"drone manual flight")
		"pacing_done":
			print("ORBIT_PACING_END time=",p.state.t," rounds=",p.state.stats.rounds," missiles=",p.state.stats.launched,
					" in_flight=",p.state.missiles_in_flight," engagements=",p.state.evaluations," received=",p.rows_read," possible=",p.rows_available)
			return result(p.state.rows.size()==1002 and p.state.evaluations>7000 and p.state.stats.launched>96 and
				p.state.stats.rounds>0 and p.state.t==p.data.time,"pacing telemetry")
		"start":
			if p.active or p.catalog.classes.size()<3:
				return result(false,"unexpected armament")
			p.all.select(1)
			p.all.item_selected.emit(1)
			p.assist.button_pressed=true
			p.configure("blue")
			for input in p.editor.changes:
				if p.editor.changes[input].key=="hp":
					input.text="505"
					input.text_changed.emit("505")
					break
			await shot("equipment")
			p.editor.validate("apply")
			if not await settle() or p.editor.visible or p.choices.blue.hull.hp!=505 or p.catalog.classes[0].hull.hp!=440:
				return result(false,"equipment draft isolation")
			p.alert.button_pressed=false
			await shot("setup")
			p.start_button.pressed.emit()
			if not await settle():
				return result(false,"teams")
			return result(p.state.rows.size()==1000 and p.markers.size()==1000 and p.state.blue==500 and p.state.red==500 and p.markers["SC-01"].hp==505,"1000 assigned")
		"launch":
			if p.lead!="SC-01" or p.target!="SC-02":
				return result(false,"shared selection")
			cmd.page("bay")
			cmd.quantity.text="8"
			cmd.release.pressed.emit()
			if not await settle():
				return result(false,"launch order")
			return result(p.fleet["SC-01"].queued==8,"salvo")
		"drones":
			if not p.rounds.trajectory.is_empty() or p.rounds.id!="":
				return result(false,"ship selection retained missile path")
			cmd.page("bay")
			cmd.cargo.select(1)
			cmd.cargo.item_selected.emit(1)
			cmd.quantity.text="2"
			cmd.release.pressed.emit()
			if not await settle():
				return result(false,"drone order")
			return result(p.markers.has("UAV-1-1") and p.markers.has("UAV-1-2"),"deployed IDs")
		"fleet":
			if p.state.evaluations<1000 or p.state.stats.launched<8:
				return result(false,"missing fire control")
			print("ORBIT_COMBAT rows=",p.state.rows.size()," evaluations=",p.state.evaluations," salvos=",p.state.stats.launched)
			await shot("thousand")
			p.cmd.page("guns")
			p.frame()
			await shot("flight")
			if not await switch_ship():
				return result(false,"selection isolation")
			return result(p.fleet["SC-01"].stats.launched==8 and p.state.rows.size()==1002,"no duplicate launch")
		"live":
			if not await track_visible():
				return result(false,"tracking camera or member health")
			return result(p.state.t==p.data.time and p.state.rows.size()==1002 and p.state.stats.launched>=8 and
				p.fleet["SC-01"].guns=="hold","live roster and cease fire")
		"pair":
			if p.active or p.data.count!=2000:
				return result(false,"stale level")
			p.alert.button_pressed=false
			p.red_fire.button_pressed=false
			p.start_button.pressed.emit()
			if not await settle():
				return result(false,"duel start")
			if p.state.rows.size()!=3 or not p.markers.has("SC-03"):
				return result(false,"selection scope")
			p.frame()
			cmd.page("move")
			cmd.preview.pressed.emit()
			if not await settle() or not p.trial.has("token") or p.trial.ships.size()!=2:
				return result(false,"group review")
			await shot("formation")
			cmd.commit.pressed.emit()
			if not await settle() or not p.trial.is_empty():
				return result(false,"group confirm")
			cmd.page("guns")
			cmd.solve_button.pressed.emit()
			if not await settle() or not p.shot.get("valid",false):
				return result(false,"shot preview")
			await shot("solution")
			cmd.page("bay")
			p.rounds.contact.button_pressed=true
			cmd.quantity.text="8"
			cmd.release.pressed.emit()
			return result(await settle(),"duel launch")
		"nearest":
			p.nearest_pair.pressed.emit()
			if not await settle():
				return result(false,"nearest query failed")
			return result(p.lead=="SC-01" and p.target=="SC-02" and not p.active,"nearest 200 m pair")
		"finish":
			await shot("duel")
			if p.state.stats.hits<=0 or p.markers["SC-02"].hp>=440:
				return result(false,"no impact")
			p.summary()
			await shot("report")
			p.report.hide()
			p.end_button.pressed.emit()
			p.decision.confirmed.emit()
			p.decision.hide()
			if not await settle():
				return result(false,"end")
			return result(not p.active and p.markers.is_empty(),"removed overlay")
		"fresh":
			return result(not p.active and p.markers.is_empty() and p.fleet.is_empty(),"restored ordinary UI")
	return result(false,"unknown stage")
