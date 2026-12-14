extends RefCounted
## Only forecast markers participate in time picking. Guides and grids do not.
const BASE := Color("#b6c1cb")
const OWN := Color("#ff995b")
const OTHER := Color("#8ad6ff")
const Sampling = preload("res://flight/sampling.gd")
const Solar = preload("res://flight/solar.gd")
var marks := []
var drop_count := 0
var radius := 0.
var envelope := false
var estimate = preload("res://flight/impulse_envelope.gd").new()
var profile = preload("res://flight/approach_profile.gd").new()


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
	drop_count = 0
	radius = 0.
	envelope = false
	estimate.reset()
	if not m.feed.replay.is_empty():
		return
	if m.review.event_frame.is_empty():
		profile.sync(m)
	var plane: Vector3 = origin+plot.axes.z*plot.plane_offset
	if plot.grid:
		for i in range(-12,13):
			var ink := Color("#75818d") if i==0 else Color("#3e4955") if i%4==0 else Color("#252e37")
			for j in 2:
				var center: Vector3 = plot.axes[j]*spacing*i
				var delta: Vector3 = plot.axes[1-j]*spacing*12.
				chart.path(PackedVector3Array([center-delta,center+delta]),plane,ink,false,1.35 if i==0 else 1.)
	var keys := {}
	for id in [m.pilot,m.partner,m.selected,m.analysis_ship()]:
		if id!="" and (id!=plot.anchor or plot.plane_offset!=0.) and m.is_ship(id):
			keys[id] = true
	for id in keys:
		var displacement := location(chart,id)
		if not displacement.is_finite():
			continue
		var tint := OWN if id==m.pilot else OTHER if id==m.partner else BASE
		var h: float = displacement.dot(plot.axes.z)-plot.plane_offset
		var foot: Vector3 = displacement-plot.axes.z*h
		if plot.drops:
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
		envelope = estimate.draw(chart,self)


func draw_drops(chart, part: Dictionary) -> void:
	var m = chart.model
	var plot = m.plot
	if not plot.drops or part.id not in [m.pilot,m.partner,m.selected,plot.focus_ship] or not m.is_ship(part.id):
		return
	# One set of guides per object. A draft supersedes the pilot's original
	# path, and the stationary origin has no path to project.
	var branch := "draft" if part.id==m.pilot and m.review.draft.has(part.id) else "base"
	if part.branch!=branch or (part.id==plot.anchor and branch=="base"):
		return
	var points: PackedVector3Array = part.display
	var first_drop := drop_count
	var footprint := PackedVector3Array()
	var area := Rect2(Vector2.ZERO,chart.size).grow(12.)
	var previous := Vector2.INF
	var pen := Color("#697681") if part.id==m.pilot else Color("#4a6171")
	var axis: Vector3 = plot.axes.y if absf(chart.view.z.dot(plot.axes.x))>.8 else plot.axes.x
	var width: float = chart.span*3./maxf(1.,chart.size.y)
	var offset: Vector3 = chart.plot_origin if plot.rotating else Vector3.ZERO
	var height: float = plot.plane_offset+(0. if plot.rotating else chart.plot_origin.z)
	for local in points:
		var q := Vector3(local.x,local.y,height)
		var foot: Vector3 = plot.axes*q
		var top: Vector3 = plot.axes*local
		footprint.append(foot)
		if drop_count>=72 or absf(local.z-height)<width:
			continue
		var pixel: Vector2 = chart.screen_point(chart.camera_position(offset+top))
		if not area.has_point(pixel) or pixel.distance_squared_to(previous)<24.*24.:
			continue
		var base: Vector2 = chart.screen_point(chart.camera_position(offset+foot))
		if not base.is_finite() or base.distance_to(pixel)<6.:
			continue
		previous = pixel
		chart.path(PackedVector3Array([top,foot]),offset,pen,false,1.05)
		chart.path(PackedVector3Array([foot-axis*width,foot+axis*width]),offset,BASE,false,1.2)
		drop_count += 1
	if drop_count>first_drop:
		chart.path(footprint,offset,Color("#576575"),true,1.2)


