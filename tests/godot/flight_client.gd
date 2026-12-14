extends SceneTree
const Geo = preload("res://flight/geometry.gd")

var win
var failed := false


func _initialize():
	call_deferred("test")


func check(ok: bool, why: String):
	if not ok:
		push_error(why)
		failed = true


func until(condition: Callable, detail: String) -> bool:
	var end := Time.get_ticks_msec()+6000
	while not condition.call():
		if Time.get_ticks_msec()>end:
			check(false,detail)
			quit(1)
			return false
		await process_frame
	return true


func check_motion():
	var feed = preload("res://flight/stream.gd").new()
	feed.scene = "solar"
	feed.control({"type":"init","stream_instance_id":"motion","units":{"position":"m"},
		"bodies":[{"idx":0,"id":"earth"},{"idx":1,"id":"ship"}]})
	feed.control({"type":"runtime_timing","paused":false,"time_scale":1.})
	var au := 149597870700.
	var first := PackedFloat64Array([au,0,0,29000,0,0, au+.001,2,0,29000,0,0])
	var second := PackedFloat64Array([au+1450,0,0,29000,0,0, au+1450.001,2.0025,0,29000,.1,0])
	var packet := {"type":"state","stream_instance_id":"motion","frame_sequence":1,"t":1.,
		"motion_revision":0,"attitudes":{"ship":{"q":[0,0,0,1]}}}
	feed.accept(packet,first,true,1000000)
	var next := packet.duplicate(true)
	next.t = 1.05
	next.frame_sequence = 2
	next.attitudes.ship.q = [0,0,sin(.1),cos(.1)]
	feed.accept(next,second,true,1050000)
	check(feed.motion.advance(1091667),"presentation did not move between KIN1 frames")
	var t: float = feed.display_clock-1.
	check(absf(t-.025)<1e-6,"presentation clock outside bracket")
	var p: Vector3 = feed.display_relative("ship","earth")
	check(absf(p.y-(2.+t*t))<2e-7 and absf(p.x-.001)<2e-5,"display lost FP64 relative position")
	check(absf(feed.display_relative("ship","earth",true).y-2.*t)<1e-7,"display derivative mismatch")
	var q: Quaternion = feed.motion.attitude("ship",Quaternion.IDENTITY)
	check(absf(q.get_angle()-.1)<1e-5,"display attitude out of step with position")
	feed.control({"type":"flight.event","event":{"kind":"contact","shapes":["surface","hull"]},"stream_instance_id":"motion"})
	check(not feed.pending_cut and not feed.timing.paused and feed.motion.samples.size()==2,"event-only contact disrupted motion")
	check(feed.clock==1.05 and feed.rows==second and feed.relative("ship","earth").y>p.y,"presentation mutated the live state")
	check(feed.display_relative("earth","ship").is_equal_approx(-p),"reference switched to a different display time")
	feed.control({"type":"runtime_timing","paused":true,"time_scale":1.})
	check(feed.display_clock==feed.clock and feed.display_rows==second,"pause retained a delayed frame")
	feed.control({"type":"runtime_timing","paused":false,"time_scale":1.})
	feed.accept(next,second,true,1200000)
	var jump := next.duplicate(true)
	jump.frame_sequence = 3
	jump.motion_revision = 1
	jump.t = 1.1
	feed.tracks = {"ship":{"a":PackedFloat64Array([1.,2.,3.,4.]),"stride":4}}
	feed.accept(jump,first,true,1250000)
	check(feed.frame.trajectory_break and feed.display_rows==first and feed.tracks.is_empty(),"maneuver revision was smoothed or kept an old forecast")
	feed.accept(next,second,true,1251000)
	check(feed.clock==1.1 and feed.rows==first,"stale local KIN1 replaced a new state")
	feed.control({"type":"flight.event","event":{"kind":"locked"},"stream_instance_id":"motion"})
	jump = jump.duplicate(true)
	jump.t = 1.15
	jump.frame_sequence = 4
	jump.context_revision = 2
	jump.motion_revision = 2
	feed.control({"type":"maneuver_state","stream_instance_id":"motion","context_revision":2,"motion_revision":2})
	feed.control({"type":"future_trails","trails":[{"idx":1,"points":[[1.15,2.,0.,0.]]}]})
	feed.accept(jump,second,true,1300000)
	check(feed.frame.trajectory_break and feed.display_rows==second and feed.tracks.has("ship"),"lock event interpolated or dropped a fresh forecast")
	for i in range(1,21):
		var state := jump.duplicate(true)
		state.frame_sequence += i
		state.t += .05*i
		feed.accept(state,first,true,1300000+i*50000)
	check(feed.motion.samples.size()<=8,"unbounded display queue")
	feed.motion.advance(3000000)
	check(feed.display_clock==feed.clock and feed.display_rows==first,"display extrapolated beyond newest frame")
	feed.clear_state()
	check(feed.display_rows.is_empty() and feed.motion.samples.is_empty(),"local presentation leaked across sessions")


