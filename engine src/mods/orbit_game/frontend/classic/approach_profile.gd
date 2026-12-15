extends RefCounted
## Forecast-only annotations. A plane is tied to the drawing frame, whereas
## separation always compares the two bodies on the same ephemeris branch.
const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const NEAR := Color("#ff504b")
const WARM := Color("#ff973c")
const FAR := Color("#f3f6fa")
var subject := ""
var reference := ""
var branch := ""
var closest := {}
var farthest := 0.
var crossings := []
var has_track := false
var _all_crossings := []
var _ranges := []
var _key := []
var _now := -INF


func sync(m) -> void:
	var key := [m.review.get_instance_id(),m.review.path_revision,m.analysis_ship(),m.partner,m.plot.anchor,m.plot.rotating,m.plot.plane_offset]
	if key!=_key:
		rebuild(m)
		_key = key
	slice_from(m.feed.display_clock)


func rebuild(m) -> void:
	_now = -INF
	_all_crossings.clear()
	_ranges.clear()
	has_track = false
	branch = "draft" if m.review.draft.has(m.pilot) else "base"
	subject = m.analysis_ship()
	# A planet used as the display origin is not an implicit opponent.
	reference = m.partner if m.partner!="" and m.partner!=subject else ""
	if reference=="" and m.is_ship(m.plot.anchor):
		reference = m.plot.anchor
	if subject=="" or (subject==m.plot.anchor and branch=="base"):
		subject = m.partner
		reference = m.plot.anchor
	if subject=="" or (subject==reference and branch=="base"):
		return
	var tracks: Dictionary = m.review.tracks_for(m.feed,branch,reference)
	var pair := Sampling._basis(tracks,subject,reference,1. if branch=="draft" else m.feed.scale,PackedFloat64Array()) if reference!="" else {}
	var strips := []
	var next := 0
	for path in m.review.groups:
		if path.id!=subject or path.branch!=branch:
			continue
		has_track = true
		_find_crossings(path,m.plot.plane_offset)
		if pair.is_empty() or subject==reference:
			continue
		# Union the ship, frame and comparison knots for this measurement.
		# Missing comparison samples never cut the visible ship's own orbit.
		if strips.is_empty():
			var projection := pair.duplicate()
			projection.supports = path.supports.duplicate()
			projection.supports.append_array(pair.get("supports",[pair.track,pair.origin]))
			strips = Sampling.segments({},subject,reference,1.,path.times[0],PackedFloat64Array(),projection)
		while next<strips.size() and strips[next].times[0]<path.times[-1]:
			var strip: Dictionary = strips[next]
			next += 1
			if strip.times[0]>=path.times[0] and strip.times[-1]<=path.times[-1]:
				_measure(path,strip)


func _find_crossings(path: Dictionary, offset: float) -> void:
	var times: PackedFloat64Array = path.times
	var xyz: PackedFloat64Array = path.xyz
	var prior := -1
	var before := 0.
	for i in times.size():
		var height := xyz[3*i+2]-offset
		if absf(height)<=1.e-7:
			continue
		# A touch, coplanar arc, endpoint, or jump across two separate
		# strips has no isolated change of side.
		if prior>=0 and i-prior<=2 and signf(before)!=signf(height):
			var lo := times[prior]
			var hi := times[i]
			if i-prior==2:
				hi = times[i-1]
				lo = hi
			for _j in 36:
				if hi-lo<=.000001:
					break
				var mid := (lo+hi)*.5
				var p := Sampling._relative(path,mid,"right")
				if p.is_empty():
					break
				if (p[2]>offset)==(height>0.):
					hi = mid
				else:
					lo = mid
			var t := (lo+hi)*.5
			var point := Sampling._point(path,t,"right")
			if point.is_finite() and hi-lo<=.000001:
				_all_crossings.append({"time":t,"point":point,"rising":height>0.,"branch":branch,"side":"left"})
		prior = i
		before = height


static func _distance(strip: Dictionary, t: float, side := "right") -> float:
	var p := Sampling._relative(strip,t,side)
	return sqrt(p[0]*p[0]+p[1]*p[1]+p[2]*p[2]) if not p.is_empty() else INF


