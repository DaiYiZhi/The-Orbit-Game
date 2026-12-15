extends RefCounted
const AU := 149597870700.0
const NAMES := {
	"sun":"太阳", "mercury":"水星", "venus":"金星", "earth":"地球", "moon":"月球",
	"mars":"火星", "jupiter_barycenter":"木星", "saturn_barycenter":"土星",
	"uranus_barycenter":"天王星", "neptune_barycenter":"海王星", "pluto_barycenter":"冥王星"
}
static func ellipse(r: Vector3, v: Vector3, mu: float, origin: Vector3) -> Dictionary:
	var h := r.cross(v)
	var e := v.cross(h)/mu-r.normalized()
	var inverse_a := 2.0/r.length()-v.length_squared()/mu
	if inverse_a<=0 or e.length_squared()>=1:
		return {}
	var a := 1.0/inverse_a
	var x := e.normalized() if e.length()>1e-5 else r.normalized()
	var y := h.normalized().cross(x)*sqrt(1-e.length_squared())
	var points := PackedVector3Array()
	for i in 193:
		var angle := TAU*i/192
		points.append(origin+a*((cos(angle)-e.length())*x+sin(angle)*y))
	return {"a":a,"points":points}


static func distance(value: float, metric := true) -> String:
	if not metric:
		return str(value)+" u"
	if value>=AU*.08:
		return "%.2f AU"%(value/AU)
	if value>=1e9:
		return "%.2f Gm"%(value/1e9)
	if value>=1000:
		return "%.1f km"%(value/1000)
	if value>=1:
		return "%.1f m"%value
	return "%.1f mm"%(value*1000)
