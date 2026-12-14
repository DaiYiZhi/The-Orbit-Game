extends SceneTree

const Sampling = preload("res://flight/sampling.gd")
const Planner = preload("res://flight/planner.gd")
const Stream = preload("res://flight/stream.gd")
const Review = preload("res://flight/review.gd")


class CapturedStream:
	extends "res://flight/stream.gd"
	var sent: Array[Dictionary] = []

	func send(packet: Dictionary) -> bool:
		sent.append(packet.duplicate(true))
		return true


func _initialize() -> void:
	call_deferred("exercise")


func pair_packet(t: float) -> PackedByteArray:
	var header := {"type":"future_trails","origin_revision":1,"motion_revision":2,"context_revision":3,
		"trails":[{"idx":0,"count":2,"offset":0,"kind":"native"},{"idx":1,"count":2,"offset":2,"kind":"native"}],
		"pair_delta":{"ids":["ship","anchor"],"offset":4,"count":2}}
	var metadata := JSON.stringify(header).to_utf8_buffer()
	var start := (16+metadata.size()+7) & ~7
	var data := "TOG_FT2".to_ascii_buffer()
	data.resize(16)
	data.encode_u32(8,metadata.size())
	data.encode_u32(12,start)
	data.append_array(metadata)
	data.resize(start)
	for _body in 2:
		data.append_array(PackedFloat64Array([t,0,1e13,0,-1,0,0, t+1.,-1,1e13,0,-1,0,0]).to_byte_array())
	data.append_array(PackedFloat64Array([t,0,.0001,0,0,.001,0, t+1.,0,.0011,0,0,.001,0]).to_byte_array())
	return data


func check_origin() -> void:
	var model = preload("res://flight/model.gd").new()
	model.session.source = model.Session.Source.LOCAL
	var feed = model.feed
	var t := 300000000.
	var initial := {"epoch_s":0.,"position_ssb_m":[0,0,0],"velocity_ssb_m_s":[2,0,0],"revision":0}
	var changed := {"epoch_s":t,"position_ssb_m":[2*t+100.,0,0],"velocity_ssb_m_s":[3,0,0],"revision":1}
	feed.scene = "solar"
	feed.control({"type":"init","stream_instance_id":"test","units":{"position":"m"},"inertial_origin":initial,
		"bodies":[{"idx":0,"id":"ship"},{"idx":1,"id":"anchor"}]})
	feed.control({"type":"runtime_timing","paused":false,"time_scale":1.})
	model.reference = "anchor"
	model.review.watched.ship = true
	var header := {"type":"state","stream_instance_id":"test","frame_sequence":100.,"t":t-.05,
		"origin_revision":0,"context_revision":3,"motion_revision":2,"inertial_origin":initial,
		"pair_delta":{"ids":["ship","anchor"],"state":[0,.00005,0,0,.001,0]}}
	feed.accept(header,PackedFloat64Array([100,1e13,0,0,0,0, 100,1e13,0,0,0,0]),true,1000000)
	var old: Vector3 = feed.display_relative("ship","")
	model.review.draft = {"old":{}}
	model.review.nodes = [{"node_id":"old","time_s":t}]
	model.review.pin(t+1.,"left","draft")
	var packet := pair_packet(t)
	assert(feed.binary(packet) and feed.tracks.is_empty() and not feed.pending_forecast.is_empty())
	var next := header.duplicate(true)
	next.origin_revision = 1
	next.inertial_origin = changed
	next.frame_sequence += 1
	next.t = t
	next.pair_delta.state[1] = .0001
	var rows := PackedFloat64Array([0,1e13,0,-1,0,0, 0,1e13,0,-1,0,0])
	feed.accept(next,rows,true,1050000)
	assert(feed.frame.trajectory_break and feed.motion.samples.size()==1 and feed.display_relative("ship","")==old)
	assert(feed.display_relative("ship","",true).x==0. and feed.displacement("","ship",false,true)[0]==-100.)
	assert(feed.pending_forecast.is_empty() and feed.tracks.size()==2 and not feed.matches_preview(header))
	assert(model.review.draft.is_empty() and model.review.nodes.is_empty() and model.review.frames.size()==1 and not is_finite(model.review.time()))
	assert(absf(model.review.groups[0].xyz[1]-.0001)<1e-12 and absf(model.review.groups[1].xyz[1]-.0001)<1e-12)
	var basis: Dictionary = feed.request_basis()
	assert(basis.basis_frame_sequence is int and basis=={"basis_frame_sequence":101,"basis_context_revision":3,"origin_revision":1})
	assert(absf(feed.relative("anchor","ship").y+.0001)<1e-10 and absf(feed.relative("ship","anchor",true).y-.001)<1e-9)
	model.review.pin(t+.5,"left","base")
	assert(absf(model.review.relative(model,"anchor","ship","base").p.y+.0006)<1e-9)
	assert(absf(model.review.sample_scene(model,"base",t+.5).ship.p.y-.0006)<1e-9)
	model.reference = ""
	assert(model.review.sample_scene(model,"base",t+.5).ship.p.x==100.)
	var later := next.duplicate(true)
	later.t += .05
	later.frame_sequence += 1
	later.pair_delta.state[1] = .00015
	feed.accept(later,rows,true,1100000)
	assert(feed.motion.advance(1141667) and absf(feed.display_relative("ship","anchor").y-.000125)<1e-8)
	header.frame_sequence = 103
	feed.accept(header,rows,true,1150000)
	assert(feed.frame.origin_revision==1 and feed.frame.frame_sequence==102)
	feed.control({"type":"future_trails","origin_revision":0,"context_revision":3,"motion_revision":2,"trails":[]})
	assert(feed.tracks.size()==2)
	later = later.duplicate(true)
	later.context_revision = 4
	later.frame_sequence += 1
	feed.accept(later,rows,true,1200000)
	assert(feed.binary(packet) and feed.tracks.is_empty())
	assert(not model.review.groups.any(func(g): return g.branch=="base"))