func _measure(path: Dictionary, strip: Dictionary) -> void:
	var xyz: PackedFloat64Array = strip.xyz
	var times: PackedFloat64Array = strip.times
	var distances := PackedFloat64Array()
	var samples := PackedFloat64Array()
	var last := INF
	var prior_rate := NAN
	var velocities: bool = strip.track.stride==7 and strip.origin.get("stride",7)==7
	for i in times.size():
		var k := 3*i
		var d := sqrt(xyz[k]*xyz[k]+xyz[k+1]*xyz[k+1]+xyz[k+2]*xyz[k+2])
		var rate := NAN
		if velocities:
			var state := Sampling._relative(strip,times[i],"left" if i==times.size()-1 else "right",true)
			if state.size()==6:
				rate = state[0]*state[3]+state[1]*state[4]+state[2]*state[5]
		if i>0:
			# A closest approach can lie inside a segment with no knot at
			# the minimum. Bracket with relative r·v for Hermite samples
			# or the relative chord when only positions are available.
			var minimum := prior_rate<0. and rate>0.
			var maximum := prior_rate>0. and rate<0.
			if not velocities:
				var dx := xyz[k]-xyz[k-3]
				var dy := xyz[k+1]-xyz[k-2]
				var dz := xyz[k+2]-xyz[k-1]
				var a := xyz[k-3]*dx+xyz[k-2]*dy+xyz[k-1]*dz
				minimum = a<0. and a+dx*dx+dy*dy+dz*dz>0.
			if minimum or maximum:
				var lo := times[i-1]
				var hi := times[i]
				for _j in 40:
					var u := lerpf(lo,hi,1./3.)
					var v := lerpf(lo,hi,2./3.)
					if (_distance(strip,u)<_distance(strip,v))==minimum:
						hi = v
					else:
						lo = u
				var t := (lo+hi)*.5
				var refined := _distance(strip,t)
				if (minimum and refined<minf(last,d)) or (maximum and refined>maxf(last,d)):
					samples.append(t)
					distances.append(refined)
		samples.append(times[i])
		distances.append(d)
		last = d
		prior_rate = rate
	_ranges.append({"path":path,"source":strip,"times":samples,"distances":distances})


func slice_from(now: float) -> void:
	if _now==now:
		return
	_now = now
	crossings = _all_crossings.filter(func(c): return c.time>=now)
	closest = {}
	farthest = 0.
	var best := INF
	for strip in _ranges:
		var times: PackedFloat64Array = strip.times
		var ds: PackedFloat64Array = strip.distances
		if times[-1]<=now:
			continue
		var first := times.bsearch(now)
		var time := maxf(times[0],now)
		var low := ds[first] if times[first]==time else _distance(strip.source,time)
		if is_finite(low):
			farthest = maxf(farthest,low)
		for i in range(first,times.size()):
			if ds[i]<low:
				low = ds[i]
				time = times[i]
			farthest = maxf(farthest,ds[i])
		if low<best:
			var side := "right" if time==times[0] else "left"
			var p := Sampling._point(strip.path,time,side)
			if p.is_finite():
				best = low
				closest = {"time":time,"point":p,"distance":low,"branch":branch,"side":side}


func varied() -> bool:
	return not closest.is_empty() and farthest-closest.distance>maxf(.0001,farthest*1.e-7)


func tint(distance: float) -> Color:
	if not varied() or not is_finite(distance):
		return FAR
	var f := clampf((distance-closest.distance)/(farthest-closest.distance),0.,1.)
	if f<.18:
		return NEAR.lerp(WARM,smoothstep(.04,.18,f))
	return WARM.lerp(FAR,smoothstep(.18,.58,f))


func draw_band(lanes, y: float) -> void:
	# Time axis hue uses the same range as the 3D curve. Leave missing
	# intervals empty even when data resume on the other side.
	if closest.is_empty():
		return
	for strip in _ranges:
		var times: PackedFloat64Array = strip.times
		var distances: PackedFloat64Array = strip.distances
		var x: float = lanes.pixel(maxf(times[0],_now))
		for i in range(maxi(1,times.bsearch(_now)),times.size()):
			var end: float = minf(lanes.pixel(times[i]),lanes.size.x-lanes.RIGHT)
			if end>x:
				lanes.draw_line(Vector2(x,y),Vector2(end,y),tint(.5*(distances[i-1]+distances[i])),3.)
			x = end
			if times[i]>=lanes.stop:
				break


func palette(part: Dictionary, fallback: Color) -> PackedColorArray:
	var colors := PackedColorArray()
	if part.id!=subject or part.branch!=branch or not varied():
		return colors
	var times: PackedFloat64Array = part.times
	colors.resize(times.size())
	colors.fill(fallback)
	for strip in _ranges:
		var stamps: PackedFloat64Array = strip.times
		if stamps[-1]<=times[0] or stamps[0]>=times[-1]:
			continue
		var j := stamps.bsearch(times[0])
		for i in range(times.bsearch(stamps[0]),times.size()):
			var t := times[i]
			if t>stamps[-1]:
				break
			while stamps[j]<t:
				j += 1
			var d: float = strip.distances[j] if stamps[j]==t else _distance(strip.source,t)
			colors[i] = tint(d)
	return colors
