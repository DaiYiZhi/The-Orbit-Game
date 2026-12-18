extends RefCounted
## Exercise the shipped UI, connection, prediction and renderer together.
const Sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")

func run(test) -> bool:
	var game=test.game
	if not await test._request(game.load_level("ferry"),"revision scene"):
		return false
	var ed=game.editor
	var m=game.ui.model
	if game.level.get("supports_orbit_only",false):
		if not await test._request(game.set_orbit_only(true),"orbit-only on") or not test._check(
				game.ui.status.text.contains(game.tr("无碰撞　")) and test.host.time_s==0.,"Missing orbit-only warning"):
			return false
		if not await test._request(game.set_orbit_only(false),"orbit-only off") or not test._check(
				not game.ui.status.text.contains(game.tr("无碰撞　")),"Orbit-only remained active"):
			return false
	game.show_editor()
	ed.delay.text="1"
	ed.horizon.text="6"
	ed.vector[0].text="100"
	if not game.save_slot(0) or not await test._request(game.preview_plan(),"first impulse"):
		return false
	var id:String=game.draft[0].id
	var before:=Sampling.sample(m.review.draft[game.pilot],.96875)
	if not await test._request(game.confirm_plan(),"confirm original impulse"):
		return false
	ed.delay.text="2"
	ed.horizon.text="6"
	ed.vector[0].text="1"
	if not await test._request(game.preview_plan(),"replace suffix"):
		return false
	for branch in [m.feed.tracks,m.review.draft]:
		var track:Dictionary=branch[game.pilot]
		if not test._check(Sampling.sample(track,.96875)==before and absf(
				Sampling.sample(track,1.,"right")[3]-Sampling.sample(track,1.,"left")[3]-100.)<1.e-8,
				"Prefix jump lost from replacement"):
			return false
	if game.confirm_plan()=="":
		return false
	ed.vector[0].text="3"
	ed.vector[0].text_changed.emit("3")
	if not await test._settle("edit during confirmation") or not test._check(
			ed.vector[0].text=="3" and game.preview.is_empty(),"Receipt overwrote the next edit"):
		return false
	if not await test._request(game.step_seconds(3.),"execute both impulses"):
		return false
	if not test._check(game.load_slot(0) and game.draft[0].id!=id,"Reused a historical node ID"):
		return false
	DirAccess.remove_absolute(ProjectSettings.globalize_path(game._draft_location(0)))
	if not await test._request(game.preview_plan(),"reusable draft"):
		return false
	game.invalidate()
	if game.level.planning.get("select_primary",false):
		var origin:String=m.reference
		game.choose_primary("moon")
		if not await test._settle("select maneuver reference") or not test._check(
				m.primary(game.pilot)=="moon" and m.reference==origin,"Primary changed drawing origin"):
			return false
		game.choose_primary("earth")
		if not await test._settle("restore planning reference"):
			return false
	ed._change_unit(1)
	ed.vector[0].text="0.1"
	ed.set_horizon_seconds(600.)
	if not await test._request(game.preview_plan("fit"),"day-unit fit"):
		return false
	ed._adopt()
	if not test._check(absf(ed.horizon.text.to_float()*ed.time_scale()-601.)<1.e-6,"Adopt interpreted seconds as days"):
		return false
	game.forecast_seconds=18000.
	game.forecast_intervals=1
	if not await test._request(game.forecast(game.ForecastScope.ALL),"sparse fleet"):
		return false
	for ship in m.ship_ids:
		if not test._check(Sampling.sample(m.feed.tracks[ship],test.host.time_s+9000.).is_empty(),"Bridged a sparse arc"):
			return false
	if not await test._request(game.load_level("stress"),"forecast stress level"):
		return false
	m=game.ui.model
	if game.level.get("supports_orbit_only",false):
		var panel=game.settings
		panel.open(game.level)
		panel.rail_threads.select(4)
		panel.orbit_only.button_pressed=true
		panel._save()
		if not await test._settle("save flight settings") or not test._check(
				panel.read_options().levels.get("stress",{}).get("rail_threads")==4 and
				panel.read_options().levels.stress.get("orbit_only",false),"Lost level settings"):
			return false
		panel.open(game.level)
		panel._reset()
		panel._save()
		if not await test._settle("reset flight settings") or not test._check(
				not panel.read_options().levels.has("stress"),"Reset retained flight overrides"):
			return false
		DirAccess.remove_absolute(ProjectSettings.globalize_path(panel.file_path))
	var mesh=game.ui.field.near.context_paths
	var initial:PackedFloat64Array=test.host.rows
	game.forecast_seconds=3600.
	game.forecast_intervals=0
	var start:=Time.get_ticks_msec()
	if not await test._request(game.forecast(game.ForecastScope.ALL),"all 2000 ships"):
		return false
	while mesh.building() and Time.get_ticks_msec()<test.deadline:
		await test.get_tree().process_frame
	var seen:Dictionary={}
	for g in m.review.groups:
		if g.branch=="base" and m.ships.has(g.id):
			seen[g.id]=true
	if not test._check(test.host.rows==initial and test.host.time_s==0. and m.times.size()>=97 and
			m.times[-1]==3600. and m.feed.tracks.size()==initial.size()/6 and mesh.count+seen.size()==m.ship_ids.size(),
			"Fleet forecast changed live rows or omitted tracks"):
		return false
	for ship in m.ship_ids:
		var track:Dictionary=m.feed.tracks[ship]
		if not test._check(track.a.size()==m.times.size()*7 and track.a[-7]==3600. and
				track.a.slice(1,7)==initial.slice(6*m.feed.slots[ship],6*m.feed.slots[ship]+6),
				"Incorrect initial state or coverage "+ship):
			return false
	print("ORBIT_FULL_FLEET ships=",m.ship_ids.size()," samples=",m.times.size()," mesh=",mesh.count,
		" total_ms=",Time.get_ticks_msec()-start)
	game.forecast_seconds=86400.
	if game.forecast(game.ForecastScope.ALL)=="":
		return false
	await test.get_tree().process_frame
	game.cancel_ship_forecast()
	if not await test._settle("cancel full day") or not test._check(m.times[-1]==3600. and test.host.time_s==0.,
			"Canceled forecast replaced the accepted one"):
		return false
	return await test._request(game.return_menu(),"leave fleet forecast")