func check_local_paths() -> void:
	var model = preload("res://flight/model.gd").new()
	model.session.source = model.Session.Source.LOCAL
	var feed = model.feed
	feed.scene = "solar"
	feed.control({"type":"init","stream_instance_id":"local","units":{"position":"m"},
		"maneuver_capabilities":{"target_ids":["ship"]},
		"bodies":[{"idx":0,"id":"ship"},{"idx":1,"id":"earth","m":1.}]})
	var review = model.review
	model.role("pilot","ship")
	var header := {"stream_instance_id":"local","frame_sequence":1,"t":0.,
		"origin_revision":0,"motion_revision":1,"context_revision":2}
	feed.accept(header,PackedFloat64Array([12,0,0,1,0,0, 10,0,0,0,0,0]),true)
	var event := {"time_s":2.,"left":{"ship":[[14,0,0],[1,0,0]]},"right":{"ship":[[14,0,0],[2,0,0]]}}
	var preview := {"times_s":[0.,2.,4.],"trajectory_events":[event],
		"tracks_m":{"ship":[[12,0,0],[14,0,0],[18,0,0]],"earth":[[10,0,0],[10,0,0],[10,0,0]]},
		"velocities_m_s":{"ship":[[1,0,0],[1,0,0],[2,0,0]],"earth":[[0,0,0],[0,0,0],[0,0,0]]}}
	feed._receive_forecast(header,Sampling.preview_tracks(preview),{}, {})
	var base: Dictionary = review.groups[1]
	var revision: int = review.path_revision
	assert(base.branch=="base" and base.xyz[0]==2. and base.times[-1]==2.)
	assert(not model.set_preview({}, {}, []) and review.path_revision==revision)
	assert(model.set_preview(Sampling.preview_tracks(preview),Sampling.preview_tracks(preview),[{"node_id":"test"}]))
	assert(review.groups.size()==7 and is_same(base,review.groups[1]))
	assert(review.groups[3].branch=="ideal" and review.groups[5].branch=="draft")
	assert(model.set_preview({}, {}, []) and review.groups.size()==3 and review.nodes.is_empty())
	assert(is_same(base,review.groups[1]))
	revision = review.path_revision
	feed.control({"type":"runtime_timing","paused":false,"time_scale":1.})
	for t in [1.,2.,3.]:
		var next := header.duplicate()
		next.t = t
		next.frame_sequence += int(t)
		feed.accept(next,PackedFloat64Array([12+t+maxf(t-2.,0.),0,0,1,0,0, 10,0,0,0,0,0]),true)
		assert(review.path_revision==revision and is_same(base,review.groups[1]))
		assert(review.groups[0].branch=="history" and review.groups[0].times[-1]==t)
	var zero := PackedFloat64Array([0,0,0])
	assert(Sampling.display_group(base,zero,3.,Vector3(6,0,0),10.,700.).is_empty())
	var part := Sampling.display_group(review.groups[2],zero,3.,Vector3(6,0,0),10.,700.)
	assert(part.times[0]==3. and part.display[0].x==6. and part.display[-1].x==8.)
	model.role("reference","")
	assert(review.path_revision>revision and review.groups[1].xyz[0]==16.)
	feed.control({"type":"maneuver_event","stream_instance_id":"local"})
	var cutoff := header.duplicate()
	cutoff.t = 3.05
	cutoff.frame_sequence = 5
	cutoff.motion_revision += 1
	feed.accept(cutoff,feed.rows,true)
	assert(feed.frame.trajectory_break and not review.groups.any(func(g): return g.branch=="base"))


func check_background_lines() -> void:
	var model = preload("res://flight/model.gd").new()
	model.session.source = model.Session.Source.LOCAL
	var feed = model.feed
	feed.scene = "solar"
	feed.control({"type":"init","stream_instance_id":"local","units":{"position":"m"},
		"maneuver_capabilities":{"target_ids":["a","b","c"]},
		"bodies":[{"idx":0,"id":"earth","m":1.},{"idx":1,"id":"a"},{"idx":2,"id":"b"},{"idx":3,"id":"c"}]})
	for id in ["earth","a","b","c"]:
		var rows := PackedFloat64Array()
		for t in [0.,1.,1.,2.]:
			rows.append_array(PackedFloat64Array([t,1.e13+(0. if id=="earth" else .25),0,0,0,0,0]))
		feed.tracks[id] = {"a":rows,"stride":7}
	feed.tracks.b.a[21] = 3. # Mismatched final knot must roll back only this ship.
	var background = preload("res://flight/forecast_context.gd").new()
	var arrays: Array = background._line_arrays(model,"earth")
	assert(background.count==2 and arrays[Mesh.ARRAY_VERTEX].size()==8)
	assert(arrays[Mesh.ARRAY_VERTEX][4].x==.25 and arrays[Mesh.ARRAY_TEX_UV][7].x==2.)
	assert(arrays[Mesh.ARRAY_INDEX]==PackedInt32Array([0,1,2,3,4,5,6,7]))
	background.free()


