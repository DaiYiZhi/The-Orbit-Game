extends RefCounted
## One immutable batch of context tracks, safe to prepare off the scene thread.
## The mesh uses relative metres only after FP64 reference subtraction.
const Sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const Frames=preload("res://mods/orbit_game/frontend/classic/relative_plot.gd")
var tracks:Array=[]
var origin:Dictionary
var primary:Dictionary
var scale_m:float
var epoch:float
var tolerance:float
var budget:int
var generation:int
var arrays:Array=[]
var count:=0
var task_id:=-1

func _init(reference:Dictionary,center:Dictionary,scale_in:float,now:float,pixels:float,extra:int,serial:int):
	origin=reference
	primary=center
	scale_m=scale_in
	epoch=now
	tolerance=pixels
	budget=extra
	generation=serial

func build() -> void:
	var a:PackedFloat64Array=origin.get("a",PackedFloat64Array())
	var simple:bool=origin.is_empty() or (not origin.has("lagrange") and origin.get("gaps",[]).is_empty() and primary.is_empty())
	var positions:=PackedVector3Array()
	var times:=PackedVector2Array()
	var indices:=PackedInt32Array()
	for track in tracks:
		var b:PackedFloat64Array=track.a
		var before:=positions.size()
		var first_index:=indices.size()
		var remaining:=budget
		var prev:=Vector3.ZERO
		var tangent:=Vector3.ZERO
		var ref:=0
		var connected:=false
		var sparse:bool=track.has("gaps") or origin.has("gaps")
		for i in range(0,b.size(),7):
			if i>0 and b[i]>b[i-7]:
				ref+=7
			var point:Vector3
			var velocity:Vector3
			if simple and origin.is_empty():
				point=Vector3(b[i+1]*scale_m,b[i+2]*scale_m,b[i+3]*scale_m)
				velocity=Vector3(b[i+4]*scale_m,b[i+5]*scale_m,b[i+6]*scale_m)
			elif simple and ref<a.size() and a[ref]==b[i] and (ref+7>=a.size() or a[ref+7]!=b[i]):
				point=Vector3((b[i+1]-a[ref+1])*scale_m,(b[i+2]-a[ref+2])*scale_m,(b[i+3]-a[ref+3])*scale_m)
				velocity=Vector3((b[i+4]-a[ref+4])*scale_m,(b[i+5]-a[ref+5])*scale_m,(b[i+6]-a[ref+6])*scale_m)
			else:
				var side:="left" if i+7<b.size() and b[i+7]==b[i] else "right"
				var q:=Sampling.sample(origin,b[i],side)
				if q.size()!=6:
					connected=false
					continue
				var local:=PackedFloat64Array([b[i+1]-q[0],b[i+2]-q[1],b[i+3]-q[2]])
				velocity=Vector3(b[i+4]-q[3],b[i+5]-q[4],b[i+6]-q[5])*scale_m
				if not primary.is_empty():
					var center:=Sampling.sample(primary,b[i],side)
					if center.size()!=6:
						connected=false
						continue
					for k in 6:
						q[k]-=center[k]
					local=Frames.components(q,local)
					if local.is_empty():
						connected=false
						continue
				point=Vector3(local[0]*scale_m,local[1]*scale_m,local[2]*scale_m)
			if connected and b[i]>b[i-7] and (not sparse or not (Sampling._gap(track,b[i-7],b[i]) or Sampling._gap(origin,b[i-7],b[i]))):
				var dt:=b[i]-b[i-7]
				if remaining>0 and primary.is_empty():
					var chord:=point-prev
					var bend:=maxf((6.*chord-dt*(4.*tangent+2.*velocity)).length(),
						(-6.*chord+dt*(2.*tangent+4.*velocity)).length())
					var steps:=clampi(ceili(sqrt(bend/(8.*tolerance))),1,mini(16,remaining+1))
					for j in range(1,steps):
						var u:=float(j)/steps
						indices.append(positions.size()-1)
						indices.append(positions.size())
						positions.append(prev+chord*u*u*(3.-2.*u)+dt*u*(1.-u)*((1.-u)*tangent-u*velocity))
						times.append(Vector2(b[i-7]-epoch+dt*u,0.))
					remaining-=steps-1
				indices.append(positions.size()-1)
				indices.append(positions.size())
			positions.append(point)
			times.append(Vector2(b[i]-epoch,0.))
			prev=point
			tangent=velocity
			connected=true
		if indices.size()==first_index:
			positions.resize(before)
			times.resize(before)
		else:
			count+=1
	if not indices.is_empty():
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX]=positions
		arrays[Mesh.ARRAY_TEX_UV]=times
		arrays[Mesh.ARRAY_INDEX]=indices
