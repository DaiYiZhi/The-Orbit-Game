extends RefCounted
const Coordinates = preload("res://mods/orbit_game/frontend/classic/coordinates.gd")
const Lagrange = preload("res://mods/orbit_game/frontend/classic/lagrange.gd")
## Keep packed doubles through both reference and camera subtraction. Equal-time
## knots represent left and right states. A gap is an open interval (t0,t1).
static func bind_events(tracks: Dictionary, events: Array) -> void:
	if events.is_empty():
		return
	var knots := {}
	for event in events:
		var left: Dictionary = event.get("left", {})
		var right: Dictionary = event.get("right", {})
		for id in left:
			if not tracks.has(id) or not right.has(id):
				continue
			var track: Dictionary = tracks[id]
			var a: PackedFloat64Array = track.a
			var stride := int(track.stride)
			var t := float(event.time_s)
			# JSON decimal parsing can differ from the FT2 double by one ULP.
			# Only an explicit matching sample index authorizes replacing a knot.
			var index := int(event.get("sample_index",-1))*stride
			if index>=0 and index<a.size() and t!=a[index] and absf(t-a[index])<=absf(t)*4.45e-16:
				if not track.has("event_aliases"):
					track.event_aliases = {}
				track.event_aliases[t] = a[index]
				t = a[index]
			if a.is_empty() or t < a[0] or t > a[a.size()-stride]:
				continue
			if not knots.has(id):
				knots[id] = {}
			var pair := PackedFloat64Array()
			for v in [left[id], right[id]]:
				pair.append(t)
				pair.append_array(PackedFloat64Array(v[0]))
				if stride == 7:
					pair.append_array(PackedFloat64Array(v[1]))
			knots[id][t] = pair
	for id in knots:
		var times: Array = knots[id].keys()
		times.sort()
		var a: PackedFloat64Array = tracks[id].a
		var stride := int(tracks[id].stride)
		var updated := PackedFloat64Array()
		var at := 0
		for t in times:
			var start := at
			while at < a.size() and a[at] < t:
				at += stride
			updated.append_array(a.slice(start,at))
			updated.append_array(knots[id][t])
			while at < a.size() and a[at] == t:
				at += stride
		updated.append_array(a.slice(at))
		tracks[id].a = updated


## Keep the differential particle separate from the absolute tracks. Both
## directions share one Hermite curve and both sides of every burn.
static func bind_pair(tracks: Dictionary, ids: Array, data: PackedFloat64Array, events: Array) -> bool:
	if ids.size()!=2 or ids[0]==ids[1] or not tracks.has(ids[0]) or not tracks.has(ids[1]):
		return false
	var track := {"stride":7,"a":data}
	var cuts := []
	for event in events:
		var pair: Dictionary = event.get("pair_delta",{})
		if pair.has("left") and pair.has("right"):
			cuts.append({"time_s":event.time_s,"sample_index":event.get("sample_index",-1),
					"left":{"delta":pair.left},"right":{"delta":pair.right}})
	bind_events({"delta":track},cuts)
	tracks[ids[0]].pair = {"other":ids[1],"track":track,"factor":1.}
	tracks[ids[1]].pair = {"other":ids[0],"track":track,"factor":-1.}
	return true


## The solver returns the right limit at an impulse. Reconstruct the incoming
## tangent only at an exact matching sample, leaving timeline and fuel intact.
static func split_impulses(track:Dictionary,nodes:Array,epoch:float) -> void:
	var kicks:Dictionary={}
	for node in nodes:
		if node.kind!="impulse":
			continue
		var t:float=epoch+float(node.at_s)
		var dv:PackedFloat64Array=kicks.get(t,PackedFloat64Array([0.,0.,0.]))
		for k in 3:
			dv[k]+=node.vector[k]
		kicks[t]=dv
	if kicks.is_empty():
		return
	var raw:PackedFloat64Array=track.a
	var split:=PackedFloat64Array()
	var start:=0
	for i in range(7,raw.size(),7):
		if not kicks.has(raw[i]):
			continue
		split.append_array(raw.slice(start,i+7))
		for k in 3:
			split[split.size()-3+k]-=kicks[raw[i]][k]
		start=i
	split.append_array(raw.slice(start))
	track.a=split