func ring(chart, p: Vector3, x: Vector3, y: Vector3, r: float, col: Color, dashed: bool, width: float) -> void:
	if r<=0. or not p.is_finite() or not is_finite(r):
		return
	var line := PackedVector3Array()
	for i in 97:
		var a := TAU*i/96.
		line.append((x*cos(a)+y*sin(a))*r)
	chart.path(line,p,col,dashed,width)


func forecast_marks(field) -> void:
	var plot = field.model.plot
	var area: Rect2 = field.get_rect_local().grow(-12.)
	var occupied := []
	var label_boxes := []
	var labels := 0
	var events := []
	if plot.proximity and not profile.closest.is_empty():
		events.append(profile.closest)
	if plot.crossings:
		events.append_array(profile.crossings)
	for item in events:
		var world: Vector3 = field.near.sample_point(profile.subject,item.time,item.side,item.branch)
		if not world.is_finite():
			continue
		var at: Vector2 = field.near.anchor(world)
		if not area.has_point(at) or occupied.any(func(q): return q.distance_squared_to(at)<196.):
			continue
		var closest: bool = item.has("distance")
		var ink: Color = (profile.NEAR if profile.varied() else BASE) if closest else OTHER if item.rising else Color("#dcbbff")
		var label: String = "最近" if closest else "上穿" if item.rising else "下穿"
		if closest:
			field.overlay.draw_arc(at,8.,0.,TAU,32,ink,1.9,true)
			field.overlay.draw_circle(at,2.4,ink)
		else:
			var dir := -1. if item.rising else 1.
			var tip := at+Vector2(0,dir*8)
			field.overlay.draw_polyline(PackedVector2Array([at+Vector2(-6,-dir*4),tip,at+Vector2(6,-dir*4)]),ink,2.,true)
			field.overlay.draw_line(at-Vector2(7,0),at+Vector2(7,0),ink,1.2,true)
		if labels<6 and at.y>112. and at.y<area.end.y-74.:
			for offset in [Vector2(12,-14),Vector2(-116,-14),Vector2(12,27),Vector2(-116,27)]:
				var box := Rect2(at+offset-Vector2(0,14),Vector2(103,18))
				if not area.encloses(box) or occupied.any(func(q): return box.grow(10).has_point(q)):
					continue
				if label_boxes.any(func(other): return other.intersects(box)):
					continue
				if field.planner and field.planner.visible and field.gizmo.hits.any(func(hit): return box.grow(18).has_point(hit.point)):
					continue
				field.caption(at+offset,label+"  T+%.1f s"%item.time,ink,12,false,field.overlay)
				label_boxes.append(box)
				labels += 1
				break
		field.node_hits.append({"time":item.time,"side":item.side,"point":at,"branch":item.branch,"id":profile.subject,"lap":0})
		occupied.append(at)
		if occupied.size()>=48:
			break


func annotate(field) -> void:
	var chart = field.near
	var m = field.model
	if not m.feed.replay.is_empty():
		return
	if m.review.event_frame.is_empty():
		time_marks(field)
		forecast_marks(field)
		if envelope:
			estimate.annotate(field)
	var axis := "N" if m.plot.rotating else "Z"
	var unit := Solar.distance(m.plot.spacing,m.feed.metric)
	if m.plot.grid:
		field.caption(Vector2(24,field.size.y-63),("RTN" if m.plot.rotating else "XYZ")+"    /    每格 "+unit+"    /    "+axis+" %+.2f"%m.plot.plane_offset+(" m" if m.feed.metric else " u"),BASE,13,false,field.overlay)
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
		if part.id not in [m.pilot,m.partner,profile.subject] or (part.id==m.plot.anchor and part.branch=="base"):
			continue
		var first: float = part.times[0]
		var last: float = part.times[-1]
		var t := ceilf(first/600.)*600.
		var col := OTHER if part.id==m.partner else OWN
		if m.plot.proximity and part.id==profile.subject and part.branch==profile.branch and profile.varied():
			col = BASE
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
