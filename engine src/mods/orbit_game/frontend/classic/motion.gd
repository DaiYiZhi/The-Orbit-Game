extends RefCounted
## Short, read-only presentation queue for local KIN1 frames. Only render
## between received samples. Neither the simulation clock nor telemetry uses it.
const MAX_FRAMES := 8
const MAX_GAP_US := 250000
var samples: Array[Dictionary] = []
var rows := PackedFloat64Array()
var delta := PackedFloat64Array()
var clock := 0.0
var mix := 0.0
var epoch_usec := 0
var epoch_time := 0.0
var last_received := 0
var speed := 1.0


func clear() -> void:
	samples.clear()
	# Assign, never resize a packed array shared with a history sample.
	rows = PackedFloat64Array()
	delta = PackedFloat64Array()
	mix = 0.0


func add(t: float, state: PackedFloat64Array, header: Dictionary, rate: float, now: int,
		pair_state := PackedFloat64Array()) -> void:
	var layout := [header.get("metadata_revision"),header.get("origin_revision")]
	if header.get("trajectory_break",false):
		clear()
	if not samples.is_empty():
		var previous: Dictionary = samples.back()
		var same_layout: bool = previous.layout == layout
		if (t == previous.t and same_layout and rate == speed and previous.rows == state
				and previous.delta == pair_state and previous.attitudes == header.orientation_xyzw
				and previous.centers == header.centers_m):
			return
		var rounding := maxf(1e-8,absf(t)*1.0e-15)
		if not same_layout or rate != speed or t <= previous.t or t - previous.t > .25*rate+rounding or now < last_received or now-last_received > MAX_GAP_US:
			clear()
	last_received = now
	if samples.is_empty():
		epoch_usec = now
		epoch_time = t
		clock = t
		rows = state
		delta = pair_state
		speed = rate
	else:
		# Let ordinary network jitter change the queue depth, not the rate
		# of motion. Rebase after a larger stall instead of extrapolating.
		var drift := (t-epoch_time)/speed - float(now-epoch_usec)*1e-6
		if absf(drift) > .04:
			epoch_time += (drift-clampf(drift,-.02,.02))*speed
	samples.append({"t":t,"layout":layout,"rows":state,"delta":pair_state,"slots":header.slots,
		"attitudes":header.orientation_xyzw,"centers":header.centers_m})
	if samples.size() > MAX_FRAMES:
		samples.pop_front()


func advance(now: int) -> bool:
	if samples.size() < 2:
		return false
	# Delay one 50 ms physics step plus a rendering interval at 1x.
	var delay := .05*ceilf(speed)/speed + 1./60.
	var target := epoch_time + (float(now-epoch_usec)*1e-6-delay)*speed
	var t := clampf(target,maxf(clock,samples.front().t),samples.back().t)
	if t <= clock:
		return false
	clock = t
	while samples.size() > 1 and samples[1].t <= t:
		samples.pop_front()
	var a: Dictionary = samples[0]
	mix = 0.0
	if samples.size() == 1 or t <= a.t:
		rows = a.rows
		delta = a.delta
		return true
	var b: Dictionary = samples[1]
	var h: float = b.t-a.t
	mix = (t-a.t)/h
	rows = hermite(a.rows,b.rows,h,mix)
	if not a.delta.is_empty():
		delta = hermite(a.delta,b.delta,h,mix)
	return true


static func hermite(a: PackedFloat64Array, b: PackedFloat64Array, h: float, u: float) -> PackedFloat64Array:
	# Use the same cubic and derivative as prediction sampling. Work on
	# displacements in double precision, including when the camera follows a ship.
	var out := PackedFloat64Array()
	out.resize(a.size())
	var blend := u*u*(3.-2.*u)
	var left := h*u*(1.-u)*(1.-u)
	var right := -h*u*u*(1.-u)
	var slope := 6.*u*(1.-u)/h
	var va := (1.-u)*(1.-3.*u)
	var vb := u*(3.*u-2.)
	for i in range(0,a.size(),6):
		for j in range(i,i+3):
			var dr := b[j]-a[j]
			out[j] = a[j]+(blend*dr + left*a[j+3] + right*b[j+3])
			out[j+3] = slope*dr + va*a[j+3] + vb*b[j+3]
	return out


func com(key: String, fallback: Vector3) -> Vector3:
	if samples.size()<2:
		return fallback
	if not samples[0].slots.has(key) or not samples[1].slots.has(key):
		return fallback
	var a = samples[0].centers[samples[0].slots[key]]
	var b = samples[1].centers[samples[1].slots[key]]
	if not a is Array or not b is Array:
		return fallback
	return Vector3(a[0],a[1],a[2]).lerp(Vector3(b[0],b[1],b[2]),mix)


func attitude(key: String, fallback: Quaternion) -> Quaternion:
	if samples.size() < 2:
		return fallback
	if not samples[0].slots.has(key) or not samples[1].slots.has(key):
		return fallback
	var q = samples[0].attitudes[samples[0].slots[key]]
	var target = samples[1].attitudes[samples[1].slots[key]]
	if not q is Array or not target is Array or q.size()!=4 or target.size()!=4:
		return fallback
	var a := Quaternion(q[0],q[1],q[2],q[3]).normalized()
	var b := Quaternion(target[0],target[1],target[2],target[3]).normalized()
	return a.slerp(b,mix).normalized()