## A bounded transfer preview may span thousands of revolutions while waiting
## for departure. Never interpolate an unresolved orbit as a single giant loop.
static func mark_sparse_arcs(track:Dictionary,primary:Dictionary) -> void:
	var a:PackedFloat64Array=track.a
	var b:PackedFloat64Array=primary.a
	if a.size()>b.size():
		return
	var gaps:Array=[]
	for i in range(0,a.size()-7,7):
		if a[i]!=b[i] or a[i+7]!=b[i+7]:
			return
		var dt:=a[i+7]-a[i]
		var r2:=0.
		var v2:=0.
		var end_r2:=0.
		var end_v2:=0.
		for k in range(i+1,i+4):
			r2+=(a[k]-b[k])**2
			v2+=(a[k+3]-b[k+3])**2
			end_r2+=(a[k+7]-b[k+7])**2
			end_v2+=(a[k+10]-b[k+10])**2
		# A resolved fast departure can have a large speed/radius ratio at
		# one end. Require both ends to be undersampled before dropping it.
		if r2>0. and end_r2>0. and dt*dt*v2>r2*4. and dt*dt*end_v2>end_r2*4.:
			gaps.append([a[i],a[i+7]])
	if not gaps.is_empty():
		track.gaps=gaps
		track.ordered_gaps=true


static func preview_tracks(preview: Dictionary) -> Dictionary:
	var tracks := {}
	var times: Array = preview.get("times_s", [])
	var positions: Dictionary = preview.get("tracks_m", {})
	for id in positions:
		var velocity: Array = preview.get("velocities_m_s", {}).get(id, [])
		var full := not velocity.is_empty() and velocity.size() == times.size()
		if times.is_empty() or positions[id].size() != times.size():
			continue
		var a := PackedFloat64Array()
		for i in times.size():
			a.append(times[i])
			a.append_array(PackedFloat64Array(positions[id][i]))
			if full:
				a.append_array(PackedFloat64Array(velocity[i]))
		tracks[id] = {"a":a, "stride":7 if full else 4,
				"snapshot_id":preview.get("snapshot_id",""), "trajectory_id":preview.get("trajectory_id","")}
	if preview.has("pair_delta"):
		var delta := PackedFloat64Array()
		var pair: Dictionary = preview.pair_delta
		if pair.get("states",[]).size()!=times.size():
			return {}
		for i in times.size():
			if pair.states[i].size()!=6:
				return {}
			delta.append(times[i])
			delta.append_array(PackedFloat64Array(pair.states[i]))
		if not bind_pair(tracks,pair.get("ids",[]),delta,preview.get("trajectory_events",[])):
			return {}
	bind_events(tracks,preview.get("trajectory_events",[]))
	return tracks


static func _gap(track: Dictionary, start: float, end: float) -> bool:
	if track.get("ordered_gaps",false):
		var gaps:Array=track.gaps
		var lo:=0
		var hi:=gaps.size()
		while lo<hi:
			var mid:=(lo+hi)/2
			if gaps[mid][1]<=start:
				lo=mid+1
			else:
				hi=mid
		return lo<gaps.size() and end>gaps[lo][0]
	for gap in track.get("gaps",[]):
		if start < gap[1] and end > gap[0]:
			return true
	return false


static func same_generation(a: Dictionary, b: Dictionary) -> bool:
	for key in ["snapshot_id","trajectory_id"]:
		if not b.is_empty() and a.get(key,"") != b.get(key,""):
			return false
	return true


static func sample(track: Dictionary, t: float, side := "left") -> PackedFloat64Array:
	var empty := PackedFloat64Array()
	if track.is_empty() or not is_finite(t):
		return empty
	if track.has("lagrange"):
		return Lagrange.state(track.lagrange,sample(track.first,t,side),sample(track.second,t,side))
	var a: PackedFloat64Array = track.a
	var s := int(track.stride)
	if track.has("event_aliases"):
		t = track.event_aliases.get(t,t)
	if s not in [4,7] or a.size() < s or a.size()%s != 0 or t < a[0] or t > a[a.size()-s] or _gap(track,t,t):
		return empty
	var lo := 0
	var hi := a.size()/s
	while lo+1 < hi:
		var mid := (lo+hi)/2
		if a[mid*s] <= t:
			lo = mid
		else:
			hi = mid
	var i := lo*s
	if a[i] == t:
		if side == "left":
			while i >= s and a[i-s] == t:
				i -= s
		return a.slice(i+1,i+s)
	var j := i+s
	if j >= a.size() or a[j] <= a[i] or _gap(track,a[i],a[j]):
		return empty
	var p := a.slice(i+1,i+s)
	var dt := a[j]-a[i]
	var u := (t-a[i])/dt
	for d in 3:
		var change := a[j+1+d]-p[d]
		if s == 4:
			p[d] += change*u
		else:
			var va := p[3+d]
			var vb := a[j+4+d]
			p[d] += change*u*u*(3-2*u) + dt*u*(1-u)*((1-u)*va-u*vb)
			p[3+d] = 6*u*(1-u)*change/dt + (1-u)*(1-3*u)*va + u*(3*u-2)*vb
	return p