func check_event_grid() -> void:
	var t := 300000000.
	var decimal := t+5.960464477539063e-8
	var raw := {"ship":{"stride":7,"a":PackedFloat64Array([t,0,0,0,0,0,0, t+1.,1,0,0,1,0,0])}}
	var event := {"time_s":decimal,"sample_index":0,"left":{"ship":[[0,0,0],[0,0,0]]},"right":{"ship":[[0,0,0],[1,0,0]]},
		"pair_delta":{"left":[[.0001,0,0],[0,0,0]],"right":[[.0001,0,0],[.001,0,0]]}}
	Sampling.bind_events(raw,[event])
	assert(raw.ship.a.size()==21 and Sampling.sample(raw.ship,decimal,"left")[3]==0. and Sampling.sample(raw.ship,t,"right")[3]==1.)
	var positions := [[1e13,0,0],[1e13,0,0]]
	var preview := {"times_s":[t,t+1.],"tracks_m":{"ship":positions,"anchor":positions},"trajectory_events":[event],
		"pair_delta":{"ids":["ship","anchor"],"states":[[.0001,0,0,0,0,0],[.0011,0,0,.001,0,0]]}}
	var tracks := Sampling.preview_tracks(preview)
	var frame := PackedFloat64Array()
	assert(Sampling.relative(tracks,"ship","anchor",t,"left",1.,frame)[3]==0.)
	assert(Sampling.relative(tracks,"anchor","ship",decimal,"right",1.,frame)[3]==-.001)
	assert(absf(Sampling.relative(tracks,"ship","anchor",t+.5,"left",1.,frame)[0]-.0006)<1e-12)


func check_rebasing() -> void:
	var au := 149597870700.
	var feed = Stream.new()
	feed.ready = true
	feed.slots = {"ship":0,"earth":1,"camera":2}
	feed.rows = PackedFloat64Array([au+.001,0,0,0,0,0,0,0,0,0,0,0,au,0,0,0,0,0])
	feed.tracks = {"ship":{"stride":4,"a":PackedFloat64Array([0,au+.001,0,0,1,au+.011,0,0])},
		"earth":{"stride":4,"a":PackedFloat64Array([0,0,0,0,1,0,0,0])}}
	var model := {"feed":feed,"reference":"earth","pilot":"ship"}
	var shift := PackedFloat64Array([-au,0.,0.])
	var review = Review.new()
	review.watched.ship = true
	review.remember(feed)
	review.rebuild(model)
	assert(review.groups.size() == 2 and review.groups[0].branch=="history")
	var group: Dictionary = review.groups[1]
	var points := Sampling.rebase(group,shift)
	assert(absf(points[0].x-.001) < .00002 and absf(points[1].x-.011) < .00002)
	var screen := func(p): return Vector2(p.x*10000.,0.)
	var hits := Sampling.pick(review.groups,Vector2(60.,0.),screen)
	assert(hits.size() == 1 and absf(hits[0].time-.5) < .01)
	var scene: Dictionary = review.sample_scene(model,"base",.5,shift)
	assert(absf(scene.ship.p.x-.006) < .00003)
	shift[0] += .01
	assert(absf(Sampling.rebase(group,shift)[0].x-.011) < .00003)
	shift[0] = -au
	feed.clock = .05
	feed.frame = {"trajectory_break":true}
	review.remember(feed)
	feed.clock = .1
	var edge := {"ship":[[au+.003,0,0],[0,0,0]],"earth":[[0,0,0],[0,0,0]]}
	feed.frame = {"trajectory_events":[{"time_s":.08,"left":edge,"right":edge}]}
	review.remember(feed)
	review.rebuild(model)
	var past: Array = review.groups.filter(func(g): return g.branch=="history")
	assert(past.size() == 2 and past[0].xyz.size()==6 and past[1].xyz.size()==6)
	assert(absf(Sampling.rebase(past[1],shift)[0].x-.003)<.00002)
	model.reference = "ship"
	review.rebuild(model)
	assert(review.groups[0].xyz[0]==0.)
	feed.tracks.ship.snapshot_id = "one"
	feed.tracks.earth.snapshot_id = "two"
	assert(Sampling.segments(feed.tracks,"ship","earth",1.,0.).is_empty())


