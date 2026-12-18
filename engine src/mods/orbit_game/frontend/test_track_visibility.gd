extends RefCounted
## Exercise the roster cells, not just the selection model. A ship returned
## solely as a moving origin must remain usable without becoming a line.
const Observation=preload("res://mods/orbit_game/frontend/classic/observation.gd")

func _click(test,id:String,column:int) -> bool:
	var roster=test.game.ui.roster
	var tree:Tree=roster.tree
	var item:TreeItem=roster.entries[id]
	await test.get_tree().process_frame
	tree.scroll_to_item(item)
	await test.get_tree().create_timer(.06).timeout
	var point:=Vector2.ZERO
	for y in range(0,int(tree.size.y),2):
		if tree.get_item_at_position(Vector2(70,y))==item:
			point.y=y+9
			break
	for x in range(int(tree.size.x)):
		if tree.get_column_at_position(Vector2(x,point.y))==column:
			point.x=x+10
			break
	if not test._check(tree.get_item_at_position(point)==item and tree.get_column_at_position(point)==column,
			"Checkbox not visible "+id+" at "+str(point)+" size "+str(tree.size)):
		return false
	for pressed in [true,false]:
		var event:=InputEventMouseButton.new()
		event.pressed=pressed
		event.button_index=MOUSE_BUTTON_LEFT
		event.button_mask=MOUSE_BUTTON_MASK_LEFT if pressed else 0
		event.position=tree.get_global_transform_with_canvas()*point
		event.global_position=event.position
		test.get_viewport().push_input(event,true)
		await test.get_tree().process_frame
	return true


func _lines(m) -> Array:
	var ids:Dictionary={}
	for part in m.review.groups:
		if part.branch!="history" and m.ships.has(part.id):
			ids[part.id]=true
	var result:=ids.keys()
	result.sort()
	return result