static func with_point(tracks: Dictionary, id: String, points: Dictionary) -> Dictionary:
	if not points.has(id) or tracks.has(id):
		return tracks
	var spec: Dictionary = points[id]
	var first: Dictionary = tracks.get(spec.a,{})
	var second: Dictionary = tracks.get(spec.b,{})
	if first.is_empty() or second.is_empty() or not same_generation(first,second):
		return tracks
	var result := tracks.duplicate()
	var virtual := first.duplicate()
	virtual.erase("pair")
	virtual.merge({"lagrange":spec,"first":first,"second":second})
	virtual.stride = mini(first.stride,second.stride)
	result[id] = virtual
	return result


static func _basis(tracks: Dictionary, id: String, ref: String, scale: float, frame: PackedFloat64Array) -> Dictionary:
	if not tracks.has(id) or (ref!="" and not tracks.has(ref)):
		return {}
	var track: Dictionary = tracks[id]
	var origin: Dictionary = tracks.get(ref,{}) if ref!="" else {}
	if not same_generation(track,origin):
		return {}
	if track.has("pair") and track.pair.other==ref:
		return {"track":track.pair.track,"origin":{},"scale":track.pair.factor,"frame":PackedFloat64Array()}
	var group := {"track":track,"origin":origin,"scale":scale,"frame":frame if ref=="" else PackedFloat64Array()}
	if track.has("lagrange") or origin.has("lagrange"):
		group.supports = []
		for item in [track,origin]:
			if item.has("lagrange"):
				group.supports.append_array([item.first,item.second])
			else:
				group.supports.append(item)
	return group


static func relative(tracks: Dictionary, id: String, ref: String, t: float, side: String,
		scale: float, frame: PackedFloat64Array) -> PackedFloat64Array:
	var basis := _basis(tracks,id,ref,scale,frame)
	return _relative(basis,t,side,true) if not basis.is_empty() else PackedFloat64Array()


static func _relative(group: Dictionary, t: float, side: String, velocity := false) -> PackedFloat64Array:
	if group.has("sample_at"):
		return group.sample_at.call(t,side)
	var p := sample(group.track,t,side)
	if p.is_empty():
		return p
	var q := PackedFloat64Array()
	if not group.origin.is_empty():
		q = sample(group.origin,t,side)
		if q.is_empty():
			return q
	if not velocity or q.size()==3:
		p.resize(3)
	for d in p.size():
		if group.has("origin_scale") and group.origin_scale!=group.scale:
			p[d] = p[d]*group.scale-q[d]*group.origin_scale
		else:
			p[d] = (p[d]-(q[d] if not q.is_empty() else 0.))*group.scale
		if not group.frame.is_empty():
			p[d] += Coordinates.offset(group.frame,t,d)
	return p


## Only cast to the renderer's float32 Vector3 after adding the current
## reference-to-camera translation. At 1 AU these terms can cancel to millimetres.
static func translated(p, q, scale: float, shift: PackedFloat64Array) -> Vector3:
	if q.is_empty():
		return Vector3(p[0]*scale+shift[0],p[1]*scale+shift[1],p[2]*scale+shift[2])
	return Vector3((p[0]-q[0])*scale+shift[0],(p[1]-q[1])*scale+shift[1],(p[2]-q[2])*scale+shift[2])


