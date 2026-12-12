extends RefCounted
## Auxiliary geometry writes only depth-tested lines. It never registers hits.
const BASE := Color("#b6c1cb")
const OWN := Color("#ff995b")
const OTHER := Color("#8ad6ff")
const Sampling = preload("res://flight/sampling.gd")
const Solar = preload("res://flight/solar.gd")
var marks := []
var radius := 0.
var envelope := false


func location(chart, id: String) -> Vector3:
	var m = chart.model
	var review = m.review
	if not m.feed.slots.has(id):
		return Vector3.INF
	if not review.event_frame.is_empty():
		return review.event_position(id,m.plot.anchor)
	if is_finite(review.time()):
		var q: PackedFloat64Array = m.plot.sample(m,id,review.time(),review.side,review.branch)
		if q.is_empty():
			return Vector3.INF
		return m.plot.axes*Vector3(q[0],q[1],q[2])
	return m.feed.display_relative(id,m.plot.anchor)


func draw(chart) -> void:
	var m = chart.model
	var plot = m.plot
	var origin: Vector3 = chart.plot_origin
	var spacing: float = plot.grid_step(chart.span)
	marks.clear()
	radius = 0.
	envelope = false
	if not m.feed.replay.is_empty():
		return
	if plot.grid:
		for i in range(-12,13):
			var ink := Color("#75818d") if i==0 else Color("#3e4955") if i%4==0 else Color("#252e37")
			for j in 2:
				var center: Vector3 = plot.axes[j]*spacing*i
				var delta: Vector3 = plot.axes[1-j]*spacing*12.
				chart.path(PackedVector3Array([center-delta,center+delta]),origin,ink,false,1.35 if i==0 else 1.)
	var keys := {}
	for id in [m.pilot,m.partner,m.selected]:
		if id!="" and id!=plot.anchor and m.is_ship(id):
			keys[id] = true
	for id in keys:
		var displacement := location(chart,id)
		if not displacement.is_finite():
			continue
		var tint := OWN if id==m.pilot else OTHER if id==m.partner else BASE
		var h: float = displacement.dot(plot.axes.z)
		var foot: Vector3 = displacement-plot.axes.z*h
		if plot.grid:
			chart.path(PackedVector3Array([foot,displacement]),origin,tint,false,1.35)
			marks.append({"p":origin+displacement,"foot":origin+foot,"h":h,"color":tint})
	# Read optional game geometry only for the matching ship. Never infer it
	# from an orbit, a closest approach, a collider or a maneuver budget.
	var supplied: Dictionary = m.feed.frame.get("engagement",{})
	if m.feed.metric and m.pilot!="" and supplied.get("body_id","")==m.pilot and m.review.event_frame.is_empty() and not is_finite(m.review.time()):
		radius = float(supplied.get("range_m",0.))
		if plot.sphere and is_finite(radius) and radius>0.:
			var center := origin+location(chart,m.pilot)
			for i in 3:
				ring(chart,center,plot.axes[i],plot.axes[(i+1)%3],radius,OTHER,true,2. if i==0 else 1.)
	if m.feed.metric and plot.cone and m.review.event_frame.is_empty():
		draw_envelope(chart)


func ring(chart, p: Vector3, x: Vector3, y: Vector3, r: float, col: Color, dashed: bool, width: float) -> void:
	if r<=0. or not p.is_finite() or not is_finite(r):
		return
	var line := PackedVector3Array()
	for i in 97:
		var a := TAU*i/96.
		line.append((x*cos(a)+y*sin(a))*r)
	chart.path(line,p,col,dashed,width)


