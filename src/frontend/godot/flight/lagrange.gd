extends RefCounted
## Instantaneous circular restricted three-body reference points. The stream's
## catalogue, physical particle indices and command IDs stay untouched.
var points := {}
var systems := {}
var visible_pair := ""


static func root(mu: float, lo: float, hi: float) -> float:
	# Unit separation, primary at 0 and secondary at 1. Each of the three
	# open intervals has a strictly increasing force balance function.
	for i in 64:
		var x := (lo+hi)*.5
		if x==lo or x==hi:
			break
		var y := x-1.
		var force := x-mu-(1.-mu)*signf(x)/(x*x)-mu*signf(y)/(y*y)
		if force>0.:
			hi = x
		else:
			lo = x
	return (lo+hi)*.5


func configure(model) -> void:
	points.clear()
	systems.clear()
	var feed = model.feed
	for secondary in model.world_ids:
		var primary: String = model.parent_body(secondary)
		if primary=="" or model.is_ship(primary):
			continue
		var a := float(feed.bodies[primary].get("m",0.))
		var b := float(feed.bodies[secondary].get("m",0.))
		if not (a>=b and b>0. and is_finite(a+b)):
			continue
		var mu := b/(a+b)
		var pair: String = primary+"/"+secondary
		var name: String = model.label(primary)+"·"+model.label(secondary)
		var ids := []
		var roots := [root(mu,0.,1.),root(mu,1.,3.),root(mu,-2.,0.),.5,.5]
		for i in 5:
			var id: String = "L%d/"%(i+1)+pair
			if feed.slots.has(id):
				continue
			points[id] = {"a":primary,"b":secondary,"pair":pair,"name":name+" L%d"%(i+1),
				"n":i+1,"x":roots[i],"y":0. if i<3 else sqrt(.75)*(1. if i==3 else -1.)}
			ids.append(id)
		if not ids.is_empty():
			systems[pair] = {"name":name,"ids":ids}
	if not systems.has(visible_pair):
		visible_pair = ""


func visible_ids() -> Array:
	return systems[visible_pair].ids if systems.has(visible_pair) else []


static func cross(a: PackedFloat64Array, b: PackedFloat64Array) -> PackedFloat64Array:
	return PackedFloat64Array([a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]])


static func state(spec: Dictionary, a: PackedFloat64Array, b: PackedFloat64Array) -> PackedFloat64Array:
	# State in the input coordinates and units. For L4/L5, rotate about
	# the pair's instantaneous orbital normal, neglecting plane precession.
	if a.size()<3 or b.size()<3:
		return PackedFloat64Array()
	var n := mini(a.size(),b.size())
	var r := PackedFloat64Array()
	for i in n:
		r.append(b[i]-a[i])
	if r[0]*r[0]+r[1]*r[1]+r[2]*r[2]<=0.:
		return PackedFloat64Array()
	var side := PackedFloat64Array()
	if spec.y!=0.:
		if n!=6:
			return PackedFloat64Array()
		var velocity := r.slice(3)
		var h := cross(r,velocity)
		var length := sqrt(h[0]*h[0]+h[1]*h[1]+h[2]*h[2])
		if not is_finite(length) or length<=0.:
			return PackedFloat64Array()
		for i in 3:
			h[i] /= length
		side = cross(h,r)
		side.append_array(cross(h,velocity))
	for i in n:
		r[i] = a[i]+spec.x*r[i]+(spec.y*side[i] if not side.is_empty() else 0.)
	return r


static func from_rows(spec: Dictionary, rows: PackedFloat64Array, slots: Dictionary) -> PackedFloat64Array:
	if not slots.has(spec.a) or not slots.has(spec.b):
		return PackedFloat64Array()
	var i: int = slots[spec.a]*6
	var j: int = slots[spec.b]*6
	return state(spec,rows.slice(i,i+6),rows.slice(j,j+6))