static func rebase(group: Dictionary, shift: PackedFloat64Array) -> PackedVector3Array:
	if group.has("display") and group.get("shift")==shift:
		return group.display
	var raw: PackedFloat64Array = group.xyz
	var vertices := PackedVector3Array()
	vertices.resize(raw.size()/3)
	for i in vertices.size():
		var j := i*3
		vertices[i] = Vector3(raw[j]+shift[0],raw[j+1]+shift[1],raw[j+2]+shift[2])
	group.shift = shift.duplicate()
	group.display = vertices
	return vertices


static func _append(group: Dictionary, t: float, xyz: PackedFloat64Array) -> void:
	group.xyz.append_array(xyz)
	group.times.append(t)


## Synchronized state columns can skip sorting, merging and binary searches.
## Keep the general path for gaps, jumps and independent reference timelines.
static func _shared_segment(base:Dictionary,id:String,since:float) -> Dictionary:
	if base.has("sample_at") or base.has("supports") or base.has("origin_scale") or not base.frame.is_empty():
		return {}
	if base.track.get("stride",0)!=7 or base.origin.get("stride",7)!=7 or base.track.has("gaps") or base.origin.has("gaps"):
		return {}
	var a:PackedFloat64Array=base.track.a
	var b:PackedFloat64Array=base.origin.get("a",PackedFloat64Array())
	if a.size()<14 or a.size()%7 or a[0]<since or (not b.is_empty() and a.size()!=b.size()):
		return {}
	var times:=PackedFloat64Array()
	var xyz:=PackedFloat64Array()
	var velocity:=PackedFloat64Array()
	times.resize(a.size()/7)
	xyz.resize(times.size()*3)
	velocity.resize(xyz.size())
	for i in times.size():
		var at:=i*7
		times[i]=a[at]
		if not is_finite(a[at]) or (at and a[at]<=a[at-7]) or (not b.is_empty() and b[at]!=a[at]):
			return {}
		for k in 3:
			xyz[3*i+k]=(a[at+1+k]-(0. if b.is_empty() else b[at+1+k]))*base.scale
			velocity[3*i+k]=(a[at+4+k]-(0. if b.is_empty() else b[at+4+k]))*base.scale
	base.id=id
	base.branch="base"
	base.times=times
	base.xyz=xyz
	base.velocity=velocity
	return base


static func segments(tracks: Dictionary, id: String, ref: String, scale: float, since: float,
		frame := PackedFloat64Array(), projection := {}) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var base := projection if not projection.is_empty() else _basis(tracks,id,ref,scale,frame)
	if base.is_empty():
		return result
	var sky:=_shared_segment(base,id,since)
	if not sky.is_empty():
		result.append(sky)
		return result
	var track: Dictionary = base.track
	var origin: Dictionary = base.origin
	var knots := {}
	var supports: Array = base.get("supports",[track,origin])
	for item in supports:
		if item.is_empty():
			continue
		var a: PackedFloat64Array = item.a
		var stride := int(item.stride)
		if stride not in [4,7] or a.size() < stride or a.size()%stride != 0:
			return result
		if since > a[0] and since < a[a.size()-stride] and not knots.has(since):
			knots[since] = false
		for i in range(0,a.size(),stride):
			if not is_finite(a[i]) or (i >= stride and a[i] < a[i-stride]):
				return result
			if a[i] >= since:
				knots[a[i]] = knots.get(a[i],false) or (i >= stride and a[i-stride] == a[i])
	var times: Array = knots.keys()
	times.sort()
	base.id = id
	base.branch = "base"
	var group := {}
	for i in range(1,times.size()):
		var start: float = times[i-1]
		var end: float = times[i]
		if supports.any(func(item): return _gap(item,start,end)):
			group = {}
			continue
		if group.is_empty() or knots[start]:
			var p := _relative(base,start,"right")
			if p.is_empty():
				group = {}
				continue
			group = base.duplicate()
			group.xyz = PackedFloat64Array()
			group.times = PackedFloat64Array()
			_append(group,start,p)
		var q := _relative(base,end,"left")
		if q.is_empty():
			group = {}
			continue
		var first: bool = group.times.size()==1
		_append(group,end,q)
		if first:
			result.append(group)
	return result


static func _point(group: Dictionary, t: float, side: String) -> Vector3:
	if group.has("live_at") and t == group.live_at:
		return group.display[0]
	var xyz := _relative(group,t,side)
	if xyz.is_empty():
		return Vector3.INF
	if group.has("shift"):
		return translated(xyz,[],1.,group.shift)
	return Vector3(xyz[0],xyz[1],xyz[2])


