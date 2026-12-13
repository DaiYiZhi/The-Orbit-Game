extends RefCounted
## Display-only linear response about the supplied coasting trajectory. The
## physical state and the trajectory used as a centre stay on the server.
const Sampling = preload("res://flight/sampling.gd")
const ZERO := Basis(Vector3.ZERO,Vector3.ZERO,Vector3.ZERO)
var _corrections: Array[Basis] = []
var _step := 0.
var _start := 0.
var _free: Callable
var _model
var _key := []


static func gradient(r: Vector3, mu: float) -> Basis:
	# Dg(r) = mu/|r|³ (3 uuᵀ - I). Apply this to small offsets rather
	# than subtracting two almost equal single-precision accelerations.
	var u := r.normalized()
	return Basis(3.*u.x*u-Vector3.RIGHT,3.*u.y*u-Vector3.UP,3.*u.z*u-Vector3.BACK)*(mu/pow(r.length(),3))


static func plus(a: Basis, b: Basis) -> Basis:
	return Basis(a.x+b.x,a.y+b.y,a.z+b.z)


func setup(model, start: float, duration: float, radius_at: Callable) -> bool:
	var f = model.feed
	var primary: String = model.primary(model.pilot)
	var mu := float(f.info.get("G",0.))*float(f.bodies.get(primary,{}).get("m",0.))*pow(f.scale,3)
	if not is_finite(mu) or mu<=0. or duration<=0.:
		return false
	var source := Sampling._basis(f.tracks,model.pilot,primary,f.scale,PackedFloat64Array())
	if source.is_empty() or Sampling._gap(source.track,start,start+duration) or Sampling._gap(source.origin,start,start+duration):
		return false
	_model = model
	_start = start
	_free = radius_at
	var key := [model.review.get_instance_id(),model.review.path_revision,model.pilot,primary,start,duration,mu,radius_at.call(duration),radius_at.call(duration*.5)]
	if key==_key:
		return true
	_key.clear()
	_corrections.clear()
	# Integrate the tidal correction only. Analytic thrust displacement
	# retains sub-step burns, the changing mass and exact cutoff time.
	var count := clampi(ceili(duration/5.),16,120)
	_step = duration/count
	var offset := ZERO
	var rate := ZERO
	_corrections.append(offset)
	for i in range(1,count+1):
		var elapsed := i*_step
		var p := Sampling._relative(source,start+elapsed if i<count else start+duration,"left")
		if p.is_empty():
			return false
		var r := Vector3(p[0],p[1],p[2])
		var free: float = radius_at.call(elapsed)
		# Do not extrapolate a local gravity gradient to a different orbit.
		if not r.is_finite() or r.length()<=0. or free>r.length()*.05 or mu*duration*duration>4.*pow(r.length(),3):
			return false
		offset = plus(offset,rate*_step)
		_corrections.append(offset)
		var acceleration := gradient(r,mu)*plus(Basis.IDENTITY*free,offset)
		rate = plus(rate,acceleration*_step)
	_key = key
	return true


func shape(elapsed: float) -> Basis:
	var phase := clampf(elapsed/_step,0.,_corrections.size()-1.)
	var i := mini(floori(phase),_corrections.size()-2)
	var residual := plus(_corrections[i]*(1.-(phase-i)),_corrections[i+1]*(phase-i))
	var displacement := plus(Basis.IDENTITY*float(_free.call(elapsed)),residual)
	return _model.plot.rotation_at(_model,_start+elapsed,"left")*displacement