func check_display_window() -> void:
	var zero := PackedFloat64Array([0,0,0])
	var past := {"id":"ship","branch":"history","ongoing":true,
		"times":PackedFloat64Array([0.,.25,.5]),"xyz":PackedFloat64Array([0,0,0,25,0,0,50,0,0])}
	var clipped := Sampling.display_group(past,zero,.43,Vector3(43,0,0),10.,700.)
	assert(clipped.display.size()==3 and clipped.display[-1].x==43.)
	clipped = Sampling.display_group(past,zero,.76,Vector3(76,0,0),10.,700.)
	assert(clipped.display.size()==4 and clipped.display[-1].x==76.)
	past.ongoing = false
	clipped = Sampling.display_group(past,zero,.76,Vector3(76,0,0),10.,700.)
	assert(clipped.display[-1].x==50.)
	var tracks := {"ship":{"stride":4,"a":PackedFloat64Array([0,0,0,0,1,100,0,0,2,200,0,0])}}
	var raw := Sampling.segments(tracks,"ship","",1.,0.)[0]
	var active := Sampling.display_group(raw,zero,1.1,Vector3(110,0,0),200.,700.)
	assert(active.display[0].x==110. and active.times[0]==1.1)
	assert(raw.times[0]==0. and raw.display[0].x==0.)
	var project := func(p): return Vector2(p.x*10.,0.)
	assert(Sampling.pick([active],Vector2(700,0),project).is_empty())
	var hit := Sampling.pick([active],Vector2(1570,0),project)
	assert(hit.size()==1 and absf(hit[0].time-1.57)<.0005)
	assert(Sampling.display_group(raw,zero,2.1,Vector3(210,0,0),200.,700.).is_empty())
	var future := Sampling.segments(tracks,"ship","",1.,1.5)[0]
	assert(Sampling.display_group(future,zero,.5,Vector3(50,0,0),200.,700.).times[0]==1.5)
	var parabola := {"a":{"stride":7,"a":PackedFloat64Array([0,0,0,0,0,0,0,4,16,0,0,8,0,0])}}
	var arc := Sampling.segments(parabola,"a","",1.,0.)[0]
	active = Sampling.display_group(arc,zero,.2,Vector3(.04,0,0),1.,1000.)
	assert(active.times.size()>arc.times.size() and active.times.size()==active.display.size())
	for i in active.times.size():
		assert(absf(active.display[i].x-pow(active.times[i],2))<.00001)


func check_picker() -> void:
	var feed := CapturedStream.new()
	feed.scene = "renamed"
	feed.ready = true
	feed.timing = {"paused":true}
	feed.info = {"stream_instance_id":"session","maneuver_capabilities":{"target_ids":["a","b","c"],"scene_frame":"ICRF"}}
	feed.order = ["earth","a","b","c"]
	feed.slots = {"earth":0,"a":1,"b":2,"c":3}
	feed.bodies = {"earth":{"m":1},"a":{"id":"隼","tags":{"primary":"earth"}},
			"b":{"id":"雨燕","tags":{"primary":"earth"}},"c":{"id":"燕","tags":{"primary":"moon"}}}
	feed.frame = {"frame_sequence":7,"pilot":"","target":"c"}
	var panel := Planner.new()
	root.add_child(panel)
	panel.setup(feed)
	var requests := []
	panel.take_control.connect(func(id): requests.append(id))
	panel.open_quick("","","earth")
	assert(panel.ships.visible and panel.ships.filtered.size()==3)
	panel.ships.search.text_changed.emit("隼")
	assert(panel.ships.filtered.size()==1 and panel.ships.filtered[0].id=="a")
	panel.ships.search.text_submitted.emit("隼")
	assert(panel.pilot=="a" and panel.choosing_target and panel.ships.filtered.size()==1)
	assert(panel.ships.filtered[0].id=="b")
	panel.ships.rows[0].pressed.emit()
	assert(not panel.ships.visible and panel.target=="b" and panel.primary=="earth")
	panel.swap_button.pressed.emit()
	assert(panel.pilot=="b" and panel.target=="a" and requests.is_empty() and feed.sent.is_empty())
	panel.swap_button.pressed.emit()
	panel.request_window()
	var first: String = panel.window_id
	assert(feed.sent.size()==1 and feed.sent[0].command=="flight.window" and feed.sent[0].target_body_id=="b")
	var nodes := [panel._new_node(60.),panel._new_node(1560.)]
	var cell := {"departure_s":60.,"arrival_s":1560.,"status":"estimate","delta_v_m_s":2.,
			"fuel_kg":1.,"speed_m_s":1.,"segments":nodes,
			"constraint":{"arrival_s":1560.,"target_body_id":"b","clearance_m":1000.,"budget_m_s":12000.}}
	panel._choose(cell)
	assert(panel.preview_candidate.disabled and not panel._adopt())
	panel.control_button.pressed.emit()
	assert(requests==["a"] and panel.waiting_for_pilot and panel.selected_cell.is_empty())
	assert(feed.sent.size()==2 and feed.sent[1].command=="flight.cancel_window")
	feed.frame = {"frame_sequence":8,"pilot":"a","target":"c"}
	feed.snapshot.emit()
	assert(not panel.waiting_for_pilot and panel.next_scan>0 and not panel.scan_button.disabled)
	panel.request_window()
	feed.control({"request_id":first,"progress":true,"cells":[cell]})
	assert(panel.plot.cells.is_empty())
	var row := []
	for i in panel.plot.x_values.size():
		row.append(cell if i==0 else {"status":"budget"})
	feed.control({"request_id":panel.window_id,"progress":true,"cells":row})
	feed.control({"request_id":panel.window_id,"complete":true})
	panel.plot.choose.emit(panel.plot.best(false))
	assert(not panel.preview_candidate.disabled)
	panel.preview_candidate.pressed.emit()
	var preview: Dictionary = feed.sent.back()
	assert(panel.pending and not panel.quick and preview.command=="maneuver.preview" and preview.body_id=="a")
	assert(preview.constraint.basis_frame_sequence==8 and preview.target_body_id=="b" and feed.frame.target=="c")
	assert(preview.plan.segments.size()==2 and preview.horizon_s==1680. and panel.confirm_button.disabled)
	assert(panel.handles.automatic.disabled)
	panel.fields.offset.text = "75"
	panel.fields.dv1.text = "5"
	panel._edit_node()
	assert(not panel.pending and feed.sent.back().command=="maneuver.cancel_preview")
	assert(panel.node_selector.get_item_text(0).contains("75.000") and panel.node_labels[0].text.contains("5.00000"))
	panel._reopen_window()
	assert(panel.quick and panel.selected_cell==cell)
	feed.frame.frame_sequence = 9
	feed.snapshot.emit()
	assert(panel.selected_cell.is_empty() and panel.preview_candidate.disabled)
	assert(not feed.sent.any(func(packet): return packet.command=="maneuver.commit"))
	check_recommendation(panel,feed,cell)
	panel.reset()
	assert(panel.handles==null)
	panel.open_manual("a","earth","earth",60.)
	check_handles(panel,feed)
	panel.reset()
	check_curve_confirmation(panel,feed)
	panel.reset()
	panel.queue_free()