func check_timeline():
	var feed = win.feed
	var model = win.model
	var line = win.timeline
	var start: float = feed.clock
	var horizon: float = model.horizon
	var sequence: int = feed.sequence
	model.horizon = 600.
	for epoch in [20.,300000000.125]:
		feed.clock = epoch
		line.pin(epoch+150.,"left","base")
		check(line.slider.min_value==0. and line.slider.max_value==600. and line.slider.ratio==.25,"timeline collapsed onto an absolute epoch")
		line.slider.drag_started.emit()
		feed.clock += 1.
		line.update()
		line.slider.value = 153.25
		line.slider.drag_ended.emit(true)
		check(model.review.time()==epoch+153.25,"timeline changed the drag origin")
		line.update()
		check(line.slider.value==152.25,"timeline did not follow the advancing clock")
	feed.clock = start
	model.horizon = horizon
	line.current()
	check(feed.sequence==sequence and feed.request_basis().is_empty(),"shared read-only time cursor issued commands")


func check_stress_catalogue():
	var model = preload("res://flight/model.gd").new()
	model.session.source = model.Session.Source.LOCAL
	var feed = model.feed
	feed.scene = "custom-deployment"
	var bodies := [{"idx":0,"id":"earth","m":1.,"r":6371000.}]
	var ids := []
	var rows := PackedFloat64Array([0,0,0,0,0,0])
	var attitudes := {}
	var fuel := {}
	for index in range(1,2001):
		var id := "SC-%02d"%index
		ids.append(id)
		bodies.append({"idx":index,"id":id,"r":5.5,"tags":{"dynamic":true,"primary":"earth"}})
		rows.append_array(PackedFloat64Array([7000000.,index*200.,0,0,7500.,0]))
		attitudes[id] = {"q":[0,0,0,1]}
		fuel[id] = 100.
	feed.control({"type":"init","stream_instance_id":"fleet","units":{"position":"m"},"bodies":bodies,"G":3.986e14,
		"maneuver_capabilities":{"target_ids":ids},"scene":{"fleet":true,"reference":"earth"}})
	feed.control({"type":"runtime_timing","paused":false,"time_scale":1.})
	var packet := {"type":"state","stream_instance_id":"fleet","frame_sequence":1,
		"t":0.,"attitudes":attitudes,"fuel":fuel}
	feed.accept(packet,rows,true,1000000)
	check(model.fleet and model.ship_ids.size()==2000 and model.world_ids==["earth"],"fleet catalogue")
	var newer := {"type":"state","stream_instance_id":"fleet","frame_sequence":2,"t":.05,"metadata_delta":true,
		"attitudes":{"SC-01":{"q":[0,0,sin(.1),cos(.1)]}},"fuel":{"SC-1999":99.}}
	feed.accept(newer,rows,true,1050000)
	check(feed.frame.attitudes.size()==2000 and feed.frame.fuel.size()==2000 and feed.frame.fuel["SC-1999"]==99.,"delta lost unmoved ships or fuel")
	check(feed.frame.attitudes["SC-01"].q[2]>0. and attitudes["SC-01"].q[2]==0. and fuel["SC-1999"]==100.,"delta mutated baseline")
	check(feed.motion.advance(1091667) and absf(feed.motion.attitude("SC-01",Quaternion.IDENTITY).get_angle()-.1)<.00001,"delta altered prior pose")
	newer = newer.duplicate()
	newer.frame_sequence = 3
	newer.t = .1
	newer.attitudes = {}
	newer.fuel = {}
	feed.accept(newer,rows,true,1100000)
	check(feed.frame.attitudes["SC-01"].q[2]>0. and feed.frame.fuel["SC-1999"]==99.,"empty delta reset previous values")
	feed.accept(packet,rows,true,1110000)
	check(feed.frame.frame_sequence==3,"old frame replaced merged state")
	model.role("pilot","SC-2000")
	model.role("target","SC-1999")
	model.role("select","SC-1998")
	model.role("reference","SC-1997")
	for i in range(1,27):
		model.role("track","SC-%02d"%i)
	var watch: Array = model.forecast_ids("SC-1996")
	check(model.pilot=="SC-2000" and model.review.watched.size()==16 and watch.size()==16,"overflowing forecast budget")
	for id in ["SC-2000","SC-1999","SC-1998","SC-1997","SC-1996","SC-26"]:
		check(watch.has(id),"missing priority ship "+id)
	var chart = preload("res://flight/chart.gd").new()
	root.add_child(chart)
	chart.size = Vector2(1280.,720.)
	chart.frame_pair = true
	chart.model = model
	check(chart.guides.display==chart.guides.Display.OFF,"osculating ellipses enabled by default")
	chart.guides.display = chart.guides.Display.ALL
	chart.present(model,Basis.IDENTITY,chart.pair_extent(),Vector2.ZERO,"",1.)
	check(chart.own.visible and chart.target.visible and chart.pool.is_empty(),"200 m pair not framed")
	check(chart.guides.visible_count==0,"orbital guides intruded into docking")
	check(absf(chart.self_point.distance_to(chart.other_point)-200.)<.001,"pair display baseline")
	chart.present(model,Basis.IDENTITY,2e7,Vector2.ZERO,"",1.)
	check(chart.labels.size()>=2000 and chart.guides.visible_count==2000,"zoom out of a framed pair lost the fleet")
	chart.frame_pair = false
	chart.present(model,Basis.IDENTITY,2e6,Vector2.ZERO,"SC-2000",1.)
	check(chart.labels.has("SC-01") and chart.labels.has("SC-2000") and chart.labels.size()>=2000,"map dropped visible ships")
	check(chart.pool.size()<=chart.MAX_MODELS,"unbounded ship meshes")
	check(chart.guides.visible_count==2000 and chart.guides.batches.size()==1,"missing instanced background orbits")
	check(chart.pick_paths.is_empty(),"osculating guides exposed fake forecast samples")
	chart.guides.display = 1
	chart.present(model,Basis.IDENTITY,2e7,Vector2.ZERO,"earth",1.)
	check(chart.guides.visible_count==18,"unexpected focus guide set")
	chart.guides.display = 2
	chart.present(model,Basis.IDENTITY,2e7,Vector2.ZERO,"earth",1.)
	check(chart.guides.visible_count==0,"disabled orbital guides remained visible")
	# A late roster entry must keep its mesh when a dense foreground has
	# already filled the pool. One selected ship lies beyond the local layer.
	var original: PackedFloat64Array = feed.rows
	var packed := original.duplicate()
	for i in range(1,2001):
		packed[i*6+1] = float(i%40)-20.
	packed[1998*6+2] = -2500.
	feed.motion.clear()
	feed.rows = packed
	chart.present(model,Basis.IDENTITY,100.,Vector2.ZERO,"SC-1997",1.)
	check(chart.used==chart.MAX_MODELS and chart.pool.size()==chart.MAX_MODELS,"fleet mesh budget")
	check(chart.labels["SC-1997"].radius>2. and chart.labels["SC-1998"].radius>2.,"focused or selected ship dropped from dense fleet")
	var distant: Node3D = chart.pool[0]
	check(-distant.position.z>chart.FAR_LAYER and -distant.position.z<chart.camera.far,"distant model outside frustum")
	var projected: float = distant.basis.z.length()*chart.ARM*chart.pixels/-distant.position.z
	check(is_equal_approx(projected,chart.labels["SC-1998"].radius),"far model changed angular size")
	feed.rows = original
	var orbit := preload("res://flight/orbit_guides.gd")
	var circular = orbit.ellipse(Vector3(8,0,0),Vector3(0,2,0),32,1.)
	check((circular*Vector3.RIGHT).is_equal_approx(Vector3(8,0,0)),"bad circular radius")
	var eccentric = orbit.ellipse(Vector3(8,0,0),Vector3(0,0,2.5),32,1.)
	check((eccentric*Vector3.RIGHT).distance_to(Vector3(8,0,0))<.0001,"guide missed periapsis")
	check(orbit.ellipse(Vector3(8,0,0),Vector3(0,3,0),32,1.).basis.x.is_zero_approx(),"closed escape trajectory")
	check_selection_tracks(model,chart)
	chart.queue_free()
	var history = model.review
	for i in 260:
		feed.clock = float(i)+1.
		history.remember(feed)
	check(history.frames.size()==240 and history.frames.back().slots["SC-2000"]==2000,"unbounded large roster history")
	feed.clear_state()
	check(history.frames.back().slots.has("SC-2000"),"clearing current topology mutated history slots")