## Draw and pick the very same time slice. Preserve the incoming grid and
## exact event knots for readouts, even while the display clock is delayed.
static func display_group(group: Dictionary, shift: PackedFloat64Array, now: float, live: Vector3, span: float,
		height: float, center:=Vector3.ZERO) -> Dictionary:
	var times: PackedFloat64Array = group.times
	if times.is_empty():
		return {}
	var history: bool = group.branch == "history"
	if (history and times[0]>=now) or (not history and times[-1]<=now):
		return {}
	if history:
		var history_points := rebase(group,shift)
		# Never extend a prior history strip through a cut or missing reference.
		if times[-1]<=now and (not group.ongoing or times[-1]==now):
			return group
		var stop := times.bsearch(now)
		var clipped := {"branch":"history","id":group.id,"display":history_points.slice(0,stop)}
		clipped.display.append(live)
		return clipped
	# Flatten each continuous strip independently. Never bridge an impulse or
	# a missing reference. Keep picking on exactly the vertices sent to draw.
	var extent := maxf(span,1.e-12)
	var tolerance:=extent*.45/maxf(1.,height)
	var points:PackedVector3Array
	if group.track.get("stride",4)==7 or group.origin.get("stride",4)==7:
		var detail:=_curve(group,tolerance,shift,center,extent)
		times=detail.times
		points=rebase(detail,shift)
		group.shift=detail.shift
	else:
		points=rebase(group,shift)
	if times[0]>now:
		var future:=group.duplicate()
		future.times=times
		future.display=points
		return future
	var cached: Dictionary = group.get("clip",{})
	if not cached.is_empty() and cached.live_at==now and cached.shift==shift and cached.span==span and cached.height==height and cached.live==live and cached.center==center:
		return cached
	group.erase("clip")
	var part := group.duplicate()
	part.live_at = now
	part.span = span
	part.height = height
	part.center = center
	part.live = live
	if group.branch in ["draft","ideal"]:
		# A draft is a separate branch. Its anchor comes from its own state.
		live = _point(group,now,"right")
	var first := times.bsearch(now,false)
	var prefix := PackedVector3Array([live])
	var stamps := PackedFloat64Array([now])
	if live.is_finite() and live.distance_squared_to(center) < 16.*extent*extent:
		# At ship scale, the first 20 s knot can be kilometres behind the
		# eye. Keep a small visible neighborhood, then subdivide just that
		# arc using a bounded chord-error test at the focal plane.
		var stop: float = times[first]
		var next := points[first]
		var chord := live.distance_to(next)
		var short := chord > extent
		if short:
			stop = lerpf(now,stop,extent/chord)
			next = _point(group,stop,"right")
			if not next.is_finite():
				stop=now
		if stop>now:
			if group.track.get("stride",4) == 7 or group.origin.get("stride",4) == 7:
				_refine_head(group,prefix,stamps,now,stop,live,next,tolerance,0)
			if short and stop<times[first]:
				prefix.append(next)
				stamps.append(stop)
	prefix.append_array(points.slice(first))
	stamps.append_array(times.slice(first))
	part.display = prefix
	part.times = stamps
	group.clip = part
	return part


## Use two interior samples so a change of curvature at the midpoint cannot
## hide an S-shaped arc. All differences are taken before the Vector3 cast.
static func _curve(group:Dictionary,tolerance:float,shift:PackedFloat64Array,center:Vector3,extent:float) -> Dictionary:
	var level:=floori(log(tolerance)/log(2.))
	var origin:=PackedFloat64Array([center.x-shift[0],center.y-shift[1],center.z-shift[2]])
	if group.has("curve") and group.curve.level==level:
		var prior:PackedFloat64Array=group.curve.origin
		if absf(prior[0]-origin[0])<extent and absf(prior[1]-origin[1])<extent and absf(prior[2]-origin[2])<extent:
			return group.curve
	var times:PackedFloat64Array=group.times
	var raw:PackedFloat64Array=group.xyz
	var result:={"level":level,"origin":origin,"times":PackedFloat64Array(),"xyz":PackedFloat64Array()}
	if group.has("velocity"):
		_shared_curve(result,times,raw,group.velocity,pow(2.,level),extent*6.)
		group.curve=result
		return result
	var a:=raw.slice(0,3)
	_append(result,times[0],a)
	var limit:=pow(2.,level)
	# Reserve all original knots. Only the extra display vertices are bounded.
	var extra:=8192
	for i in range(1,times.size()):
		var b:=raw.slice(3*i,3*i+3)
		var before:int=result.times.size()
		if extra>0:
			_subdivide(group,result,times[i-1],times[i],a,b,limit,0,extra,extent*6.)
		extra-=result.times.size()-before
		_append(result,times[i],b)
		a=b
	group.curve=result
	return result