func check_curve_confirmation(panel, feed) -> void:
	feed.timing.paused = true
	feed.info.maneuver_capabilities.burn_fit = ["auto"]
	panel.open_manual("a","earth","earth",60.)
	panel._append_node()
	panel.request_preview()
	assert(panel.pending and feed.sent.back().burn_fit.mode=="auto")
	var positions := [[0,0,0],[0,0,0]]
	var ideal := {"times_s":[0.,7200.],"tracks_m":{"a":positions,"earth":positions},"nodes":[]}
	var burns := []
	for node in panel.nodes:
		ideal.nodes.append({"node_id":node.id,"time_s":node.start_s,"body_id":"a",
			"plan_id":panel.submitted.id,"revision":panel.submitted.revision})
		burns.append({"id":node.id,"start_s":node.start_s-1.,"duration_s":2.,"isp_s":1200.,
			"thrust_curve":[{"thrust_n":120000.}],"direction":{"mode":"curve","vector":[1,0,0],
				"keys":[{"t_s":0.,"vector":[0,0,1]},{"t_s":2.,"vector":[0,-1,0]}]}})
	var fit := {"mode":"auto","plan":{"segments":burns},"ideal":ideal,"curve_iterations":3,
		"target_delta_v_m_s":2.,"delivered_delta_v_m_s":2.,"comparison_s":7200.,
		"position_error_m":0.,"velocity_error_m_s":0.}
	var result := {"complete":true,"times_s":ideal.times_s,"tracks_m":ideal.tracks_m,"nodes":[],"burn_fit":fit}
	panel._message({"request_id":panel.preview_id,"ok":true,"body_id":"a","edit_revision":panel.revision,
		"context_revision":panel.generation,"preview_token":"curve","preview":result})
	assert(panel.status.text.contains("余油或 Δv 预算") and panel.token=="curve")
	panel.ask_confirm()
	var shown: String = panel.confirmation.text
	assert(shown.count("点火 [0, 0, 1] → 关机 [0, -1, 0]")==2)
	assert(not shown.contains("惯性方向 [1, 0, 0]") and panel.commit_id.is_empty())
	panel.dialog.hide()


