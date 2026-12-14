extends RefCounted
## Display-only frame. Every branch uses the original trajectory of P, even
## when P is the controlled vessel and its draft leaves that trajectory.
const Sampling = preload("res://flight/sampling.gd")
const Geo = preload("res://flight/geometry.gd")
var zero_shift := PackedFloat64Array([0.,0.,0.])
var anchor := ""
var primary := ""
var rotating := true
var valid := false
var reason := ""
var axes := Basis.IDENTITY
var spacing := 0.
var grid := true
var drops := true
var sphere := true
var cone := true
var plane_offset := 0.
var crossings := true
var proximity := true
var section_focus := Vector3.ZERO


func reset() -> void:
	anchor = ""
	primary = ""
	valid = false
	reason = ""
	axes = Basis.IDENTITY
	spacing = 0.
	rotating = true
	grid = true
	drops = true
	sphere = true
	cone = true
	plane_offset = 0.
	crossings = true
	proximity = true
	section_focus = Vector3.ZERO


func active() -> bool:
	return not anchor.is_empty()


func choose(model, id: String) -> void:
	section_focus = Vector3.ZERO
	anchor = id
	primary = model.primary(id) if model.is_ship(id) else model.feed.bodies.get(id,{}).get("tags",{}).get("parent_body_id","")
	if primary==anchor or not model.feed.slots.has(primary):
		primary = ""
	rotating = primary!=""
	spacing = 0.
	sync(model)


func sync(model) -> void:
	valid = false
	reason = ""
	axes = Basis.IDENTITY
	if not active():
		return
	var feed = model.feed
	if not feed.ready or not feed.slots.has(anchor):
		reason = "基准状态缺失，请重新选择"
		return
	if rotating:
		if not feed.slots.has(primary):
			reason = "缺少主星，请使用固定轴"
			return
		var b := Geo.rtn(feed.display_relative(anchor,primary),feed.display_relative(anchor,primary,true))
		if not b.is_finite() or b.determinant()<.5:
			reason = "随轨轴退化，请使用固定轴"
			return
		axes = b
	valid = true


func grid_step(span: float) -> float:
	# Hysteresis keeps neighbouring wheel ticks from alternating two grids.
	if spacing>0. and span/spacing>=7. and span/spacing<=17.:
		return spacing
	var unit := pow(10.,floorf(log(span/11.)/log(10.)))
	for multiplier in [1.,2.,2.5,5.,10.]:
		spacing = unit*multiplier
		if spacing>=span/15.:
			break
	return spacing


static func unit(x: float, y: float, z: float) -> PackedFloat64Array:
	var length := sqrt(x*x+y*y+z*z)
	if length<=0. or not is_finite(length):
		return PackedFloat64Array()
	return PackedFloat64Array([x/length,y/length,z/length])


static func cross(a: PackedFloat64Array, b: PackedFloat64Array) -> PackedFloat64Array:
	return PackedFloat64Array([a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]])


static func components(state: PackedFloat64Array, xyz: PackedFloat64Array) -> PackedFloat64Array:
	# Godot Vector3 and Basis normally store floats. Do all three dot products
	# in double precision before handing the small relative vectors to Godot.
	var q := PackedFloat64Array()
	if state.size()!=6 or xyz.size()<3:
		return q
	var r := unit(state[0],state[1],state[2])
	var v := unit(state[3],state[4],state[5])
	if r.is_empty() or v.is_empty():
		return q
	var n := cross(r,v)
	if n[0]*n[0]+n[1]*n[1]+n[2]*n[2]<=1.e-14:
		return q
	n = unit(n[0],n[1],n[2])
	for axis in [r,cross(n,r),n]:
		q.append(axis[0]*xyz[0]+axis[1]*xyz[1]+axis[2]*xyz[2])
	return q


static func project(t: float, side: String, source: Dictionary, frame: Dictionary) -> PackedFloat64Array:
	var p := Sampling._relative(source,t,side)
	if frame.is_empty() or p.is_empty():
		return p
	return components(Sampling._relative(frame,t,side,true),p)


func projection(model, id: String, branch: String) -> Dictionary:
	var f = model.feed
	var tracks: Dictionary = f.tracks
	var source := {}
	if branch in ["draft","ideal"]:
		# Draft tracks are in metres. Use the original P and C as common
		# references, never the draft's version of the controlled P.
		var preview: Dictionary = model.review.tracks_for(f,branch)
		if not preview.has(id) or not tracks.has(anchor):
			return {}
		var moving: Dictionary = preview[id]
		if not Sampling.same_generation(moving,preview.get(anchor,{})):
			return {}
		source = {"track":moving,"origin":tracks[anchor],"scale":1.,"origin_scale":f.scale,"frame":PackedFloat64Array()}
	else:
		source = Sampling._basis(tracks,id,anchor,f.scale,PackedFloat64Array())
	if source.is_empty():
		return {}
	var frame := {}
	var supports := [source.track,source.origin]
	if rotating:
		frame = Sampling._basis(tracks,anchor,primary,f.scale,PackedFloat64Array())
		if frame.is_empty() or frame.track.stride!=7 or frame.origin.get("stride",7)!=7:
			return {}
		supports.append_array([frame.track,frame.origin])
	return {"track":source.track,"origin":source.origin,"supports":supports,"sample_at":project.bind(source,frame)}


func sample(model, id: String, t: float, side: String, branch: String) -> PackedFloat64Array:
	var basis := projection(model,id,branch)
	if basis.is_empty():
		return PackedFloat64Array()
	return basis.sample_at.call(t,side)


func rotation_at(model, t: float, edge: String) -> Basis:
	if not rotating:
		return Basis.IDENTITY
	var f = model.feed
	var row := Sampling.relative(f.tracks,anchor,primary,t,edge,f.scale,f.inertial_shift)
	if row.size()!=6:
		return Basis(Vector3.ZERO,Vector3.ZERO,Vector3.ZERO)
	return axes*Geo.rtn(Vector3(row[0],row[1],row[2]),Vector3(row[3],row[4],row[5])).transposed()