func check_selection_tracks(model, chart):
	var feed = model.feed
	var review = model.review
	var pinned: Array = review.watched.keys()
	model.role("reference","earth")
	model.role("select","SC-01")
	check(review.watched.keys()==pinned and not pinned.has("SC-01"),"fleet selection pinned a track")
	check(not review.groups.any(func(g): return g.branch=="base"),"missing forecast invented a path")
	feed.tracks = {"earth":{"stride":7,"a":PackedFloat64Array([0,0,0,0,0,0,0,20,0,0,0,0,0,0])}}
	for id in ["SC-01","SC-2000"]:
		var y: float = feed.rows[feed.slots[id]*6+1]
		feed.tracks[id] = {"stride":7,"a":PackedFloat64Array([0,7e6,y,0,0,7500,0,20,7e6,y+15e4,0,0,7500,0])}
	feed.forecast_changed.emit()
	review.refresh_history(model)
	chart.present(model,Basis.IDENTITY,2e6,Vector2.ZERO,"SC-01",1.)
	check(chart.pick_paths.size()==2 and review.groups.any(func(g): return g.id==model.pilot and g.branch=="base"),"missing pilot or temporary forecast")
	var mouse: Vector2 = chart.anchor(Vector3(0.,75000.,0.))
	var hits := preload("res://flight/sampling.gd").pick(chart.pick_paths,mouse,chart.anchor)
	check(hits.size()==1 and hits[0].id=="SC-01" and absf(hits[0].time-10.)<.01,"selected FT2 track not pickable")
	model.role("select","SC-2000")
	check(not review.groups.any(func(g): return g.id=="SC-01"),"selection left a stale trajectory")
	check(review.groups.filter(func(g): return g.branch=="base").size()==1,"duplicate pilot path")
	model.role("select","SC-01")
	check(review.groups.any(func(g): return g.branch=="base" and g.id=="SC-01"),"cached selection not redrawn")
	model.role("track","SC-01")
	model.role("select","")
	check(review.watched.has("SC-01") and review.groups.any(func(g): return g.id=="SC-01"),"lost explicit track")
	model.role("select","SC-01")
	model.role("track","SC-01")
	check(not review.watched.has("SC-01") and not review.groups.any(func(g): return g.id=="SC-01"),"uncheck left a visible selection")