func check_recommendation(panel,feed,cell: Dictionary) -> void:
	panel.reset()
	feed.frame.pilot = ""
	panel.open_quick("a","b","earth")
	panel.fields.reserve.text = "80"
	panel.request_window()
	var count: int = feed.sent.size()
	assert(feed.sent.back().optimizer=={"time_weight":.5,"reserve_kg":80.})
	assert(panel.route_button.disabled and panel.preview_candidate.disabled)
	var candidate := cell.duplicate(true)
	candidate.departure_s = 120.
	candidate.segments[0].start_s = 120.
	candidate.constraint.reserve_kg = 80.
	candidate.revolutions = 1
	candidate.lambert_branch = 0
	var answer := {"status":"recommended","candidate":candidate,"time_weight":.5,"reserve_kg":80.,
		"remaining_kg":135.25,"saved_vs_earliest_kg":3.5,"earlier_vs_cheapest_s":100.}
	var spare := candidate.duplicate(true)
	spare.departure_s = 600.
	spare.segments[0].start_s = 600.
	answer.alternatives = [{"candidate":spare,"remaining_kg":130.}]
	var row := []
	for i in panel.plot.x_values.size():
		row.append(cell if i==0 else {"status":"budget"})
	feed.control({"request_id":panel.window_id,"progress":true,"cells":row})
	assert(panel.selected_cell.is_empty())
	feed.control({"request_id":panel.window_id,"complete":true,"optimization":answer})
	assert(panel.selected_cell==candidate and panel.plot.best(false)==cell)
	assert(not panel.route_button.disabled and panel.preview_candidate.disabled and panel.adopt_button.disabled)
	assert(panel.route_summary.text.contains("135.25") and panel.route_summary.text.contains("3.50"))
	assert(panel.route_summary.text.contains("绕行一圈"))
	assert(feed.sent.size()==count and not panel.pending and panel.token.is_empty())
	panel.plot.size = Vector2(480.,220.)
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.pressed = true
	click.position = panel.plot.recommendation_position()
	var left: Vector2 = panel.plot._cell(0,0).get_center()
	var right: Vector2 = panel.plot._cell(1,0).get_center()
	assert(click.position.is_equal_approx((left+right)*.5))
	panel._choose(cell)
	panel.plot._gui_input(click)
	assert(panel.selected_cell==candidate and not cell.constraint.has("reserve_kg"))

	# Manual choices made during the scan survive the final recommendation.
	feed.frame.pilot = "a"
	feed.frame.frame_sequence += 1
	feed.snapshot.emit()
	assert(panel.selected_cell.is_empty() and panel.route_button.disabled)
	panel.request_window()
	feed.control({"request_id":panel.window_id,"progress":true,"cells":row})
	panel._choose(cell)
	feed.control({"request_id":panel.window_id,"complete":true,"optimization":answer})
	assert(panel.selected_cell==cell and not panel.route_button.disabled)
	assert(panel._adopt() and not panel.constraint.has("reserve_kg"))
	panel._reopen_window()
	panel.route_button.pressed.emit()
	assert(panel._adopt() and panel.constraint.reserve_kg==80. and panel.nodes[0].start_s==120.)
	panel.request_preview()
	assert(feed.sent.back().command=="maneuver.preview" and feed.sent.back().constraint.reserve_kg==80.)
	panel.last_review = {"failures":["到达位置超差"]}
	panel._reopen_window()
	assert(panel.selected_cell.is_empty() and panel.plot.recommendation==spare and panel.token.is_empty())
	assert(panel.preview_candidate.disabled and not panel.route_button.disabled and not panel.pending)
	panel.route_button.pressed.emit()
	assert(panel._adopt() and panel.constraint.reserve_kg==80. and panel.nodes[0].start_s==600.)
	panel.last_review = {"failures":["到达位置超差"]}
	panel._reopen_window()
	assert(panel.selected_cell.is_empty() and panel.plot.recommendation.is_empty() and panel.route_button.disabled)
	panel.request_window()
	var stale: String = panel.window_id
	feed.frame.frame_sequence += 1
	feed.control({"request_id":stale,"complete":true,"optimization":answer})
	assert(panel.selected_cell.is_empty() and panel.plot.recommendation.is_empty())
	panel.request_window()
	feed.control({"request_id":stale,"complete":true,"optimization":answer})
	assert(panel.selected_cell.is_empty() and panel.route_button.disabled)
	feed.control({"request_id":panel.window_id,"complete":true,"optimization":{
		"status":"no_feasible","reason":"reserve","time_weight":.5,"reserve_kg":80.,"candidate":null}})
	assert(panel.route_summary.text.contains("保留量") and panel.route_button.disabled and panel.adopt_button.disabled)
	panel.request_window()
	feed.timing.paused = false
	feed.control({"request_id":panel.window_id,"complete":true,"optimization":answer})
	assert(panel.selected_cell.is_empty() and panel.route_button.disabled and not panel.route_summary.visible)
	feed.timing.paused = true
	panel.fields.reserve.text = "-1"
	count = feed.sent.size()
	panel.request_window()
	assert(feed.sent.size()==count and panel.status.text.contains("保留燃料"))
	panel.fields.reserve.text = "0"
	for choice in [1,2,3]:
		panel.preference.select(choice)
		panel.preference.item_selected.emit(choice)
		panel.request_window()
		if choice==3:
			assert(not feed.sent.back().has("optimizer"))
		else:
			assert(feed.sent.back().optimizer.time_weight==float(choice-1))
	panel.preference.select(0)
	panel.fields.vx.text = "1"
	panel._conditions_changed()
	panel.request_window()
	assert(not panel.route_row.visible and not feed.sent.back().has("optimizer"))
	for spec in [[5000.,false],[0.,true],[0.,false]]:
		panel._preset(spec[0],spec[1])
		panel.request_window()
		assert(not panel.route_row.visible and not feed.sent.back().has("optimizer"))
	assert(not feed.sent.any(func(packet): return packet.command=="maneuver.commit"))


