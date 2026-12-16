extends RefCounted
## Keep wire coordinates as doubles until subtraction.

const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Coordinates = preload("res://mods/orbit_game/frontend/classic/coordinates.gd")
var lagrange = preload("res://mods/orbit_game/frontend/classic/lagrange.gd").new()
var scene := ""
var frame := {}
var craft_status := {}
var info := {}
var bodies := {}
var order := []
var slots := {}
var by_index := {}
var rows := PackedFloat64Array()
var inertial_shift := PackedFloat64Array()
var pair_ids := []
var pair_state := PackedFloat64Array()
var motion = preload("res://mods/orbit_game/frontend/classic/motion.gd").new()
var replay := {}
var display_rows: PackedFloat64Array:
	get:
		if not replay.is_empty():
			return replay.rows
		return rows if motion.samples.is_empty() else motion.rows
var display_clock: float:
	get:
		if not replay.is_empty():
			return replay.t
		return clock if motion.samples.is_empty() else motion.clock
var timing := {}
var tracks := {}
var sky_paths:Dictionary={}
var forecast_revision := 0
var window := {}
# Event-side knots belong to display tracks. FT3 deltas extend only the
# unmodified fixed-time rail grid retained here.
var clock := 0.0
var scale := 1.0
var metric := false
var ready := false


func relative(a: String, b: String, velocity := false) -> Vector3:
	return _relative(a,b,velocity,false)


func display_relative(a: String, b: String, velocity := false) -> Vector3:
	return _relative(a,b,velocity,true)


func displacement(a: String, b: String, velocity := false, display := false) -> PackedFloat64Array:
	if lagrange.points.has(a) or lagrange.points.has(b):
		var data := display_rows if display else rows
		var dt := display_clock if display else clock
		var frame_shift: PackedFloat64Array = replay.shift if display and not replay.is_empty() else inertial_shift
		return Coordinates.virtual_displacement(data,slots,a,b,scale,frame_shift,dt,lagrange.points,velocity)
	if display and not replay.is_empty():
		return Coordinates.displacement(replay.rows,slots,a,b,scale,replay.shift,replay.t,
				replay.ids,replay.delta,velocity)
	var delayed: bool = display and not motion.samples.is_empty()
	return Coordinates.displacement(display_rows if delayed else rows,slots,a,b,scale,inertial_shift,
			display_clock if delayed else clock,pair_ids,motion.delta if delayed else pair_state,velocity)


func _relative(a: String, b: String, velocity: bool, display: bool) -> Vector3:
	if ready and (lagrange.points.has(a) or lagrange.points.has(b)):
		var offset := displacement(a,b,velocity,display)
		return Vector3(offset[0],offset[1],offset[2]) if not offset.is_empty() else Vector3.INF
	if not ready or not slots.has(a):
		return Vector3.ZERO
	if (b!="" or (inertial_shift.is_empty() and replay.is_empty())) and not Coordinates.pair_sign(pair_ids,a,b):
		var state := display_rows if display else rows
		var k := 3 if velocity else 0
		return relative_rows(state,slots[a]*6+k,state,slots.get(b,-1)*6+k,scale)
	var p := displacement(a,b,velocity,display)
	return Vector3(p[0],p[1],p[2])


static func relative_rows(a, i: int, b, j: int, factor: float) -> Vector3:
	if j < 0:
		return Vector3(a[i]*factor, a[i+1]*factor, a[i+2]*factor)
	return Vector3((a[i]-b[j])*factor, (a[i+1]-b[j+1])*factor, (a[i+2]-b[j+2])*factor)