func check_practice():
	var model = preload("res://flight/model.gd").new()
	check(model.body().is_finite() and model.tip().z>0. and not model.example.future.is_empty(),"standalone geometry missing")
	var scene := {"reference":"earth","practice":{
		"node_s":750.,"delta_v_m_s":45.,"burn_deg":[-20.,17.],"attitude_deg":[21.,3.,41.],
		"center_m":[.1,.2,7.],"velocity_m_s":[0.,.004,-.002],"angles_deg":[1.,2.,3.],"step_m":.001}}
	model.configure_practice(scene)
	var initial := Geo.pose(Geo.orbit(750.),21.,3.,41.)
	check(model.offset==750. and model.delta==45. and model.previous_ref=="earth","tutorial node or reference ignored")
	check(model.burn.is_equal_approx(-Geo.pose(Basis.IDENTITY,-20.,17.).z),"tutorial RTN direction ignored")
	check(model.body().is_equal_approx(initial),"tutorial orientation did not account for initial port angles")
	check((model.port_origin+model.port_frame*model.center).is_equal_approx(Geo.orbit(0.).x*Geo.RADIUS),"tutorial origin moved")
	scene.practice.center_m[0] = 4.
	model.center = Vector3.ZERO
	model.velocity = Vector3.ZERO
	model.angles = Vector3.ZERO
	model.step = 1.
	model.elapsed = 80.
	model.playing = true
	model.port_view = true
	model.offset = 21.
	model.delta = 11.
	model.burn = Vector3.RIGHT
	model.practice_reference("moon")
	model.reset_practice()
	check(model.center==Vector3(.1,.2,7.) and model.velocity==Vector3(0.,.004,-.002),"tutorial reset lost deployment")
	check(model.angles==Vector3(1.,2.,3.) and model.body().is_equal_approx(initial),"tutorial reset moved the port frame")
	check(model.step==.001 and not model.playing and model.elapsed==0. and not model.port_view,"tutorial reset lost controls")
	check(model.offset==21. and model.delta==11. and model.burn==Vector3.RIGHT and model.previous_ref=="moon","tutorial reset discarded orbit edits")
	model.session.source = model.Session.Source.SHARED
	model.configure_practice(scene)
	check(model.offset==21. and model.burn==Vector3.RIGHT,"tutorial changed a live draft")


func check_scale(model, field):
	var chart = field.near
	var saved_cam: Basis = field.camera
	var saved_pose: Basis = model.body()
	var saved_port: Vector3 = model.tip()
	check(model.solar.objects.has("sun") and model.solar.objects.has("neptune_barycenter"),"DE440 practice snapshot")
	check(field.span>1e13 and chart.labels.has("@own"),"initial full-system frame")
	field.magnify(1.2)
	check(field.goal<field.span,"scroll did not target a smaller visible height")
	field.go_to("pair")
	var last: float = field.span
	var heights := []
	for i in 240:
		field._process(1.0/60.0)
		check(field.span<=last and field.span>0.0,"zoom is not monotone")
		last = field.span
		heights.append(field.span)
		if field.span==field.goal:
			break
	check(heights.size()>70 and field.span<32 and not model.docking and not model.sky_open,"zoom must not switch tools")
	check(chart.own.visible and chart.target.visible,"missing close-range models")
	check(saved_pose.is_equal_approx(model.body()) and saved_cam.is_equal_approx(field.camera) and saved_port==model.tip(),"zoom changed attitude or local coordinates")
	check(chart.own.basis.orthonormalized().is_equal_approx(field.miniature.own.basis.orthonormalized()),"miniature uses another pose")
	field.turn(Vector2(43,-29))
	check(field.miniature.camera.basis.is_equal_approx(model.body()),"tail view must remain ship-relative")
	var nominal: Vector3 = chart.own.to_global(Vector3.FORWARD*5.5)
	check(nominal.distance_to(chart.camera_position(model.port_frame*model.tip()))<.0003,"ship nose does not end on the logical port")
	field.go_to("orbit")
	for i in 180:
		field._process(1.0/60.0)
	check(not model.docking and not model.sky_open and field.span==field.goal,"return to orbit")
	field.snap(Vector3(0,1,.15).normalized())
	var moon: Vector3 = chart.camera_position(chart.reference_point)
	var ray := moon.normalized()
	var diameter: float = chart.unit_scale*model.solar.objects.moon.r*2
	check(not chart.visible_point(moon+ray*diameter),"back-side marker leaks")
	check(chart.visible_point(moon-ray*diameter),"front-side marker clipped")
	var sphere = chart.shapes.moon
	check(sphere.mesh is SphereMesh and not chart.stroke.no_depth_test,"missing opaque depth geometry")
	var world_axes = sphere.basis.orthonormalized()
	field.snap(Vector3(0,-1,.15).normalized())
	check(world_axes.is_equal_approx(sphere.basis.orthonormalized()),"globe rotates with camera")
	check(chart.camera.basis.is_equal_approx(field.camera),"globe view did not turn")
	field.go_to("all")
	for i in 180:
		field._process(1.0/60.0)
	check(field.span==field.goal and field.span>1e13 and model.tip()==saved_port,"roundtrip zoom")


