extends RefCounted
## One synchronized set of live paths for this deployment. Draft overlays may
## temporarily cover it. Neither a preview token nor a command is cached here.
var paths:Dictionary={}
var times:=PackedFloat64Array()
var fuel:Array=[]
var markers:Array=[]
var all_ships:=false
var requested:Dictionary={}
var _basis:Array=[]


static func basis(pilot:String,header:Dictionary) -> Array:
	return [pilot,header.metadata_revision,header.context_revision,header.origin_revision]


func store(pilot:String,header:Dictionary,grid:PackedFloat64Array,rows:Dictionary,
		balances:Array,nodes:Array,all_requested:=false,temporary:Dictionary={}) -> void:
	_basis=basis(pilot,header)
	all_ships=all_requested
	requested=temporary
	times=grid
	paths=rows
	fuel=balances
	markers=[]
	for node in nodes:
		var start:=float(node.at_s)
		var duration:=float(node.duration_s)
		if start<=times[-1] and start+duration>times[0]:
			markers.append({"node_id":node.id,"time_s":start,"duration_s":duration,"body_id":pilot})


func expired(pilot:String,header:Dictionary,now:float) -> bool:
	return not times.is_empty() and (now<times[0] or now>=times[-1] or basis(pilot,header)!=_basis)


func covers(id:String,end:float) -> bool:
	return paths.has(id) and not times.is_empty() and times[-1]>=end


func extent(id:String,parent:String,now:float) -> float:
	if not paths.has(id) or (parent!="" and not paths.has(parent)):
		return 0.
	var ship:PackedFloat64Array=paths[id].a
	var span:=0.
	var sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")
	for i in range(0,ship.size(),7):
		if ship[i]<now:
			continue
		# Impulses give the spacecraft two states at one time. References
		# still have a single row there, so their indices can differ.
		var origin:PackedFloat64Array=sampling.sample(paths[parent],ship[i]) if parent!="" else PackedFloat64Array()
		if parent!="" and origin.is_empty():
			continue
		var squared:=0.
		for k in 3:
			var offset:=ship[i+1+k]-(origin[k] if parent!="" else 0.)
			squared+=offset*offset
		span=maxf(span,squared)
	return sqrt(span)
