extends RefCounted
## Display geometry only. All propagation comes from the game's IAS15 branch.
const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Geo = preload("res://mods/orbit_game/frontend/classic/geometry.gd")
const CONIC := Color("#ffc771bb")
const TRIAL := Color("#70f9e6")
const SEGMENTS := 160
var state := {}
var samples := []
var elements := {}
var drift := Vector3.ZERO
var span_s := 0.


func clear() -> void:
	state = {}
	samples = []
	elements = {}


static func difference(a, b, start := 0) -> Vector3:
	# Subtract before converting to the renderer's real_t.
	return Vector3(a[start]-b[start],a[start+1]-b[start+1],a[start+2]-b[start+2])


func from_tracks(model, time: float, branch: String) -> bool:
	var f = model.feed
	var pilot: String = model.pilot
	var primary: String = model.primary(pilot)
	var ref: String = model.reference
	var tracks: Dictionary = model.review.tracks_for(f,branch,ref,pilot,time)
	var factor: float = f.scale if branch=="base" else 1.
	var at := Sampling.relative(tracks,pilot,ref,time,"left",factor,f.inertial_shift)
	var center := Sampling.relative(tracks,pilot,primary,time,"left",factor,f.inertial_shift)
	if at.size()!=6 or center.size()!=6:
		return false
	state = {"time":time,"at":at,"r":Vector3(center[0],center[1],center[2]),
		"v":Vector3(center[3],center[4],center[5]),"course":Vector3(at[3],at[4],at[5])}
	return true


func accept(rows: Array, impulse: Array, shift: PackedFloat64Array, inertial: bool) -> void:
	samples = []
	for row in rows:
		var a: Array = row[1]
		var b: Array = row[3]
		var p := PackedFloat64Array()
		for i in 6:
			p.append(a[i]-b[i]+(Sampling.Coordinates.offset(shift,row[0],i) if inertial and not shift.is_empty() else 0.))
		samples.append([row[0],p])
		if samples.size()==1:
			# The server samples at the right limit. A new edit replaces the
			# selected kick, so recover its left limit exactly once.
			var v := PackedFloat64Array()
			for i in 3:
				v.append(a[i+3]-row[2][i+3]-impulse[i])
			state = {"time":row[0],"at":p,"r":difference(a,row[2]),
				"v":Vector3(v[0],v[1],v[2]),"course":Vector3(p[3]-impulse[0],p[4]-impulse[1],p[5]-impulse[2])}


static func conic(r: Vector3, v: Vector3, mu: float) -> Dictionary:
	# Osculating conic in the primary's instantaneous rest frame. No stepper,
	# future-trajectory cache, collision test or execution state is involved.
	if not r.is_finite() or not v.is_finite() or r.is_zero_approx() or not is_finite(mu) or mu<=0.:
		return {}
	var h := r.cross(v)
	var p := h.length_squared()/mu
	if not is_finite(p) or p<=0.:
		return {}
	var ev := v.cross(h)/mu-r.normalized()
	var e := ev.length()
	if not is_finite(e):
		return {}
	var x := ev/e if e>1.e-6 else r.normalized()
	var y := h.normalized().cross(x)
	var start := atan2(r.dot(y),r.dot(x))
	var end := start+TAU if e<1. else acos(-1./e)-.0001
	var points := PackedVector3Array([Vector3.ZERO])
	for i in range(1,SEGMENTS+1):
		var angle := lerpf(start,end,float(i)/SEGMENTS)
		var den := 1.+e*cos(angle)
		if den<=0.:
			break
		var offset := (x*cos(angle)+y*sin(angle))*(p/den)-r
		if not offset.is_finite():
			break
		points.append(offset)
	return {"points":points,"peri":p/(1.+e),"apo":p/(1.-e) if e<1. else INF}


func _gravity(model) -> float:
	var f = model.feed
	return f.info.get("G",0.)*f.bodies.get(model.primary(model.pilot),{}).get("m",0.)*pow(f.scale,3)