func check_rotating_frame():
	var m = preload("res://flight/model.gd").new()
	var f = m.feed
	f.slots = {"earth":0,"P":1,"A":2}
	f.ready = true
	f.tracks = {}
	var rate := sqrt(3.98600408824e14/pow(7.e6,3))
	for id in f.slots:
		var data := PackedFloat64Array()
		var r := 7.e6 if id!="earth" else 0.
		for t in [0.,600.,1200.,1800.]:
			var phase: float = t*rate+(.002 if id=="A" else 0.)
			data.append_array(PackedFloat64Array([t,r*cos(phase),r*sin(phase),0.,-r*rate*sin(phase),r*rate*cos(phase),0.]))
		f.tracks[id] = {"a":data,"stride":7}
	var plot = m.plot
	plot.anchor = "P"
	plot.primary = "earth"
	plot.rotating = true
	var first: PackedFloat64Array = plot.sample(m,"A",0.,"left","base")
	for t in [600.,1200.,1800.]:
		var p: PackedFloat64Array = plot.sample(m,"A",t,"left","base")
		check(absf(p[1]-first[1])<1.e-7 and absf(p[0]-first[0])<1.e-7 and absf(p[1]-14000.)<.1,"used a single RTN basis for a full orbit")
	plot.rotating = false
	check(absf(plot.sample(m,"A",1800.,"left","base")[0]-first[0])>10000.,"fixed axes still rotate")
	plot.rotating = true
	m.review.draft = f.tracks.duplicate(true)
	m.review.draft.P.a[1] += 15.
	check(plot.sample(m,"P",0.,"left","draft")[0]==15.,"draft subtracted its own origin")
	f.tracks.earth.gaps = [[600.,1200.]]
	check(plot.sample(m,"A",900.,"right","base").is_empty(),"missing primary was interpolated")
	m.review.add_relative(m,"A","base")
	check(m.review.groups.size()==2,"did not split a primary gap")
	f.tracks.earth.erase("gaps")
	f.tracks.P.a[5] = 0.
	check(plot.sample(m,"A",0.,"left","base").is_empty(),"degenerate RTN frame silently changed axes")
	var q: PackedFloat64Array = plot.components(PackedFloat64Array([1.,0.,0.,0.,1.,0.]),PackedFloat64Array([0.,0.,12000.]))
	check(q[0]==0. and q[1]==0. and q[2]==12000.,"projection overlap lost height")


func check_burn_displacement():
	var estimate = preload("res://flight/impulse_envelope.gd").new()
	check(estimate.configure(1000.,200.,1000./9.80665,1000.,10.,10.),"finite burn configuration")
	# Exhaust speed 1000 m/s, one kilogram per second. Validate by
	# independent midpoint quadrature of the time-weighted acceleration.
	for t in [0.,.001,5.,10.,20.,600.]:
		var dt: float = minf(t,10.)/1000.
		var expected := 0.
		for i in 1000:
			var u := (i+.5)*dt
			expected += (t-u)*dt*1000./(1000.-u)
		check(absf(estimate.radius_at(t)-expected)<1.e-6,"wrong accelerating or coasting displacement")
	check(estimate.radius_at(5.)<13. and estimate.radius_at(5.)>12.5,"acceleration changed too early or stayed constant")
	check(not estimate.configure(1000.,.1,1000./9.80665,1000.,10.),"fuel overrun accepted")
	check(estimate.configure(1000.,200.,1000./9.80665,1000.,10.),"unfitted burn")
	check(absf(estimate.radius_at(80.)-estimate.radius_at(70.)-100.)<1.e-7,"wrong cutoff speed")
	var tide = estimate.tide
	var m = preload("res://flight/model.gd").new()
	m.feed.bodies = {"A":{"tags":{"dry_mass_kg":900.,"isp_s":1000./9.80665,"thrust_n":1000.}}}
	m.feed.frame = {"fuel":{"A":100.},"attitudes":{"A":{}}}
	check(estimate.capacity(m,"A") and absf(estimate.accel-1.)<.00001 and absf(estimate.burn_s-100.)<.00001,"coasting ship capacity")
	var full: float = estimate.radius_at(60.)
	m.feed.frame.pilot_performance = {"body_id":"A","max_acceleration_m_s2":.5,"remaining_delta_v_m_s":5.,"full_thrust_duration_s":150.}
	check(estimate.capacity(m,"A") and estimate.accel==.5 and estimate.burn_s<10. and estimate.radius_at(60.)<full*.2,"live delta-v or acceleration limit ignored")
	check(absf(estimate.radius_at(60.)-estimate.radius_at(50.)-50.)<.00001,"delta-v did not saturate")
	m.feed.frame.pilot_performance.body_id = "B"
	check(estimate.capacity(m,"A") and is_equal_approx(full,estimate.radius_at(60.)),"borrowed another ship's performance")
	m.feed.frame.fuel.A = 0.
	check(not estimate.capacity(m,"A"),"empty ship retained propulsion")
	m.feed.frame.fuel.A = 100.
	m.feed.bodies.A.tags.thrust_n = null
	check(not estimate.capacity(m,"A"),"unpowered ship retained propulsion")
	m.feed.bodies.A.tags.thrust_n = 1000.
	m.feed.frame.attitudes.A.locked_to = "B"
	check(not estimate.capacity(m,"A"),"locked ship retained independent range")
	var matrix: Basis = tide.gradient(Vector3(2.,0.,0.),8.)
	check(matrix.x==Vector3(2,0,0) and matrix.y==-Vector3.UP and matrix.z==-Vector3.BACK,"wrong tidal axes")


