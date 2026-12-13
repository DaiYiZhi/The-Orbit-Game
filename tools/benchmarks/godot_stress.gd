extends SceneTree
## Render the scripted benchmark in a disposable copy of the player project.
## The application owns the camera sequence, clock, command flow and report.
var win
var output := ""
var screenshots := true
var reported := false


func _initialize() -> void:
	call_deferred("run")


func report() -> void:
	if not reported:
		print("CASE ",JSON.stringify(win.benchmark.result,"",true,true))
		reported = true


func fail(reason: String) -> void:
	report()
	push_error("%s  state=%s  t=%.3f  %s  %s"%[reason,win.benchmark.state,
		win.feed.clock,win.menu.result.text,win.toast.text])
	quit(1)


func capture(name: String) -> bool:
	if not screenshots:
		return true
	await process_frame
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	if image==null or image.is_empty() or image.save_png(output.path_join(name+".png"))!=OK:
		fail("Screenshot failed "+name)
		return false
	print("CAPTURE ",name," t=",win.feed.clock)
	return true


func wait_for(check: Callable, stage: String, timeout_ms: int) -> bool:
	var deadline := Time.get_ticks_msec()+timeout_ms
	while not check.call():
		if win.menu.visible or win.benchmark.state in ["failed","finished"] or Time.get_ticks_msec()>=deadline:
			if screenshots:
				await capture("stress-failure")
			fail("Benchmark stopped before "+stage)
			return false
		await process_frame
	return true


func locked() -> bool:
	var frame: Dictionary = win.feed.frame
	if frame.get("pilot")!="SC-01" or frame.get("target")!="SC-02" or not frame.get("proximity",{}).get("locked",false):
		return false
	var events := 0
	for event in win.model.event_log:
		if event.get("kind")=="locked" and event.get("source")=="Jolt":
			var bodies: Array = event.get("bodies",[])
			if "SC-01" in bodies and "SC-02" in bodies:
				events += 1
	return events==1


func mars_ready() -> bool:
	var paths: Array = win.field.near.pick_paths
	return (win.feed.frame.get("pilot")=="SC-2000" and win.feed.tracks.has("SC-1999")
		and paths.any(func(p): return p.id=="SC-1998")
		and paths.any(func(p): return p.id=="SC-2000"))


func check_controls() -> bool:
	# Exercise a fresh preview, cancellation and free flight outside the sample.
	var old_session: String = win.model.instance
	win.benchmark.repeat_button.pressed.emit()
	if not await wait_for(func(): return win.benchmark.state=="confirm","repeat preview",120000):
		return false
	if old_session==win.model.instance or not win.benchmark.samples.is_empty() or win.feed.clock!=0.:
		fail("Previous benchmark leaked into the next session")
		return false
	win.benchmark.dialog.canceled.emit()
	if not win.menu.visible or win.benchmark.visible:
		fail("Cancel did not return to menu")
		return false
	win.menu.start.pressed.emit()
	if not await wait_for(func(): return win.feed.frame.get("target")=="SC-02","free flight",30000):
		return false
	win.toggle_list()
	if win.roster.filtered.size()!=2010 or win.roster.entries.size()!=128 or not win.header.visible:
		fail("Incomplete free flight roster or controls")
		return false
	win.roster.next_button.pressed.emit()
	if win.roster.page!=1:
		fail("Cannot change roster page")
		return false
	win.roster.search.text = "SC-2000"
	win.roster.search.text_changed.emit("SC-2000")
	if win.roster.entries.keys()!=["SC-2000"]:
		fail("Cannot find the final ship")
		return false
	win.action("pilot","SC-2000")
	win.action("target","SC-1999")
	win.action("reference","mars")
	win.action("focus","mars")
	win.action("select","SC-1998")
	win.toggle_list()
	if not await wait_for(mars_ready,"Mars forecast",60000):
		return false
	if not await capture("stress-10-free-flight"):
		return false
	for count in [500,3,0]:
		win.field.guide_switch.pressed.emit()
		if win.field.near.guides.visible_count!=count or win.field.near.pick_paths.is_empty():
			fail("Guide filter changed the forecast or omitted orbits")
			return false
	win.pause_flight()
	if not await wait_for(func(): return win.feed.clock>=.5,"manual resume",10000):
		return false
	win.pause_flight()
	if not await wait_for(func(): return win.model.paused(),"manual pause",10000):
		return false
	print("FREE FLIGHT OK   roles, roster, Mars forecast, pause")
	return true