## For a cubic Hermite segment, the maximum norm of the second derivative
## occurs at an endpoint. Chord error on n equal pieces is at most M/(8 n²).
static func _shared_curve(out:Dictionary,t:PackedFloat64Array,x:PackedFloat64Array,v:PackedFloat64Array,
		tolerance:float,radius:float) -> void:
	var extra:=8192
	var origin:PackedFloat64Array=out.origin
	var points:=PackedFloat64Array()
	var knots:=PackedFloat64Array()
	var last:=0
	for i in range(1,t.size()):
		var j:=3*i
		var dt:=t[i]-t[i-1]
		var outside:=false
		var a:=0.
		var b:=0.
		for k in range(j,j+3):
			var u:=v[k-3]*dt
			var w:=v[k]*dt
			var left:=x[k-3]-origin[k-j]
			var right:=x[k]-origin[k-j]
			if minf(minf(left,right),minf(left+u/3.,right-w/3.))>radius or maxf(maxf(left,right),maxf(left+u/3.,right-w/3.))< -radius:
				outside=true
				break
			var chord:=6.*(x[k]-x[k-3])
			var d0:=chord-4.*u-2.*w
			var d1:=-chord+2.*u+4.*w
			a+=d0*d0
			b+=d1*d1
		if outside or maxf(a,b)<=64.*tolerance*tolerance:
			continue
		var steps:=clampi(ceili(sqrt(sqrt(maxf(a,b))/(8.*tolerance))),1,mini(256,extra+1))
		if steps<=1:
			continue
		if i>last:
			points.append_array(x.slice(last*3,j))
			knots.append_array(t.slice(last,i))
		last=i
		for step in range(1,steps):
			var u:=float(step)/steps
			knots.append(t[i-1]+u*dt)
			for k in range(j,j+3):
				points.append(x[k-3]+(x[k]-x[k-3])*u*u*(3.-2.*u)+dt*u*(1.-u)*((1.-u)*v[k-3]-u*v[k]))
		extra-=steps-1
		if extra==0:
			break
	if last==0:
		out.xyz=x
		out.times=t
	else:
		points.append_array(x.slice(last*3))
		knots.append_array(t.slice(last))
		out.xyz=points
		out.times=knots


static func _subdivide(group:Dictionary,out:Dictionary,ta:float,tb:float,a:PackedFloat64Array,
		b:PackedFloat64Array,tolerance:float,depth:int,budget:int,radius:float) -> void:
	var mid:=ta+(tb-ta)*.5
	if depth>=8 or mid<=ta or mid>=tb or budget<=0:
		return
	# Do not spend the entire detail budget at the start of a distant
	# trajectory. A chord crossing the field must still be considered.
	var origin:PackedFloat64Array=out.origin
	var chord:=maxf(absf(b[0]-a[0]),maxf(absf(b[1]-a[1]),absf(b[2]-a[2])))
	var reach:=radius+2.*chord
	if absf(a[0]-origin[0])>reach or absf(a[1]-origin[1])>reach or absf(a[2]-origin[2])>reach:
		# Close endpoints can still enclose a large loop. For a cubic,
		# reject only when all four Bézier controls lie beyond the same face.
		if not group.has("sample_at") and not group.has("supports"):
			var va:=_relative(group,ta,"right",true)
			var vb:=_relative(group,tb,"left",true)
			if va.size()==6 and vb.size()==6:
				var h:=(tb-ta)/3.
				for k in 3:
					var x:=a[k]-origin[k]
					var y:=b[k]-origin[k]
					var c:=x+va[k+3]*h
					var d:=y-vb[k+3]*h
					if minf(minf(x,y),minf(c,d))>radius or maxf(maxf(x,y),maxf(c,d))< -radius:
						return
		elif depth>0:
			return
	var error:=0.
	for u in [.25,.75]:
		var p:=_relative(group,lerpf(ta,tb,u),"right")
		if p.size()<3:
			return
		var squared:=0.
		for k in 3:
			var d:float=(p[k]-a[k])-u*(b[k]-a[k])
			squared+=d*d
		error=maxf(error,squared)
	if error<=tolerance*tolerance*.25:
		return
	var point:=_relative(group,mid,"right")
	if point.size()<3:
		return
	var before:int=out.times.size()
	_subdivide(group,out,ta,mid,a,point,tolerance,depth+1,(budget-1)/2,radius)
	_append(out,mid,point)
	_subdivide(group,out,mid,tb,point,b,tolerance,depth+1,budget-(out.times.size()-before),radius)