func check_approach_profile():
	# P defines the plane. B travels beside A on a different time grid.
	# A reaches Z = 0 at 4.5 s, when B is 3 m away and P is over 22 m away.
	var m = preload("res://flight/model.gd").new()
	m.pilot = "A"
	m.partner = "B"
	m.ships = {"A":true,"B":true}
	m.feed.ready = true
	m.feed.metric = true
	m.feed.slots = {"P":0,"A":1,"B":2}
	m.feed.tracks = {
		"P":{"stride":4,"a":PackedFloat64Array([0,0,0,0, 10,0,0,0])},
		"A":{"stride":4,"a":PackedFloat64Array([0,0,3,-180, 2,10,3,-100, 10,50,3,220])},
		"B":{"stride":4,"a":PackedFloat64Array([0,0,0,0, 6,30,0,0, 10,50,0,0])},
	}
	m.plot.choose(m,"P")
	m.plot.plane_offset = 100.
	var profile = preload("res://flight/approach_profile.gd").new()
	m.review.rebuild(m)
	profile.rebuild(m)
	profile.slice_from(0.)
	var near: Dictionary = profile.closest
	check(not near.is_empty() and absf(near.time-4.5)<.001 and absf(near.distance-3.)<.001,
			"closest approach must use the simultaneous A/B positions between knots")
	check(profile.tint(3.)==profile.NEAR and profile.tint(profile.farthest)==profile.FAR and
			profile.tint(lerpf(3.,profile.farthest,.18)).is_equal_approx(profile.WARM),"distance colours out of order")
	check(profile.crossings.size()==1 and profile.crossings[0].rising and absf(profile.crossings[0].time-7.)<.001
			and profile.crossings[0].point.distance_to(Vector3(35,3,100))<.001,"wrong +100 m crossing")
	profile.slice_from(8.)
	check(profile.crossings.is_empty() and not profile.closest.is_empty() and profile.closest.time>=8.,
			"elapsed crossings or minimum retained")
	m.plot.plane_offset = -100.
	profile.rebuild(m)
	profile.slice_from(0.)
	check(profile.crossings.size()==1 and absf(profile.crossings[0].time-2.)<.001,"duplicate or missing crossing exactly at a knot")
	m.review.draft = m.feed.tracks.duplicate(true)
	m.review.draft.A.a = PackedFloat64Array([0,0,5,180, 10,50,5,-220])
	m.review.rebuild(m)
	profile.rebuild(m)
	profile.slice_from(0.)
	check(profile.crossings.size()==1 and not profile.crossings[0].rising and profile.crossings[0].branch=="draft"
			and absf(profile.crossings[0].time-7.)<.001,"draft descent mixed with original ascent")
	check(profile.closest.get("branch")=="draft" and absf(profile.closest.distance-5.)<.001,"draft used the original minimum")
	m.review.draft = {}
	m.plot.plane_offset = 0.
	# Touch Z = 0 at a knot, then change sides only across a missing interval.
	m.feed.tracks.A.a = PackedFloat64Array([0,0,3,10, 2,10,3,0, 4,20,3,10, 6,30,3,-10, 10,50,3,-20])
	m.feed.tracks.A.gaps = [[4.,6.]]
	m.review.rebuild(m)
	profile.rebuild(m)
	profile.slice_from(0.)
	check(profile.crossings.is_empty(),"a tangency or a gap created a false crossing")


func check_period_display():
	var f = preload("res://flight/stream.gd").new()
	var window = preload("res://flight/orbit_window.gd").new()
	var times := PackedFloat64Array()
	var reference := PackedFloat64Array()
	for i in 81:
		var angle := i*TAU/32.
		var dt := float(i*i)
		var radius := 100.+i*.15
		times.append_array(PackedFloat64Array([dt,radius*cos(angle),radius*sin(angle),0]))
		reference.append_array(PackedFloat64Array([dt,0,0,0]))
	f.tracks = {"A":{"a":times,"stride":4},"P":{"a":reference,"stride":4}}
	window.configure("A","P",2)
	window.sync(f)
	check(absf(window.end-4096.)<.002,"period window ignored time-varying angular speed")
	f.clock = 25.
	window.sync(f)
	check(absf(window.end-4761.)<.002,"period window did not follow the clock")
	f.tracks.P.gaps = [[1024.,1089.]]
	f.forecast_revision += 1
	window.sync(f)
	check(window.completed<1. and window.end<=1024.,"period window crossed a forecast gap")
	var spec := {"a":"P","b":"A","x":.5,"y":sqrt(.75)}
	var virtual := preload("res://flight/sampling.gd").with_point(f.tracks,"L4",{"L4":spec})
	check(preload("res://flight/sampling.gd").sample(virtual.L4,5.).is_empty(),"invented orbital plane without velocities")


