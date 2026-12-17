extends RefCounted
## The IO thread never touches a scene, a live model or the previous forecast.
## Only the final, fully validated result is transferred to the model.
var columns:Array=[]
var paths:Dictionary={}
var times:=PackedFloat64Array()
var fuel:Array=[]
var cursor:int=-1
var dry_kg:float
var instance:String
var valid:=true
var _job:=-1

func _init(dry:float,session:String):
	dry_kg=dry
	instance=session

func start(packet:Dictionary,anchor:String) -> bool:
	if _job!=-1 or not valid:
		return false
	if cursor==-1:
		columns=packet.get("columns",[])
		if columns.is_empty() or columns[0]!=anchor:
			return false
		cursor=int(packet.cursor)
	elif packet.has("columns") or packet.cursor!=cursor:
		return false
	if packet.count==0:
		return packet.more and not packet.has("_block")
	if not packet.has("_block"):
		return false
	_job=WorkerThreadPool.add_task(_collect.bind(packet),false,"Read forecast")
	return true

func busy() -> bool:
	return _job!=-1

func ready() -> bool:
	return busy() and WorkerThreadPool.is_task_completed(_job)

func finish() -> void:
	if busy():
		if WorkerThreadPool.wait_for_task_completion(_job)!=OK:
			valid=false
		_job=-1

func _collect(page:Dictionary) -> void:
	var raw:PackedByteArray=page._block
	var n:=int(page.count)
	var width:=columns.size()
	var gaps:=int(page.gaps)
	var size:=n*8
	var start:=times.size()
	if n<1 or n>256 or width>4096 or gaps<0 or gaps>width*n or raw.size()!=(1+8*width)*size+gaps*4:
		valid=false
		return
	var grid:=raw.slice(0,size).to_float64_array()
	for t in grid:
		if not is_finite(t) or (not times.is_empty() and t<=times[-1]):
			valid=false
			return
		times.append(t)
	var offset:=size
	for col in width:
		var id:String=columns[col]
		if start==0:
			if paths.has(id):
				valid=false
				return
			paths[id]={"a":PackedFloat64Array(),"stride":7,"trajectory_id":instance,"snapshot_id":instance}
			if col>0:
				paths[id].mass_kg=PackedFloat64Array()
		var track:Dictionary=paths[id]
		var rows:=raw.slice(offset,offset+7*size).to_float64_array()
		if rows[0]!=grid[0] or rows[-7]!=grid[-1]:
			valid=false
			return
		track.a.append_array(rows)
		offset+=7*size
		var masses:=raw.slice(offset,offset+size).to_float64_array()
		if col==0:
			for mass in masses:
				fuel.append(mass-dry_kg)
		else:
			track.mass_kg.append_array(masses)
		offset+=size
	if gaps:
		for index in raw.slice(offset).to_int32_array():
			if index<0 or index>=width*n or (start==0 and index<width):
				valid=false
				return
			var track:Dictionary=paths[columns[index%width]]
			var k:int=start+index/width
			if not track.has("gaps"):
				track.gaps=[]
				track.ordered_gaps=true
			track.gaps.append([times[k-1],times[k]])