func check_handles(panel, feed) -> void:
	var handles = panel.handles
	assert(handles.debounce.wait_time<=.1)
	assert(handles.labels==["R","T","N","T+"] and not handles.automatic.button_pressed)
	handles.bars.size = Vector2(455.,112.)
	var sent: int = feed.sent.size()
	panel.token = "old"
	panel.expected = panel.token
	panel.confirm_button.disabled = false
	assert(handles.begin_drag(0))
	handles.drag_pixels(-15.)
	assert(absf(handles.value(0)+10.)<1.e-9 and panel.nodes[0].direction.vector[0]==-10.)
	assert(panel.token.is_empty() and panel.expected.is_empty() and panel.confirm_button.disabled)
	handles.drag_pixels(15.,true)
	assert(absf(handles.value(0)+9.5)<1.e-9)
	handles.finish_drag(true)
	assert(handles.active_axis==-1 and handles.value(0)==0. and panel.nodes[0].delta_v_m_s==1.)
	assert(handles.begin_drag(3))
	handles.set_value(-1.)
	assert(panel.nodes[0].start_s==0.)
	handles.set_value(12.5)
	handles.finish_drag()
	assert(handles.debounce.is_stopped() and feed.sent.size()==sent)
	assert(panel.fields.offset.text=="12.5" and panel.node_labels[0].text.contains("12.500"))
	handles.zero_dv()
	assert(panel.nodes[0].delta_v_m_s==0. and panel.nodes[0].start_s==12.5)
	panel._change_frame("")
	handles = panel.handles
	assert(handles.labels==["X","Y","Z","T+"])
	handles.automatic.button_pressed = true
	assert(handles.begin_drag(2))
	handles.set_value(-25.)
	assert(feed.sent.size()==sent and handles.debounce.is_stopped())
	handles.finish_drag()
	assert(not handles.debounce.is_stopped())
	feed.frame.frame_sequence += 1
	handles._preview()
	assert(feed.sent.size()==sent)
	assert(handles.begin_drag(2))
	handles.set_value(18.)
	handles.finish_drag()
	handles._preview()
	handles._preview()
	assert(feed.sent.size()==sent+1 and feed.sent.back().command=="maneuver.preview")
	assert(feed.sent.back().plan.segments[0].direction.vector==[0.,0.,18.])
	feed.timing.paused = false
	assert(handles.begin_drag(1))
	handles.set_value(5.)
	handles.finish_drag()
	assert(handles.debounce.is_stopped() and feed.sent.back().command=="maneuver.cancel_preview")
	assert(not feed.sent.any(func(packet): return packet.command=="maneuver.commit"))


func check_plan_library() -> void:
	var feed := CapturedStream.new()
	feed.scene = "stress"
	feed.ready = true
	feed.info = {"stream_instance_id":"test","maneuver_capabilities":{"scene_frame":"ICRF","target_ids":["a"]}}
	feed.frame = {"frame_sequence":1,"pilot":"a","context_revision":2,"origin_revision":3}
	feed.timing = {"paused":true}
	feed.order = ["earth","a"]
	feed.bodies = {"earth":{"m":1},"a":{"tags":{"primary":"earth"}}}
	var panel := Planner.new()
	root.add_child(panel)
	panel.setup(feed)
	feed.info.context_revision = 0
	feed.control({"type":"maneuver_state","stream_instance_id":"test","context_revision":2,"crafts":[]})
	panel.open_manual("a","earth","earth")
	assert(panel.generation==2 and panel.generation==feed.request_basis().basis_context_revision)
	panel._change_kind(1)
	assert(panel.handles==null and panel.nodes[0].kind=="burn")
	panel.fields.duration.text = "20"
	panel.fields.thrust1.text = "150"
	panel._edit_node()
	panel.library.save_copy()
	var plan: Dictionary = feed.sent.back().plan
	assert(feed.sent.back().command=="maneuver.save" and plan.segments[0].thrust_curve[1]=={"t_s":20.,"thrust_n":150.})
	panel.library.send("maneuver.load",{"plan_id":plan.id})
	panel._message({"request_id":feed.sent.back().request_id,"plan":plan,"ok":true})
	assert(panel.token=="" and feed.sent.size()==2)
	var invalid := plan.duplicate(true)
	invalid.segments[0].direction.mode = "curve"
	panel.library.load_draft(invalid)
	assert(panel.nodes[0].direction.mode=="frame")
	check_advanced_plan(panel,feed,plan)
	feed.craft_status.a = {"status":"running","plan":plan}
	panel.library.begin_update()
	panel.request_preview()
	assert(feed.sent.back().replace_active and feed.sent.back().effective_time_s==10. and feed.sent.back().plan.revision==2)
	assert(feed.sent.back().plan.id==plan.id and feed.sent.back().plan.segments[0].id==plan.segments[0].id)
	panel._invalidate()
	panel.token = "checked"
	panel.expected = panel.token
	panel.confirm()
	assert(feed.sent.back().command=="maneuver.update")
	panel.commit_id = ""
	panel.library.ask_abort()
	feed.frame.frame_sequence = 2
	panel.library.confirm_abort()
	assert(feed.sent.back().command=="maneuver.update")
	panel.library.abort_prompt.hide()
	panel.library.ask_abort()
	panel.library.confirm_abort()
	assert(feed.sent.back().command=="maneuver.abort" and feed.sent.back().confirmed and feed.sent.back().basis_frame_sequence==2)
	# Calling the handler directly skips the real dialog's automatic hide.
	panel.library.abort_prompt.hide()
	panel.queue_free()