func test():
	check_period_display()
	check_burn_displacement()
	check_rotating_frame()
	check_approach_profile()
	check_motion()
	check_stress_catalogue()
	check_practice()
	win = load("res://flight/main.tscn").instantiate()
	root.add_child(win)
	var model = win.model
	var feed = model.feed
	await process_frame
	check(win.menu.visible and not feed.socket,"menu started a session")
	for dims in [Vector2i(960,540),Vector2i(1280,720),Vector2i(2560,1440),Vector2i(3440,1440),Vector2i(3840,2160)]:
		var logical: Vector2i = win.canvas_for(dims)
		check(logical.x>=1189 and logical.y>=679 and absf(float(logical.x)/logical.y-float(dims.x)/dims.y)<.005,"bad UI scale")
	check(win.canvas_for(Vector2i(3840,2160)).x<2000,"4K UI too small")
	win.enter("tutorial")
	await process_frame
	check(model.offset==1620. and model.delta==110. and model.center==Vector3(.016,-.01,6.32),"menu ignored tutorial.json")
	check_scale(model,win.field)
	await process_frame
	var draft: Vector3 = model.burn
	var orientation: Basis = model.body()
	win.set_layer("sky",true)
	for x in [-1,0,1]:
		for y in [-1,0,1]:
			for z in [-1,0,1]:
				var dir := Vector3(x,y,z)
				if dir.length_squared()>0:
					win.field.snap(dir.normalized())
					check(win.field.camera.z.is_equal_approx(model.axes()*dir.normalized()),"cube orientation")
	check(model.body()==orientation and model.burn==draft,"camera changed a command")
	win.align_ship()
	check((-model.body().z).is_equal_approx(model.burn_world()),"single alignment")
	model.practice_reference("earth")
	check(model.burn==draft,"display reference changed RTN draft")
	win.set_layer("dock",true)
	win.field.go_to("pair")
	win.exercise_reset()
	check(model.angles==Vector3(1.35,-.8,8.) and model.velocity==Vector3(-.002,.001,-.01),"menu reset ignored tutorial.json")
	model.step = .001
	var old_tip: Vector3 = model.tip()
	win.translate_ship(Vector3.RIGHT)
	check(absf(model.tip().x-old_tip.x-.001)<1e-6,"millimetre adjustment")
	model.angles = Vector3.ZERO
	model.center = Vector3(0,0,5.51)
	model.velocity = Vector3(0,0,-.002)
	model.playing = true
	model.advance(6.0)
	check(not model.playing and absf(model.tip().z)<1e-6,"plane overshoot")
	win.return_menu()
	check(not model.live and not model.playing and feed.url.is_empty(),"tutorial cleanup")
	win.enter("live")
	check(win.menu.visible and not model.live and not feed.socket,"shared mode accepted a missing port")
	await win.ask_live()
	var prompt = win.get_children().filter(func(c): return c is ConfirmationDialog and c.title=="连接共享实况")
	check(prompt.size()==1,"live service discovery failed")
	prompt[0].confirmed.emit()
	await process_frame
	check(not is_instance_valid(prompt[0]),"confirmation leaked")
	check(model.offset==0. and model.delta==20. and model.burn==Vector3.UP,"live draft inherited tutorial settings")
	if not await until(func(): return feed.ready and feed.tracks.size()==3 and feed.clock==20.0,"waiting for gateway socket"):
		return
	check_timeline()
	var form := preload("res://flight/spawn_dialog.gd").new()
	win.add_child(form)
	form.setup(win,"earth",3.986e14)
	form.fields.distance.value = 7000.
	var orbit := form.packet()
	check(orbit.x==7000000. and absf(orbit.vy-sqrt(3.986e14/7.e6))<1.e-9,"circular SI injection")
	form.fields.ecc.value = .1
	check(form.packet().is_empty(),"accepted a periapsis inside Earth")
	form.fields.distance.value = 8000.
	form.fields.raan.value = 90.
	form.fields.inc.value = 90.
	orbit = form.packet()
	check(absf(orbit.y-7200000.)<1.e-6 and absf(orbit.vz-sqrt(3.986e14*1.1/7.2e6))<1.e-9,"elliptic injection at a rotated ascending node")
	form.fields.ecc.value = 1.
	check(form.packet().is_empty(),"accepted a parabolic orbit")
	const Elements = preload("res://flight/orbital_elements.gd")
	var next := Elements.state(3.986e14,0.,7.e6,0.,0.,0.,90.,90.,PI*sqrt(pow(7.e6,3)/3.986e14))
	check(absf(next.x-7.e6)<1.e-6 and absf(next.y)<1.e-6,"phase advance or periapsis rotation")
	check(Elements.state(0.,0.,7.e6,0.,0.,0.,0.,0.,0.).is_empty(),"accepted nonpositive GM")
	form.custom.button_pressed = true
	form.fields.x.value = -7000.
	form.fields.vy.value = 7123.75
	form.fields.fuel_mass_kg.value = 50.
	var packet := form.packet()
	check(packet.x==-7000000. and packet.vy==7123.75 and packet.fuel_mass_kg==50. and packet.frame_body_id=="earth","relative SI conversion")
	feed.scale = 1000.
	check(form.packet().x==-7000. and form.packet().vy==7.12375 and form.packet().radius==.0055,"kilometre stream conversion")
	feed.scale = 1.
	form.queue_free()
	var colors := preload("res://flight/visual_dialog.gd").new()
	win.add_child(colors)
	feed.bodies.a.visual = {"geometry":"cone","dimensions":{"height":11.}}
	colors.setup(win,"a")
	colors.marker.color = Color("#feb023")
	var visual := colors.packet()
	check(visual.visual.geometry=="cone" and visual.visual.dimensions.height==11. and not feed.bodies.a.visual.has("geometry_color"),"visual draft mutated catalog")
	feed.control({"type":"body_visuals","ok":true,"bodies":[visual]})
	check(model.visual_color("a","geometry_color",Color.WHITE).to_html(false)=="feb023","visual result ignored")
	colors.queue_free()
	check(model.selected=="" and model.partner=="" and model.pilot=="","implicit live command roles")
	win.action("select","a")
	check(not model.review.groups.any(func(g): return g.id=="a"),"shared selection implicitly showed a track")
	win.action("pilot","a")
	win.action("target","b")
	await process_frame
	check(model.selected=="a" and model.reference=="earth","initial selection")
	check(feed.relative("a","b").is_equal_approx(Vector3(-11.125,0,0)),"lost FP64 difference")
	check(is_equal_approx(feed.relative("a","b",true).x,.0002),"relative velocity")
	check(feed.tracks.a.a.size()==21 and feed.tracks.a.a[0]==20.0 and feed.tracks.a.a[14]==40.0,"FT3 tail")
	var groups: Array = model.review.groups.filter(func(g): return g.id=="a" and g.branch=="base")
	check(groups.size()==1 and groups[0].times.size()>=3 and groups[0].xyz[0]==7000000.,"moving prediction")
	check(model.controllable.has("a") and model.paused(),"capabilities and timing")
	win.set_layer("dock",true)
	win.field.go_to("pair")
	check(model.pair_ready(),"live pair")
	for i in 210:
		win.field._process(1.0/60.0)
	var live_chart = win.field.near
	check(not live_chart.own.visible and not live_chart.target.visible,"unknown attitudes shown as authoritative")
	check(absf(live_chart.self_point.distance_to(live_chart.other_point)-11.125)<.0001,"live positions lost precision")
	win.clear_layers()
	win.open_plan()
	var planner = win.planner
	check(planner.visible and planner.pilot=="a" and planner.nodes[0].isp_s==300.,"shared planner missing")
	win.action("select","b")
	planner.request_preview()
	if not await until(func(): return not planner.token.is_empty(),"preview response"):
		return
	check(model.review.draft.a.a.size()==14 and planner.details.contains("预计耗油"),"preview track and fuel")
	planner.ask_confirm()
	planner.fields.dv1.text = "21"
	planner._edit_node()
	planner.confirm()
	check(planner.token.is_empty() and planner.commit_id=="","stale preview accepted")
	planner._append_node()
	planner._change_kind(1)
	planner.request_preview()
	if not await until(func(): return not planner.token.is_empty(),"second preview"):
		return
	planner.ask_confirm()
	check(planner.commit_id=="" and planner.dialog.visible,"sent before confirmation")
	planner.dialog.confirmed.emit()
	planner.dialog.hide()
	if not await until(func(): return planner.commit_id=="" and feed.clock==30.0,"commit or POS1 not received"):
		return
	check(planner.token.is_empty(),"confirmation replay")
	var before: Vector3 = feed.relative("a","b")
	check(before.is_equal_approx(Vector3(-11.25,0,0)),"POS1 layout")
	check(model.paused(),"paused clock lost after preview")
	feed.control(feed.info.duplicate(true))
	check(feed.timing.get("paused",false),"same-session catalogue lost the paused clock")
	feed.control({"type":"stream_delivery","connected":false})
	check(not feed.ready and model.review.frames.is_empty() and planner.token.is_empty() and not planner.visible,"disconnect retained geometry")
	check(model.session.deadline>0 and feed.craft_status.is_empty(),"disconnect retained state")
	win.enter("tutorial")
	check(not model.live and not feed.socket and feed.url.is_empty() and model.pilot.is_empty() and model.delta==110.,"shared state leaked into tutorial")
	print("FLIGHT_CHECK ",not failed)
	quit(1 if failed else 0)