func check_fleet_burn() -> void:
	for shot in [[5.,"earth"],[80.,"moon"],[155.,"venus"],[230.,"mars"],[301.,"mars"],[303.,"coast"]]:
		var t: float = shot[0]
		if not await wait_for(func(): return win.feed.clock>=t,shot[1],95000):
			return
		var readout: Dictionary = win.feed.frame.get("fleet_burn",{})
		if readout.get("active_ships")!=(1000 if t<302. else 0) or readout.get("fuel_kg",0.)<=0:
			fail("Unexpected powered count or fuel at "+str(t))
			return
		if t<302. and (win.field.focus!=shot[1] or win.field.near.guides.visible_count!=250):
			fail("Unexpected orbit guides at "+str(t))
			return
		if not await capture("burn-%03d-%s"%[t,shot[1]]):
			return
	if not await wait_for(func(): return win.benchmark.state=="finished","cutoff result",30000):
		return
	var data: Dictionary = win.benchmark.result.server
	if data.completed_ships!=1000 or data.min_active_ships!=1000 or data.burn_step_ms.count!=6000 or not win.model.paused():
		fail("Incomplete fleet burn")
		return
	if not await capture("burn-result"):
		return
	report()
	win.return_menu()
	quit()


func run() -> void:
	var args := OS.get_cmdline_user_args()
	output = args[0]
	screenshots = not args.has("--no-captures")
	var burn := args.has("--fleet-burn")
	var scene_id := "stress-burn" if burn else "stress"
	root.gui_embed_subwindows = true
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	var stress := -1
	for i in win.menu.scenes.size():
		if win.menu.scenes[i].id==scene_id:
			stress = i
			break
	if stress<0:
		fail("Missing stress scene")
		return
	win.menu.choose(stress)
	if not await capture("stress-01-menu"):
		return
	win.menu.trial.pressed.emit()
	if not await wait_for(func(): return win.benchmark.state=="confirm" and win.benchmark.dialog.visible,"confirmation",120000):
		return
	if not win.model.paused() or win.model.ship_ids.size()!=(1000 if burn else 2000) or win.feed.clock!=0. or win.benchmark.dialog.get_ok_button().disabled:
		fail("Expected the initial paused fleet")
		return
	if not await capture("stress-02-confirm"):
		return
	# Only this temporary diagnostic project simulates the player's acceptance.
	win.benchmark.dialog.confirmed.emit()
	win.benchmark.dialog.hide()
	if not await wait_for(func(): return win.benchmark.state=="running","execution",30000):
		return
	if burn:
		await check_fleet_burn()
		return
	for shot in [[2.,"stress-03-earth"],[5.,"stress-04-moon"],[7.,"stress-05-venus"],
			[9.,"stress-06-mars"],[15.,"stress-07-docking"],[27.,"stress-08-locked"]]:
		var t: float = shot[0]
		if not await wait_for(func(): return win.feed.clock>=t,shot[1],60000):
			return
		if win.field.track_pair!=(t>=10.):
			fail("Unexpected camera for "+shot[1])
			return
		if t<10. and win.field.focus!=shot[1].get_slice("-",2):
			fail("Unexpected focus "+str(win.field.focus)+" for "+shot[1])
			return
		if win.field.near.guides.visible_count!=(500 if t<10. else 0):
			fail("Unexpected number of orbit guides at "+shot[1])
			return
		if t>=10. and win.model.reference!="earth":
			fail("Expected Earth reference for docking")
			return
		if t==27. and not locked():
			fail("Missing authoritative SC-01 / SC-02 lock")
			return
		if not await capture(shot[1]):
			return
	if not await wait_for(func(): return win.benchmark.state=="finished","results",30000):
		return
	if not await capture("stress-09-result"):
		return
	report()
	if not win.benchmark.result.get("ok",false) or not locked() or win.model.ship_ids.size()!=2000:
		fail("Incomplete stress result")
		return
	if screenshots and not await check_controls():
		return
	win.return_menu()
	quit()
