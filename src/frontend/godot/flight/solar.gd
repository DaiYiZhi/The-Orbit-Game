extends RefCounted
## Frozen scenery for practice. The actual lunar exercise stays in metres about the Moon.
const Geo = preload("res://flight/geometry.gd")
const AU := 149597870700.0
const NAMES := {
	"sun":"太阳", "mercury":"水星", "venus":"金星", "earth":"地球", "moon":"月球",
	"mars":"火星", "jupiter_barycenter":"木星", "saturn_barycenter":"土星",
	"uranus_barycenter":"天王星", "neptune_barycenter":"海王星", "pluto_barycenter":"冥王星"
}
var objects := {}
var rings := {}
var moon_position := Vector3.ZERO
var lunar_velocity := Vector3.ZERO
var epoch := ""
var full := 1.4e13


static func difference(a: Array, b: Array) -> Vector3:
	return Vector3((a[0]-b[0])*.01,(a[1]-b[1])*.01,(a[2]-b[2])*.01)


func _init() -> void:
	var root := OS.get_environment("THE_ORBIT_GAME_EXAMPLES_ROOT")
	var file := root.path_join("inputs/solar_system_de440.json")
	if not root.is_empty() and FileAccess.file_exists(file):
		var source = JSON.parse_string(FileAccess.get_file_as_string(file))
		if source is Dictionary and source.get("schema") in ["the_orbit_game.solar_system.snapshot.v1","cde2.solar_system.snapshot.v1"]:
			var rows := {}
			for item in source.bodies:
				rows[item.body_id] = item
			if rows.has("sun") and rows.has("moon") and rows.has("earth"):
				epoch = source.epoch
				for key in rows:
					var body: Dictionary = rows[key]
					var pos := difference(body.position_cm,rows.moon.position_cm)
					objects[key] = {"p":pos,"r":body.radius_cm*.01,"label":NAMES.get(key,body.display_name)}
					full = maxf(full,2.55*pos.length())
					if key=="sun" or (not NAMES.has(key) and not body.tags.has("parent_body_id")):
						continue
					var parent: Dictionary = rows.get(body.tags.get("parent_body_id","sun"),rows.sun)
					var r := difference(body.position_cm,parent.position_cm)
					var v := difference(body.velocity_cm_s,parent.velocity_cm_s)
					var origin := difference(parent.position_cm,rows.moon.position_cm)
					rings[key] = ellipse(r,v,6.67430e-11*parent.mass_kg,origin)
					if key=="moon":
						moon_position = r
						lunar_velocity = v
				return
	# A standalone copy of the Godot project may lack the optional examples directory.
	moon_position = Geo.earth_to_moon(0)
	lunar_velocity = Vector3.BACK.cross(moon_position)*2.66e-6
	objects = {"moon":{"p":Vector3.ZERO,"r":Geo.MOON,"label":"月球"},
		"earth":{"p":-moon_position,"r":6371000.0,"label":"地球"}}
	full = 1.1e9


## Osculating ellipses are visual guides only. No second integration loop.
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
