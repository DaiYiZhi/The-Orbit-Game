extends RefCounted
## All public vectors use the simulation's right-handed XYZ convention.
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
