extends RefCounted
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Resolve a common end time from actual forecast directions. The osculating
## period only sizes the request; it never supplies a displayed vertex.
const Sampling = preload("res://mods/orbit_game/frontend/classic/sampling.gd")
var body := ""
var primary := ""
var turns := 0
var completed := 0.
var end := INF
var _key := []
var _times := PackedFloat64Array()
var _angles := PackedFloat64Array()


func reset() -> void:
	body = ""
	primary = ""
	turns = 0
	end = INF
	completed = 0.
	_key.clear()
	_times.clear()
	_angles.clear()


static func period(model, id: String) -> float:
	var f = model.feed
	if not f.ready or not f.metric or not f.slots.has(id):
		return NAN
	var parent: String = model.parent_body(id)
	if parent=="" or not f.slots.has(parent):
		return NAN
	var mass := float(f.bodies[parent].get("m",0.))+float(f.bodies[id].get("m",0.))
	var mu := float(f.info.get("G",0.))*mass*pow(f.scale,3)
	var r: Vector3 = f.relative(id,parent)
	var v: Vector3 = f.relative(id,parent,true)
	if mu<=0. or r.length()<=0. or r.cross(v).length()<=1.e-7*r.length()*v.length():
		return NAN
	var inv := 2./r.length()-v.length_squared()/mu
	if inv<=0. or not is_finite(inv):
		return NAN
	return TAU/sqrt(mu*inv*inv*inv)


func configure(id: String, parent: String, count: int) -> void:
	reset()
	if count>0:
		body = id
		primary = parent
		turns = count


func _measure(feed) -> void:
	_times.clear()
	_angles.clear()
	var previous := Vector3.ZERO
	var angle := 0.
	for segment in Sampling.segments(feed.tracks,body,primary,feed.scale,feed.display_clock):
		var times: PackedFloat64Array = segment.times
		var xyz: PackedFloat64Array = segment.xyz
		if not _times.is_empty() and times[0]!=_times[-1]:
			break
		for i in times.size():
			var p := Vector3(xyz[3*i],xyz[3*i+1],xyz[3*i+2])
			if not p.is_finite() or p.is_zero_approx():
				return
			var direction := p.normalized()
			if not _times.is_empty():
				var step := previous.angle_to(direction)
				if times[i]==_times[-1]:
					if step>.00001:
						return
					continue
				angle += step
			_times.append(times[i])
			_angles.append(angle)
			previous = direction


static func lookup(keys: PackedFloat64Array, values: PackedFloat64Array, x: float) -> float:
	var i := keys.bsearch(x)
	if i<=0:
		return values[0]
	if i>=keys.size():
		return values[-1]
	return lerpf(values[i-1],values[i],(x-keys[i-1])/(keys[i]-keys[i-1]))


func sync(feed) -> void:
	if turns==0:
		return
	var key := [feed.forecast_revision,feed.tracks.is_empty(),feed.info.get("stream_instance_id",""),body,primary]
	if key!=_key:
		_measure(feed)
		_key = key
	var now: float = feed.display_clock
	end = INF
	completed = 0.
	if _times.size()<2 or now>_times[-1] or now<_times[0]-maxf(.5,float(feed.timing.get("time_scale",1.))*.25):
		return
	var angle := lookup(_times,_angles,now)
	completed = minf(turns,(_angles[-1]-angle)/TAU)
	end = lookup(_angles,_times,angle+turns*TAU)


func trim(part: Dictionary) -> Dictionary:
	if turns==0 or part.branch!="base" or not is_finite(end):
		return part
	var times: PackedFloat64Array = part.times
	if times[0]>=end:
		return {}
	if times[-1]<=end:
		return part
	var cut := times.bsearch(end)
	var path := part.duplicate()
	path.times = times.slice(0,cut)
	path.display = part.display.slice(0,cut)
	var point := Sampling._point(part,end,"left")
	if point.is_finite():
		path.times.append(end)
		path.display.append(point)
	return path if path.times.size()>=2 else {}


func caption() -> String:
	if turns==0:
		return ""
	if not is_finite(end):
		return body+Catalog.t("   等待连续预测")
	if completed<turns-.00001:
		return Catalog.t("%s   预测覆盖 %.3f / %d 圈")%[body,completed,turns]
	return Catalog.t("%s   积分轨迹 %d 圈")%[body,turns]
