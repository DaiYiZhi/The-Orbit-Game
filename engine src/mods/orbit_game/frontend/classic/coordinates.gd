extends RefCounted
const Lagrange = preload("res://mods/orbit_game/frontend/classic/lagrange.gd")
## The empty display reference is always the session's initial inertial frame.
## A physical rebase is a translation with constant relative velocity.
static func transform(initial: Dictionary, active: Dictionary) -> PackedFloat64Array:
	if initial.is_empty() or active.is_empty() or initial == active:
		return PackedFloat64Array()
	var dt := float(active.epoch_s) - float(initial.epoch_s)
	var result := PackedFloat64Array([0.,0.,0.,0.,0.,0.,active.epoch_s])
	for d in 3:
		result[d] = (active.position_ssb_m[d]-initial.position_ssb_m[d])-dt*initial.velocity_ssb_m_s[d]
		result[d+3] = active.velocity_ssb_m_s[d]-initial.velocity_ssb_m_s[d]
	return result


static func offset(frame: PackedFloat64Array, t: float, k: int) -> float:
	if frame.is_empty():
		return 0.
	return frame[k] if k>=3 else frame[k]+(t-frame[6])*frame[k+3]


static func pair_sign(ids: Array, a: String, b: String) -> int:
	if ids.size()==2:
		if ids[0]==a and ids[1]==b:
			return 1
		if ids[0]==b and ids[1]==a:
			return -1
	return 0


static func virtual_displacement(rows: PackedFloat64Array, slots: Dictionary, a: String, b: String,
		scale: float, frame: PackedFloat64Array, t: float, points: Dictionary, velocity := false) -> PackedFloat64Array:
	var delta := PackedFloat64Array([0.,0.,0.])
	if a==b:
		return delta
	for id in [a,b]:
		if id=="":
			continue
		var k: int = slots.get(id,-1)*6
		if k<0 and not points.has(id):
			return PackedFloat64Array()
		var state := Lagrange.from_rows(points[id],rows,slots) if points.has(id) else rows.slice(k,k+6)
		if state.size()!=6:
			return PackedFloat64Array()
		for i in 3:
			var d := i+3 if velocity else i
			delta[i] += (1. if id==a else -1.)*state[d]
	for i in 3:
		delta[i] *= scale
		if a=="" or b=="":
			delta[i] += (-1. if a=="" else 1.)*offset(frame,t,i+3 if velocity else i)
	return delta


static func displacement(rows: PackedFloat64Array, slots: Dictionary, a: String, b: String,
		scale: float, frame: PackedFloat64Array, t: float, ids: Array, delta: PackedFloat64Array,
		velocity := false) -> PackedFloat64Array:
	var result := PackedFloat64Array([0.,0.,0.])
	var k := 3 if velocity else 0
	var orientation := pair_sign(ids,a,b)
	if orientation and delta.size()==6:
		for d in 3:
			result[d] = orientation*delta[k+d]
		return result
	var i: int = slots.get(a,-1)*6+k
	var j: int = slots.get(b,-1)*6+k
	for d in 3:
		result[d] = ((rows[i+d] if i>=0 else 0.)-(rows[j+d] if j>=0 else 0.))*scale
		if i>=0 and j<0:
			result[d] += offset(frame,t,k+d)
		elif i<0 and j>=0:
			result[d] -= offset(frame,t,k+d)
	return result