func draw_envelope(chart) -> void:
	var planner = chart.planner
	if not planner or not planner.visible or planner.quick or not is_instance_valid(planner.handles) or planner.pilot!=chart.model.pilot:
		return
	var node: Dictionary = planner.nodes[planner.focus_index]
	var dv := float(node.get("delta_v_m_s",0.))
	if dv<=0. or not is_finite(dv) or (planner.focus_index>0 and not planner.node_times.has(node.id)):
		return
	var m = chart.model
	var start: float = planner.node_times.get(node.id,m.feed.clock+planner.library.delay+node.start_s)
	var t: float = m.review.time()
	var path := "draft" if not planner.draft_tracks.is_empty() else "base"
	var apex: Vector3 = chart.sample_point(m.pilot,start,"left",path)
	if not apex.is_finite():
		return
	# A first-order illustration of the edited impulse, never a forecast.
	var duration := minf(600.,minf(chart.span*.14/dv,m.feed.clock+m.horizon-start))
	if duration<=0.:
		return
	var target: Vector3 = chart.sample_point(m.pilot,start+duration,"left",path)
	if not target.is_finite():
		return
	var axis := (target-apex).normalized()
	if axis.is_zero_approx():
		axis = m.plot.axes.y
	var x := axis.cross(Vector3.UP if absf(axis.y)<.9 else Vector3.RIGHT).normalized()
	var y := axis.cross(x).normalized()
	var r := dv*duration
	var ink := Color("#a77754")
	ring(chart,target,x,y,r,ink,true,1.2)
	for dir in [x,y,-x,-y]:
		chart.path(PackedVector3Array([apex,target+dir*r]),Vector3.ZERO,ink,false,1.)
	if is_finite(t) and t>start and t<start+duration:
		ring(chart,apex.lerp(target,(t-start)/duration),x,y,dv*(t-start),OWN,false,1.7)
	envelope = true


func annotate(field) -> void:
	var chart = field.near
	var m = field.model
	if not m.feed.replay.is_empty():
		return
	if m.review.event_frame.is_empty():
		time_marks(field)
	if not m.plot.grid:
		return
	var axis := "N" if m.plot.rotating else "Z"
	var unit := Solar.distance(m.plot.spacing,m.feed.metric)
	field.caption(Vector2(24,field.size.y-63),("RTN" if m.plot.rotating else "XYZ")+"    /    每格 "+unit,BASE,13,false,field.overlay)
	for mark in marks:
		var foot: Vector2 = chart.anchor(mark.foot)
		var p: Vector2 = chart.anchor(mark.p)
		if not field.get_rect_local().has_point(foot):
			continue
		field.overlay.draw_arc(foot,4.,0,TAU,20,mark.color,1.2,true)
		if not p.is_finite() or p.distance_to(foot)<30.:
			continue
		var value := Solar.distance(absf(mark.h),m.feed.metric)
		var sign_text := "+" if mark.h>=0. else "−"
		field.caption(foot+Vector2(9,13),axis+"  "+sign_text+value,mark.color,13,false,field.overlay)


func time_marks(field) -> void:
	var m = field.model
	var chart = field.near
	var area: Rect2 = field.get_rect_local().grow(-10.)
	var drawn := 0
	for part in chart.pick_paths:
		if part.id not in [m.pilot,m.partner] or (part.id==m.plot.anchor and part.branch=="base"):
			continue
		var first: float = part.times[0]
		var last: float = part.times[-1]
		var t := ceilf(first/600.)*600.
		var col := OTHER if part.id==m.partner else OWN
		var prior := Vector2.INF
		while t<=last and drawn<48:
			var a: Vector2 = chart.track_anchor(Sampling._point(part,t,"left" if t==last else "right"))
			if area.has_point(a) and a.distance_to(prior)>24.:
				field.overlay.draw_arc(a,3.5,0.,TAU,16,col,1.3,true)
				if int(t/600.)%3==1 and t<last:
					var b: Vector2 = chart.track_anchor(Sampling._point(part,minf(t+5.,last),"left"))
					if b.is_finite() and b.distance_to(a)>.1:
						var d := a.direction_to(b)
						for side in [-1.,1.]:
							field.overlay.draw_line(a+d*14.,a+d*8.+d.orthogonal()*side*3.,col,1.3,true)
				drawn += 1
				prior = a
			t += 600.
