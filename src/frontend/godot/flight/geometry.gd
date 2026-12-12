extends RefCounted
## All public vectors use the simulation's right-handed XYZ convention.
const MU := 4.9028e12
const RADIUS := 3.4e6
const MOON := 1.7374e6
const RATE := sqrt(MU / RADIUS) / RADIUS


static func orbit(t: float) -> Basis:
	return Basis(Vector3.RIGHT, 0.31) * Basis(Vector3.BACK, (t-1620.0)*RATE)


static func earth_to_moon(t: float) -> Vector3:
	var a := 2.46 + t * 2.66e-6
	return Vector3(cos(a),sin(a),0) * 384400000.0


static func rtn(r: Vector3, v: Vector3) -> Basis:
	var h := r.cross(v)
	if r.is_zero_approx() or v.is_zero_approx() or h.length() <= 1e-7 * r.length() * v.length():
		return Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO)
	return Basis(r.normalized(), h.normalized().cross(r.normalized()), h.normalized())


static func pose(frame: Basis, az: float, el: float, roll: float = 0.0) -> Basis:
	var a := deg_to_rad(az)
	var e := deg_to_rad(el)
	var nose := frame * Vector3(sin(a)*cos(e), cos(a)*cos(e), sin(e))
	var right := (frame * Vector3(cos(a), -sin(a), 0)).rotated(nose, deg_to_rad(roll))
	return Basis(right, right.cross(nose), -nose).orthonormalized()


static func angles(frame: Basis, body: Basis) -> Vector3:
	var f := -body.z
	var v := frame.transposed() * f
	var a := 0.0 if Vector2(v.x,v.y).length_squared() < 1e-12 else rad_to_deg(atan2(v.x,v.y))
	var e := rad_to_deg(asin(clampf(v.z,-1,1)))
	var right := pose(frame,a,e).x
	return Vector3(a,e,rad_to_deg(right.signed_angle_to(body.x,f)))


static func look(back: Vector3, up: Vector3, alt: Vector3) -> Basis:
	back = back.normalized()
	if absf(up.dot(back)) > 0.999:
		up = alt
	return Basis.looking_at(-back, up)


static func lunar_displacement(seconds: float, start: Vector3, vel: Vector3) -> Array[Vector3]:
	var axis := start.cross(vel).normalized()
	var rate := start.cross(vel).length()/start.length_squared()
	var pos := start.rotated(axis,seconds*rate)
	return [pos,axis.cross(pos)*rate]


## Closed-form lunar two-body illustration, only used in the local exercise.
static func practice(t: float, dv: Vector3, earth: bool, anchor: Vector3, lunar_v: Vector3) -> Dictionary:
	var b := orbit(t)
	var v := b.y * (RATE * RADIUS) + b * dv
	var h := (b.x * RADIUS).cross(v)
	var eccentricity := v.cross(h) / MU - b.x
	var ecc := eccentricity.length()
	var a := 1.0 / (2.0/RADIUS - v.length_squared()/MU)
	var major := eccentricity.normalized() if ecc > 1e-6 else b.x
	var minor := h.normalized().cross(major)
	var c := sqrt(maxf(0,1-ecc*ecc))
	var angle := atan2(b.x.dot(minor)*RADIUS/(a*c), b.x.dot(major)*RADIUS/a+ecc)
	var epoch := angle - ecc*sin(angle)
	var mean_rate := sqrt(MU/(a*a*a))
	var base := PackedVector3Array()
	var future := PackedVector3Array()
	for i in 401:
		var time := i * (11100.0 if earth else TAU/RATE) / 400
		var r := orbit(time).x * RADIUS
		base.append(r + (lunar_displacement(time,anchor,lunar_v)[0]-anchor if earth else Vector3.ZERO))
	for i in 401:
		var dt := i * (11100.0 if earth else TAU/mean_rate) / 400
		var m := epoch + mean_rate * dt
		angle = m
		for k in 6:
			angle -= (angle-ecc*sin(angle)-m)/(1-ecc*cos(angle))
		var r := a*((cos(angle)-ecc)*major + c*sin(angle)*minor)
		if r.length() < MOON:
			break
		future.append(r + (lunar_displacement(t+dt,anchor,lunar_v)[0]-anchor if earth else Vector3.ZERO))
	return {"base":base, "future":future, "pe":a*(1-ecc)-MOON, "ap":a*(1+ecc)-MOON}


## Sample both tracks at identical times. Never extrapolate past a missing reference.
static func sample(track: Dictionary, t: float) -> PackedFloat64Array:
	var a: PackedFloat64Array = track.a
	var s: int = track.stride
	if a.is_empty() or t < a[0] or t > a[a.size()-s]:
		return PackedFloat64Array()
	var lo := 0
	var hi := a.size()/s
	while lo+1 < hi:
		var mid := (lo+hi)/2
		if a[mid*s] <= t:
			lo = mid
		else:
			hi = mid
	var i := lo*s
	var p := a.slice(i+1,i+s)
	if a[i] == t:
		return p
	var j := i+s
	var dt := a[j]-a[i]
	var u := (t-a[i])/dt
	for d in 3:
		var change := a[j+1+d]-p[d]
		if s == 4:
			p[d] += change*u
		else:
			var va := p[3+d]
			var vb := a[j+4+d]
			p[d] += change*u*u*(3-2*u) + dt*u*(1-u)*((1-u)*va-u*vb)
			p[3+d] = 6*u*(1-u)*change/dt + (1-u)*(1-3*u)*va + u*(3*u-2)*vb
	return p


static func relative_track(tracks: Dictionary, id: String, ref: String, scale: float, since: float) -> PackedVector3Array:
	var result := PackedVector3Array()
	if not tracks.has(id) or not tracks.has(ref):
		return result
	var times := {}
	for key in [id,ref]:
		var tr: Dictionary = tracks[key]
		var a: PackedFloat64Array = tr.a
		for k in range(0,a.size(),tr.stride):
			if a[k] >= since:
				times[a[k]] = true
	var ordered := times.keys()
	ordered.sort()
	# Uniformly sampled forecasts can have far fewer than 200 knots per orbit.
	# Refine only where both sources have Hermite tangents, never across a jump.
	if times.size()>1 and times.size()<200 and tracks[id].stride==7 and tracks[ref].stride==7:
		var smooth := true
		for key in [id,ref]:
			var values: PackedFloat64Array = tracks[key].a
			for i in range(7,values.size(),7):
				if values[i] <= values[i-7]:
					smooth = false
					break
		if smooth:
			var sections := mini(8,ceili(200.0/times.size()))
			for i in range(1,ordered.size()):
				for j in range(1,sections):
					times[lerpf(ordered[i-1],ordered[i],float(j)/sections)] = true
			ordered = times.keys()
			ordered.sort()
	for t in ordered:
		var p := sample(tracks[id],t)
		var q := sample(tracks[ref],t)
		if not p.is_empty() and not q.is_empty():
			result.append(Vector3((p[0]-q[0])*scale,(p[1]-q[1])*scale,(p[2]-q[2])*scale))
	return result