func shift_epoch(model, initial: Dictionary, time: float) -> void:
	# While dragging the clock with no sampled track, locate the handle on
	# the original osculating ellipse. Solve Kepler geometrically from the
	# drag origin (never integrate from the preceding mouse event).
	if initial.is_empty():
		return
	state = initial
	if model.primary(model.pilot)!=model.reference:
		# A relative clock drag without a base track follows the instantaneous
		# tangent only over a short interval, pending the isolated solution.
		var dt: float = time-initial.time
		if absf(dt)<=60.:
			state = initial.duplicate()
			state.at = initial.at.duplicate()
			state.time = time
			for k in 3:
				state.at[k] += initial.course[k]*dt
		return
	var mu := _gravity(model)
	var r: Vector3 = initial.r
	var v: Vector3 = initial.v
	if mu<=0. or r.is_zero_approx():
		return
	var alpha := 2./r.length()-v.length_squared()/mu
	if alpha<=0.:
		return
	var a := 1./alpha
	var rate := sqrt(mu/a)/a
	var m := wrapf(rate*(time-initial.time),-PI,PI)
	var x := 1.-r.length()/a
	var y := r.dot(v)/sqrt(mu*a)
	var anomaly := m
	for _i in 12:
		var slope := 1.-x*cos(anomaly)+y*sin(anomaly)
		if slope<=1.e-9:
			return
		var error := (anomaly-x*sin(anomaly)+y*(1.-cos(anomaly))-m)/slope
		anomaly -= error
		if absf(error)<1.e-10:
			var k := a*(1.-cos(anomaly))
			var p := r*(1.-k/r.length())+v*((m-anomaly+sin(anomaly))/rate)
			if not p.is_finite() or p.is_zero_approx():
				return
			var u := v*(1.-k/p.length())-r*(sqrt(mu*a)*sin(anomaly)/(r.length()*p.length()))
			state = {"time":time,"at":PackedFloat64Array([p.x,p.y,p.z]),"r":p,"v":u,"course":u}
			return


func update(model, impulse: Array) -> void:
	elements = {}
	if state.is_empty() or impulse.size()!=3:
		return
	var dv := Vector3(impulse[0],impulse[1],impulse[2])
	drift = state.course+dv
	elements = conic(state.r,state.v+dv,_gravity(model))


func axes() -> Basis:
	return Basis.IDENTITY if state.is_empty() else Geo.rtn(state.r,state.v)


func rotation(model, time: float) -> Basis:
	if model.plot.active() and model.plot.rotating:
		return model.plot.rotation_at(model,time,"left")
	return Basis.IDENTITY


func point(chart, at, time: float) -> Vector3:
	if chart.model.plot.active() and chart.model.plot.rotating:
		var rot := rotation(chart.model,time)
		if rot.determinant()<.5:
			return Vector3.INF
		return chart.plot_origin+rot*Vector3(at[0],at[1],at[2])
	return Sampling.translated(at,[],1.,chart.reference_shift)


func center(chart) -> Vector3:
	return Vector3.INF if state.is_empty() else point(chart,state.at,state.time)


func _line(canvas: Control, chart, points: PackedVector3Array, color: Color, dashed: bool) -> void:
	var last := Vector2.INF
	var lines := PackedVector2Array()
	for i in points.size():
		var pixel: Vector2 = chart.anchor(points[i]) if points[i].is_finite() else Vector2.INF
		if last.is_finite() and pixel.is_finite() and (not dashed or i%3!=0):
			lines.append(last)
			lines.append(pixel)
		last = pixel
	if not lines.is_empty():
		canvas.draw_multiline(lines,color,1.6 if dashed else 2.4,true)


func relative_view(model) -> bool:
	return model.reference!=model.primary(model.pilot) or (model.plot.active() and model.plot.rotating)


func tangent(chart, origin: Vector3) -> PackedVector3Array:
	# A primary-centered ellipse cannot describe motion in a rendezvous
	# close-up. Show the post-kick relative tangent only until IAS15 arrives.
	var path := PackedVector3Array()
	if chart.model.reference==chart.model.pilot or drift.is_zero_approx():
		return path
	var duration := minf(clampf(span_s,0.,60.),chart.span/drift.length())
	if duration<=0.:
		return path
	var offset := rotation(chart.model,state.time)*drift*duration
	for i in 49:
		path.append(origin+offset*(i/48.))
	return path


func paint(canvas: Control, chart) -> void:
	var origin := center(chart)
	if not origin.is_finite():
		return
	if relative_view(chart.model):
		if samples.is_empty():
			_line(canvas,chart,tangent(chart,origin),CONIC,true)
	elif not elements.is_empty():
		var transform := Transform3D(rotation(chart.model,state.time),origin)
		_line(canvas,chart,transform*elements.points,CONIC,true)
	if samples.size()>1:
		var trail := PackedVector3Array()
		for row in samples:
			trail.append(point(chart,row[1],row[0]))
		_line(canvas,chart,trail,TRIAL,false)