static func _refine_head(group: Dictionary, points: PackedVector3Array, times: PackedFloat64Array,
		ta: float, tb: float, a: Vector3, b: Vector3, tolerance: float, depth: int) -> void:
	var mid := (ta+tb)*.5
	if depth >= 5 or mid<=ta or mid>=tb:
		return
	var p := _point(group,mid,"right")
	if not p.is_finite() or p.distance_to((a+b)*.5) <= tolerance:
		return
	_refine_head(group,points,times,ta,mid,a,p,tolerance,depth+1)
	points.append(p)
	times.append(mid)
	_refine_head(group,points,times,mid,tb,p,b,tolerance,depth+1)


static func _project(group: Dictionary, t: float, project: Callable, side: String) -> Vector2:
	return project.call(_point(group,t,side))


static func _refine(group: Dictionary, i: int, mouse: Vector2, project: Callable) -> Dictionary:
	var start: float = group.times[i-1]
	var end: float = group.times[i]
	var lo := start
	var hi := end
	# Only refine the nearby interval, on the same Hermite curve as telemetry.
	for _iteration in 18:
		var u := lerpf(lo,hi,1.0/3.0)
		var v := lerpf(lo,hi,2.0/3.0)
		if _project(group,u,project,"right").distance_squared_to(mouse) < _project(group,v,project,"right").distance_squared_to(mouse):
			hi = v
		else:
			lo = u
	var best := INF
	var hit := {}
	for t in [start,(lo+hi)*.5,end]:
		var v := _point(group,t,"left" if t == end else "right")
		var screen: Vector2 = project.call(v)
		var d := screen.distance_to(mouse)
		if d < best:
			best = d
			hit = {"id":group.id,"branch":group.branch,"time":t,"distance":d,
					"point":v,"screen":screen,"lap":1,"interval":end-start}
	return hit


static func pick(groups: Array, mouse: Vector2, project: Callable, sticky := {}, tolerance := 7.0) -> Array[Dictionary]:
	var candidates: Array[Dictionary] = []
	for group in groups:
		if not group.has("times") or group.branch=="history":
			continue
		var points: PackedVector3Array = group.display if group.has("display") else rebase(group,PackedFloat64Array([0.,0.,0.]))
		if points.size() < 2:
			continue
		var previous: Vector2 = project.call(points[0])
		var nearest := -1
		var best := INF
		for i in range(1,points.size()+1):
			var screen: Vector2 = project.call(points[i]) if i < points.size() else Vector2.INF
			var dist := INF
			if previous.is_finite() and screen.is_finite():
				dist = mouse.distance_to(Geometry2D.get_closest_point_to_segment(mouse,previous,screen))
			if dist <= tolerance and dist < best:
				best = dist
				nearest = i
			if nearest >= 0 and (dist > tolerance or screen.distance_to(mouse)>tolerance):
				var hit := _refine(group,nearest,mouse,project)
				if not hit.is_empty() and hit.distance <= tolerance:
					candidates.append(hit)
				nearest = -1
				best = INF
			previous = screen
	var laps := {}
	for hit in candidates:
		var key := str(hit.id,"/",hit.branch)
		laps[key] = laps.get(key,0)+1
		hit.lap = laps[key]
		hit.rank = hit.distance
		if sticky.get("id") == hit.id and sticky.get("branch") == hit.branch:
			hit.rank -= tolerance
			hit.rank += minf(tolerance,absf(sticky.get("time",hit.time)-hit.time)/maxf(1e-9,hit.interval))
	candidates.sort_custom(func(a,b): return a.rank < b.rank)
	return candidates
