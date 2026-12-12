extends SceneTree

const Sampling = preload("res://flight/sampling.gd")
const Planner = preload("res://flight/planner.gd")
const Stream = preload("res://flight/stream.gd")
const Review = preload("res://flight/review.gd")


func _initialize() -> void:
	call_deferred("exercise")


func pair_packet(t: float) -> PackedByteArray:
	var header := {"type":"future_trails","origin_revision":1,"motion_revision":2,"context_revision":3,
		"trails":[{"idx":0,"count":2,"offset":0,"kind":"native"},{"idx":1,"count":2,"offset":2,"kind":"native"}],
		"pair_delta":{"ids":["ship","anchor"],"offset":4,"count":2}}
	var metadata := JSON.stringify(header).to_utf8_buffer()
	var start := (16+metadata.size()+7) & ~7
	var data := "CDE2FT2".to_ascii_buffer()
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
	model.live = true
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


func exercise() -> void:
	check_origin()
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
	feed.info = {"maneuver_capabilities":{"scene_frame":"ICRF"}}
	feed.order = ["earth","a","b"]
	feed.bodies = {"earth":{"m":1},"a":{"m":0,"tags":{}},"b":{"m":0}}
	var planner = Planner.new()
	root.add_child(planner)
	planner.setup(feed)
	planner.open_manual("a","earth","b",20.)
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
	planner.plot.configure([0.,10.],[10.,20.])
	for y in 2:
		planner.plot.add_cells([{"arrival_s":y*10.+10.,"status":"estimate","delta_v_m_s":2.-y},
				{"arrival_s":y*10.+10.,"status":"budget","delta_v_m_s":3.}])
	assert(planner.plot.best(true).arrival_s == 10. and planner.plot.best(false).arrival_s == 20.)
	await process_frame
	planner.close()
	assert(planner.nodes.size() == 2 and feed.sequence == 0)
	planner.reset()
	assert(planner.nodes.is_empty())
	await process_frame
	print("WINDOW_TEST_OK")
	quit()
