extends SceneTree

var win


func _initialize() -> void:
	call_deferred("test")


func until(condition: Callable) -> bool:
	var started := Time.get_ticks_msec()
	while not condition.call():
		if Time.get_ticks_msec()-started>55000:
			push_error("Transfer timeout / "+win.menu.result.text+" / "+win.planner.status.text+" / "+win.toast.text)
			quit(1)
			return false
		await process_frame
	return true


func test() -> void:
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	await process_frame
	win.enter("journey")
	var f = win.model.feed
	if not await until(func(): return f.ready and f.frame.get("pilot")=="SC-01" and win.model.paused()):
		return
	win.open_quick()
	var p = win.planner
	var view = p.journey
	assert(view.is_visible_in_tree() and not p.plate.visible)
	view.request(true)
	if not await until(func(): return view.plot.visible and not view.chosen.is_empty()):
		return
	assert(view.plot.cells.size()==21 and view.plot.cells[0].size()==21)
	view.set_field("tof",3.5)
	view.correction.button_pressed = true
	view.auto_energy.button_pressed = false
	view.set_field("energy",-1.24)
	view.set_field("inc",35.)
	view.set_field("gamma",2.)
	view.request(false)
	if not await until(func(): return p.nodes.size()==3 and p.draft.visible):
		return
	assert(p.token.is_empty() and p.nodes[1].id=="correction")
	p.request_preview()
	if not await until(func(): return not p.token.is_empty()):
		return
	assert(absf(p.last_review.arrival.inclination_deg-35.)<.05)
	assert(absf(p.last_review.arrival.path_angle_deg-2.)<.05)
	p.ask_confirm()
	assert(p.dialog.visible and p.confirmation.text.contains("correction"))
	assert(f.craft_status.get("SC-01",{}).get("status")!="running")
	p.dialog.hide()
	p.confirm()
	if not await until(func(): return p.commit_id.is_empty() and not p.library.active().is_empty()):
		return
	win.return_menu()
	await process_frame
	print("TRANSFER_CHECK true")
	quit()
