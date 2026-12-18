extends RefCounted
## End-to-end game checks. All commands run in the disposable self-test session.

func run(test) -> bool:
	var game=test.game
	var ui=game.ui
	var host=test.host
	if not await test._request(game.load_level("solar"),"formation launch"):
		return false
	var m=ui.model
	ui.action("pilot","SC-03")
	if not await test._settle("pilot for prior plan"):
		return false
	if not await test._request(game.preview_plan("manual"),"prior impulse") or not await test._request(game.confirm_plan(),"prior consent"):
		return false
	ui.action("pilot","SC-01")
	if not await test._settle("return to original pilot"):
		return false
	ui.select_ships(["SC-03","SC-04","SC-05"])
	ui.toggle_list()
	ui.roster.compare_button.pressed.emit()
	var panel=ui.comparison
	if not test._check(panel.visible and panel.rows.size()==3 and panel.rows["SC-04"].get_text(4)=="8000.00",
			"Missing live fleet balances"):
		return false
	ui.action("select","SC-06")
	if not test._check(panel.ids==["SC-03","SC-04","SC-05"] and m.partner=="SC-02" and host.selected=="SC-01",
			"Changing selection changed a pinned comparison or pilot"):
		return false
	game.forecast_seconds=10.
	game.forecast_intervals=2
	panel.predict.pressed.emit()
	if not await test._settle("shared comparison"):
		return false
	if not test._check(m.times.size()==4 and m.times[1]==1. and m.feed.tracks["SC-03"].a.size()==35,
			"Missing compared ship's impulse on the common clock"):
		return false
	ui.pin(m.times[-1])
	if not test._check(panel.source.text.contains(game.tr("预测")) and panel.rows["SC-04"].get_text(1)!="—" and
			float(panel.rows["SC-03"].get_text(4))<8000. and panel.rows["SC-04"].get_text(4)=="8000.00" and
			host.time_s==0.,"Comparison mixed live and predicted state"):
		return false
	panel.reference.select(2)
	panel.reference.item_selected.emit(2)
	if not test._check(panel.rows["SC-03"].get_text(2)=="0.000" and m.review.groups.any(
			func(g):return g.id=="SC-04" and g.branch=="base"),"Incorrect comparison origin or missing tracked route"):
		return false
	ui.pin(2.5)
	if not test._check(panel.rows["SC-04"].get_text(4)=="—","Missing future data used a live fuel sample"):
		return false
	ui.current()
	ui.select_ships(panel.ids)
	ui.toggle_list()
	ui.roster.transfer_button.pressed.emit()
	var editor=game.editor
	var route=editor.journey
	if not test._check(editor.visible and editor.mode.selected==4 and route.formation.button_pressed,
			"Roster failed to open grouped planning"):
		return false
	for i in route.destination.item_count:
		if route.destination.get_item_metadata(i)=="moon":
			route.destination.select(i)
			route.destination.item_selected.emit(i)
	route.days.text="0.7523148148148148"
	route.altitude.text="100"
	route.capture.button_pressed=false
	editor.delay.text="2"
	editor.submit.pressed.emit()
	if not await test._settle("independent moon transfers"):
		return false
	var review=game.formation
	if not test._check(review.visible and review.approved==["SC-04","SC-05"] and
			review.flights[0].has("reason") and review.flights[1].delta_v_m_s!=review.flights[2].delta_v_m_s and
			not review.get_ok_button().disabled and host.time_s==0. and game._arrivals.is_empty(),
			"Expected two feasible flights, one skipped and no execution: "+str(review.flights)):
		return false
	review.table.get_root().get_child(1).select(0)
	if not await test._settle("read flight details") or not test._check(review.detail.text.contains(game.tr("脉冲")),"Missing individual maneuver"):
		return false
	var rows:Array=review.flights
	print("ORBIT_GROUP independent departures=",rows[1].departure_s,", ",rows[2].departure_s,
		" dv=",rows[1].delta_v_m_s,", ",rows[2].delta_v_m_s," fuel=",rows[1].fuel_kg,", ",rows[2].fuel_kg)
	review.get_ok_button().pressed.emit()
	if not await test._settle("explicit group approval") or not test._check(game._arrivals.size()==2 and
			game._arrivals.has("SC-04") and game._arrivals.has("SC-05") and host.time_s==0. and
			host.selected=="SC-01" and m.partner=="SC-02" and m.times.is_empty(),"Wrong member set or motion on commit"):
		return false
	ui.clear_layers()
	panel.open()
	if not test._check(not panel.arrive.disabled and panel.rows["SC-05"].get_text(6)!="—","Missing group arrival"):
		return false
	panel.arrive.pressed.emit()
	if not await test._settle("coast to last arrival"):
		return false
	for flight in rows.slice(1):
		var mass:float=host.header.mass_kg[int(host.body(flight.body_id).idx)]
		if not test._check(absf(mass-12000.+flight.fuel_kg)<1.e-6,"Fuel did not match for "+flight.body_id):
			return false
	if not test._check(host.paused and host.time_s==maxf(rows[1].arrival_s,rows[2].arrival_s)
			and test._mass()==12000. and host.header.mass_kg[int(host.body("SC-03").idx)]<12000.,
			"Incorrect arrival or changed a non-participant"):
		return false
	print("ORBIT_GROUP moon 2/3 approved, original pilot untouched, arrivals=",rows[1].arrival_s,", ",rows[2].arrival_s)
	if not await test._request(game.load_level("ferry"),"unpiloted group launch"):
		return false
	ui.action("pilot","")
	ui.select_ships(["SC-01","SC-02"])
	ui.open_formation()
	route.limits.reserve.text="20000"
	editor.submit.pressed.emit()
	if not await test._settle("all members rejected") or not test._check(review.visible and
			review.approved.is_empty() and review.get_ok_button().disabled and game.pilot=="" and
			review.flights.size()==2 and host.time_s==0.,"Unpiloted failure report or disabled consent missing"):
		return false
	review.get_cancel_button().pressed.emit()
	route.limits.reserve.text="0"
	editor.submit.pressed.emit()
	while not game.searching and Time.get_ticks_msec()<test.deadline:
		await test.get_tree().process_frame
	if not test._check(game.searching,"Missing cancellable formation job"):
		return false
	game.stop_search()
	if not await test._settle("cancel formation") or not test._check(not review.visible and
			host.time_s==0. and game._arrivals.is_empty(),"Cancel published an executable formation"):
		return false
	return await test._request(game.return_menu(),"formation exit")