func run(test) -> bool:
	var game=test.game
	if not await test._request(game.load_level("solar"),"line visibility launch"):
		return false
	var ui=game.ui
	var m=ui.model
	var roster=ui.roster
	var mesh=ui.field.near.context_paths
	game.forecast_seconds=60.
	game.forecast_intervals=8
	if not test._check(m.review.checked(m.pilot) and m.review.watched.is_empty(),"Initial pilot selection did not include its prediction"):
		return false
	ui.action("target","SC-08")
	ui.action("target","SC-02")
	ui.action("pilot","SC-09")
	ui.action("pilot","SC-01")
	ui.select_ships(["SC-23","SC-24"])
	ui.comparison.pin()
	ui.select_ships(["SC-11","SC-12"])
	if not await test._settle("change roles"):
		return false
	ui.toggle_list()
	await test.get_tree().process_frame
	if not test._check(m.review.watched.is_empty() and m.review.checked_ids()==["SC-11","SC-12"] and
			roster.entries["SC-11"].is_checked(0) and not roster.entries["SC-23"].is_checked(0),
			"Selection did not replace default checks or pinned previous roles"):
		return false
	if not await _click(test,"SC-07",0):
		return false
	ui.predict.pressed.emit()
	if not await test._settle("checked forecast") or not test._check(
			_lines(m)==["SC-07","SC-11","SC-12"] and mesh.count==0 and
			m.feed.tracks.keys().filter(func(id):return m.ships.has(id)).size()==3
			and m.fleet_selection.members.keys()==["SC-11","SC-12"],"Ordinary forecast included role or comparison history"):
		return false
	ui.pin(m.times[1])
	if not test._check(Observation.mass_at(m,"SC-07")!=null and Observation.mass_at(m,m.pilot)==null,
			"Mass samples were attributed to the pilot instead of the forecast ship"):
		return false
	ui.current()
	roster.predict_selection.pressed.emit()
	if not await test._settle("predict selected") or not test._check(_lines(m)==["SC-11","SC-12"]
			and m.review.watched.keys()==["SC-07"],"Temporary list changed the regular forecast"):
		return false
	ui.toggle_list()
	await test.get_tree().process_frame
	if not test._check(roster.entries["SC-11"].is_checked(0) and not roster.entries["SC-11"].is_indeterminate(0),
			"Temporary forecast cleared the default selection check"):
		return false
	if not await _click(test,"SC-11",0):
		return false
	ui.pin(30.)
	if not test._check(_lines(m)==["SC-12"] and roster.entries["SC-11"].is_checked(3)
			and not m.review.sample_scene(m,"base",30.).has("SC-11")
			and not ui.field.near.pick_paths.any(func(p):return p.id=="SC-11"),"Hidden ship was drawn or pickable"):
		return false
	ui.current()
	if not await _click(test,"SC-12",3) or not test._check(m.fleet_selection.members.keys()==["SC-11"]
			and m.review.watched.keys()==["SC-07"] and not roster.entries["SC-12"].is_checked(0)
			and roster.entries["SC-12"].is_indeterminate(0) and not m.review.checked("SC-11"),
			"Selection checkbox changed manual checks or lost temporary state"):
		return false
	if not await _click(test,"SC-11",3) or not test._check(m.fleet_selection.members.is_empty()
			and _lines(m)==["SC-12"],"Clearing the last selection changed temporary paths"):
		return false
	ui.comparison.open()
	ui.comparison.predict.pressed.emit()
	if not await test._settle("pinned comparison") or not test._check(_lines(m)==["SC-23","SC-24"]
			and m.review.watched.keys()==["SC-07"],"Comparison included a role or changed ordinary checks"):
		return false
	if not await test._request(game.forecast(),"regular forecast after group") or not test._check(
			_lines(m)==["SC-07"] and m.feed.tracks.keys().filter(func(id):return m.ships.has(id))==["SC-07"]
			and m.fleet_selection.members.is_empty() and m.selected=="" and ui.comparison.ids==["SC-23","SC-24"],
			"Ordinary forecast restored old selection or included the pinned table"):
		return false
	ui.toggle_list()
	if not await _click(test,"SC-07",0) or not test._check(_lines(m).is_empty() and mesh.count==0,
			"Last unchecked path remained as a background line"):
		return false
	ui.action("reference","SC-09")
	ui.set_track("SC-11",true)
	if not await test._request(game.forecast(),"moving origin") or not test._check(m.feed.tracks.has("SC-09")
			and not m.review.line_enabled(m,"SC-09") and _lines(m)==["SC-11"],"Moving origin became a tracked ship"):
		return false
	ui.action("reference","earth")
	ui.set_layer("axes",true)
	if not test._check(_lines(m)==["SC-11"],"Reference plot re-enabled a role"):
		return false
	ui.clear_layers()
	roster.clear_lines.pressed.emit()
	ui.select_ships(m.ship_ids.slice(0,48))
	roster.predict_selection.pressed.emit()
	if not await test._settle("batch forecast"):
		return false
	var count:int=mesh.count
	ui.action("track","SC-06")
	if not test._check(count>0 and mesh.count==count-1 and not _lines(m).has("SC-06"),"Mesh resurrected an unchecked path"):
		return false
	ui.field.integrated_switch.pressed.emit()
	ui.field.integrated_switch.pressed.emit()
	if not test._check(not m.review.show_future and mesh.count==0 and _lines(m).is_empty()
			and m.times.size()==9,"Global hide lost the cache or left a line"):
		return false
	ui.field.integrated_switch.pressed.emit()
	if not test._check(mesh.count==count-1 and not m.review.line_enabled(m,"SC-06"),"Global restore ignored hidden rows"):
		return false
	if not await test._request(game.forecast(),"default lines for 48 selected") or not test._check(
			mesh.count+_lines(m).size()==47 and not m.feed.tracks.has("SC-06"),"Bulk selection or manual hide ignored"):
		return false
	ui.clear_ship_lines()
	if not test._check(game.forecast()=="" and roster.visible and _lines(m).is_empty()
			and mesh.count==0 and m.fleet_selection.members.size()==48,"Empty ordinary prediction reused selected paths"):
		return false
	# An in-flight hide must take precedence over this reply for just one
	# ship. The other 47 should return despite the preceding bulk clear.
	roster.predict_selection.pressed.emit()
	ui.set_track("SC-08",false)
	if not await test._settle("hide before response") or not test._check(
			not m.review.line_enabled(m,"SC-08") and mesh.count+_lines(m).size()==47,
			"A late reply restored the hidden ship or dropped other members"):
		return false
	if not await test._request(game.forecast(game.ForecastScope.ALL),"all ships"):
		return false
	if not test._check(mesh.count+_lines(m).size()==m.ship_ids.size() and m.review.watched.is_empty(),
			"Explicit all-ships forecast did not restore temporary lines"):
		return false
	ui.action("track","SC-06")
	ui.action("select","SC-06")
	if not test._check(not _lines(m).has("SC-06") and mesh.count+_lines(m).size()==m.ship_ids.size()-1,
			"Selecting a hidden ship restored its path"):
		return false
	ui.set_track("SC-07",true)
	if not await test._request(game.forecast(),"ordinary after all") or not test._check(
			_lines(m)==["SC-07"] and mesh.count==0 and m.review.watched.keys()==["SC-07"],
			"Full fleet scope persisted into the next prediction"):
		return false
	ui.set_track("SC-01",true)
	if not await test._request(game.preview_plan("manual"),"draft visibility"):
		return false
	var token:String=game.preview.token
	ui.set_track("SC-01",false)
	if not test._check(not _lines(m).has("SC-01") and game.preview.token==token and test.host.time_s==0.,
			"Hiding a draft changed authorization or left its line behind"):
		return false
	game.invalidate()
	if not test._check(_lines(m)==["SC-07"],"Discarding the draft revived a hidden trajectory"):
		return false
	ui.select_ships(["SC-03","SC-04"])
	if not await test._request(game.forecast(game.ForecastScope.SELECTED),"group before draft"):
		return false
	if not await test._request(game.preview_plan("manual"),"draft over group"):
		return false
	ui.clear_ship_lines()
	game.invalidate()
	if not test._check(_lines(m).is_empty() and mesh.count==0 and m.future.paths.has("SC-03")
			and m.fleet_selection.members.keys()==["SC-03","SC-04"],"Discarding a draft undid clear ship lines"):
		return false
	ui.set_track(m.pilot,true)
	game._history_pilot=m.pilot
	game._plan_end=600.
	game._show_plan(&"plot")
	if not test._check(game.forecasting(),"Expected a fresh route request"):
		return false
	ui.set_track(m.pilot,false)
	if not await test._settle("hide during route") or not test._check(_lines(m).is_empty()
			and m.future.covers(m.pilot,600.),"Framing a late route undid an individual hide"):
		return false
	game._plan_end=1200.
	game._show_plan(&"plot")
	ui.field.integrated_switch.pressed.emit()
	ui.field.integrated_switch.pressed.emit()
	if not await test._settle("disable during route") or not test._check(not m.review.show_future
			and _lines(m).is_empty() and m.future.covers(m.pilot,1200.),"Framing a late route undid global hide"):
		return false
	game._show_plan(&"plot")
	if not test._check(not game.forecasting() and _lines(m)==[m.pilot] and m.review.watched.is_empty(),
			"Explicit cached route did not restore just the requested line"):
		return false
	print("ORBIT_LINES role changes, explicit groups, roster, comparison, moving origin, mesh visibility passed")
	return await test._request(game.return_menu(),"line visibility exit")
