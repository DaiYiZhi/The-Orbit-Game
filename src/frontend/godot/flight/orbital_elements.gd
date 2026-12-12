extends RefCounted
## Elliptic two-body initial conditions in SI. Do all rotations before the
## wire conversion, without reducing components to Godot Vector3 precision.

static func eccentric_anomaly(mean: float, e: float) -> float:
	mean = fposmod(mean+PI,TAU)-PI
	var low := -PI
	var high := PI
	var angle := mean
	for iteration in 64:
		var residual := angle-e*sin(angle)-mean
		if residual==0.:
			break
		if residual>0.:
			high = angle
		else:
			low = angle
		var trial := angle-residual/(1.-e*cos(angle))
		if absf(trial-angle)<1.e-14:
			return trial
		angle = trial if trial>low and trial<high else (low+high)*.5
	return angle


static func state(gm: float, radius: float, a: float, e: float, inc: float,
		raan: float, argp: float, anomaly: float, dt: float) -> Dictionary:
	for value in [gm,radius,a,e,inc,raan,argp,anomaly,dt]:
		if not is_finite(value):
			return {}
	if gm<=0. or a<=0. or e<0. or e>=1. or a*(1.-e)<=radius:
		return {}
	var root := sqrt(1.-e*e)
	var n := sqrt(gm/(a*a*a))
	var phi := deg_to_rad(anomaly)
	var initial := atan2(root*sin(phi),e+cos(phi))
	var angle := eccentric_anomaly(initial-e*sin(initial)+n*dt,e)
	var speed := a*n/(1.-e*cos(angle))
	var ci := cos(deg_to_rad(inc))
	var si := sin(deg_to_rad(inc))
	var co := cos(deg_to_rad(raan))
	var so := sin(deg_to_rad(raan))
	var cw := cos(deg_to_rad(argp))
	var sw := sin(deg_to_rad(argp))
	var result := {}
	for prefix in ["","v"]:
		var x := a*(cos(angle)-e) if prefix=="" else -speed*sin(angle)
		var y := a*root*sin(angle) if prefix=="" else speed*root*cos(angle)
		var u := cw*x-sw*y
		var v := sw*x+cw*y
		result[prefix+"x"] = co*u-so*ci*v
		result[prefix+"y"] = so*u+co*ci*v
		result[prefix+"z"] = si*v
	return result