func check_advanced_plan(panel, feed, source: Dictionary) -> void:
	var copy := source.duplicate(true)
	var n: Dictionary = copy.segments[0]
	n.thrust_curve.insert(1,{"t_s":5.,"thrust_n":123.})
	n.direction = {"mode":"curve","frame":"VNB","reference_body_id":"earth",
		"keys":[{"t_s":0.,"vector":[0.,1.,0.]},{"t_s":20.,"vector":[1.,0.,0.]}]}
	panel.library.edit_document()
	var document = panel.library.document
	document.text.text = JSON.stringify(copy)
	document.confirmed.emit()
	assert(not document.visible and panel.library.advanced() and panel.handles==null)
	assert(panel.nodes[0].thrust_curve.size()==3 and panel.nodes[0].direction["keys"].size()==2)
	assert(feed.sent.size()==2 and panel.token.is_empty())
	panel.request_preview()
	assert(feed.sent.back().command=="maneuver.preview")
	assert(feed.sent.back().plan.segments[0].direction.frame=="VNB" and feed.sent.back().plan.segments[0].thrust_curve[1].thrust_n==123.)
	panel._invalidate()
	n.thrust_curve[1].t_s = -1.
	assert(not panel.library.apply_document(copy,panel.revision).is_empty())
	assert(panel.nodes[0].thrust_curve[1].t_s==5.)
	panel.library.load_draft(source)
	assert(not panel.library.advanced() and panel.nodes[0].direction.mode=="frame")


func exercise() -> void:
	check_plan_library()
	check_picker()
	check_origin()
	check_local_paths()
	check_background_lines()
	check_event_grid()
	check_rebasing()
	check_display_window()
	var track := {"stride":7,"a":PackedFloat64Array([0,0,0,0,1,0,0,10,15,0,0,2,0,0])}
	var tracks := {"ship":track}
	var event := {"time_s":5.,"left":{"ship":[[5.,0.,0.],[1.,0.,0.]]},"right":{"ship":[[5.,0.,0.],[2.,0.,0.]]}}
	Sampling.bind_events(tracks,[event])
	assert(Sampling.sample(track,5.,"left")[3] == 1.)
	assert(Sampling.sample(track,5.,"right")[3] == 2.)
	assert(Sampling.sample(track,6.)[0] == 7.)
	assert(Sampling.sample(track,13.).is_empty())
	var paths := Sampling.segments(tracks,"ship","",1.,0.)
	assert(paths.size() == 2 and paths[0].times[-1] == 5. and paths[1].times[0] == 5.)
	var project := func(p): return Vector2(p.x*10,p.y*10)
	var hits := Sampling.pick(paths,Vector2(70.,.5),project)
	assert(hits.size() == 1 and absf(hits[0].time-6.) < .01)
	tracks.other = {"stride":4,"a":PackedFloat64Array([0,0,0,0,5,10,0,0,10,0,0,0])}
	assert(Sampling.sample(tracks.other,3.).size() == 3)
	var crossing := Sampling.segments(tracks,"other","",1.,0.)
	var candidates := Sampling.pick(crossing,Vector2(70.,0.),project,{"id":"other","branch":"base","time":6.5})
	assert(candidates.size() == 2 and absf(candidates[0].time-6.5) < .02)
	tracks.other.gaps = [[0.,5.]]
	assert(Sampling.sample(tracks.other,3.).is_empty())
	var feed = Stream.new()
	feed.ready = true
	feed.timing = {"paused":true}
	feed.info = {"maneuver_capabilities":{"scene_frame":"ICRF","target_ids":["a","b"]}}
	feed.order = ["earth","a","b"]
	feed.bodies = {"earth":{"m":1},"a":{"m":0,"tags":{"primary":"earth"}},"b":{"m":0,"tags":{"primary":"earth"}}}
	var planner = Planner.new()
	root.add_child(planner)
	planner.setup(feed)
	planner.open_manual("a","earth","b",20.)
	assert(is_equal_approx(planner.handles.debounce.wait_time,.38))
	assert(planner.nodes[0].start_s == 20.)
	planner._append_node()
	assert(planner.nodes.size() == 2 and planner.nodes[0].id != planner.nodes[1].id)
	planner.open("a","b","earth","earth")
	planner._preset(.0000001,false)
	assert(planner.preset_name.text == "飞掠")
	planner._preset(0.,false)
	assert(planner.preset_name.text == "碰撞")
	planner._preset(0.,true)
	assert(planner.preset_name.text == "同速接触")
	planner.selected_cell = {"segments":[],"constraint":{}}
	planner._adopt()
	planner._manual()
	planner.request_preview()
	assert(planner.quick and feed.sequence == 0)
	planner.plot.configure([0.,10.,20.],[10.,20.])
	var buried := {"departure_s":0.,"arrival_s":5.,"status":"surface","periapsis_altitude_m":-40000.}
	for y in 2:
		planner.plot.add_cells([{"arrival_s":y*10.+10.,"status":"estimate","delta_v_m_s":2.-y},
				{"arrival_s":y*10.+10.,"status":"budget","delta_v_m_s":3.},buried])
	assert(planner.plot.best(true).arrival_s == 10. and planner.plot.best(false).arrival_s == 20.)
	planner._choose(buried)
	assert(planner.selected_cell.is_empty() and planner.hint.text.contains("-40.000 km"))
	await process_frame
	planner.close()
	assert(planner.nodes.size() == 2 and feed.sequence == 0)
	planner.reset()
	assert(planner.nodes.is_empty())
	await process_frame
	print("WINDOW_TEST_OK")
	quit()
