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
