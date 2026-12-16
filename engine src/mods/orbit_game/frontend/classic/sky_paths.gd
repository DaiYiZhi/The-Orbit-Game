extends RefCounted
## Display-only Rail samples. Never replace the synchronized ship or maneuver grids.
const OrbitWindow=preload("res://mods/orbit_game/frontend/classic/orbit_window.gd")
const FILE:="user://orbit_game_sky_paths.json"
const DEFAULT:={"unit":0,"length":1.0,"density":384,"total":false}
const DAY:=86400.
var game
var settings:Dictionary={}
var request:=""
var _key:Array=[]
var _queue:Array=[]
var _partial:Dictionary={}
var _start:=0.
var _refs:Array=[]
var _revision:=0
var failed:=false
var _path:=FILE
var _loading:=false


func setup(owner_mod) -> void:
	game=owner_mod
	if game.api._testing:
		_path=""
		return
	if not FileAccess.file_exists(_path):
		return
	var data=JSON.parse_string(FileAccess.get_file_as_string(_path))
	if not data is Dictionary:
		return
	for key in data:
		var item=data[key]
		if item is Dictionary and item.get("unit") in [0,1,2,3] and _positive(item.get("length")) and _positive(item.get("density")):
			if item.density==floor(item.density) and item.density<=9007199254740991:
				settings[key]={"unit":int(item.unit),"length":float(item.length),"density":int(item.density),
					"total":item.get("total",false)==true}


static func _positive(x) -> bool:
	return (x is int or x is float) and is_finite(x) and x>0.


func save(values:Dictionary) -> bool:
	if _path!="":
		var temp:=_path+".tmp"
		var out:=FileAccess.open(temp,FileAccess.WRITE)
		if not out:
			return false
		out.store_string(JSON.stringify(values,"  ",true,true)+"\n")
		out.flush()
		var ok:=out.get_error()==OK
		out.close()
		if not ok or DirAccess.rename_absolute(ProjectSettings.globalize_path(temp),ProjectSettings.globalize_path(_path))!=OK:
			return false
	settings=values
	_revision+=1
	reset()
	return true


func reset() -> void:
	request=""
	_key=[]
	_queue=[]
	_partial={}
	failed=false
	_loading=false


func available() -> bool:
	return game.level.get("rail","")!="" and not game.level.has("dock") and not game.at_limit()


func _references(model) -> Array:
	var ids:Array=[]
	var ref:String=model.reference
	if model.feed.lagrange.points.has(ref):
		var pair:Dictionary=model.feed.lagrange.points[ref]
		ids=[pair.a,pair.b]
	elif model.world_ids.has(ref):
		ids.append(ref)
	if model.plot.active() and model.plot.rotating and model.world_ids.has(model.plot.primary) and not ids.has(model.plot.primary):
		ids.append(model.plot.primary)
	return ids


func plan(id:String,options:Dictionary) -> Dictionary:
	var model=game.ui.model
	var left:float=game.max_horizon()
	var period:=OrbitWindow.period(model,id)
	var bound:=is_finite(period) and period>0.
	var length:float=options.length
	var wanted:float
	match int(options.unit):
		0: wanted=length*period if bound else left
		1: wanted=length*DAY
		2: wanted=length*3600.
		_: wanted=left
	var span:=minf(wanted,left)
	# Density is per revolution. Keep at least one density unit for partial
	# or unknown periods so a short arc still has an editable resolution.
	var cycles:=span/period if bound else 0.
	var turns:=length if options.unit==0 and bound else 0.
	if turns>0. and wanted<=left:
		cycles=turns
	var count:float=float(options.density)*(1. if options.get("total",false) else maxf(1.,cycles))
	if not is_finite(count) or count>9007199254740991. or span<=0. or game.api.time_s+span/ceilf(count)<=game.api.time_s:
		return {}
	return {"id":id,"horizon_s":span,"intervals":ceili(count),"offset":0,"turns":turns,
		"period":period,"cycles":cycles,"cut":wanted>left,"bound":bound}


func _identity(model) -> Array:
	return [model.instance,model.reference,model.plot.active() and model.plot.rotating,_revision]


func _begin(model) -> void:
	_key=_identity(model)
	_start=game.api.time_s
	_refs=_references(model)
	_partial={}
	_queue=[]
	_loading=true
	failed=false
	for id in model.world_ids:
		var item:=plan(id,settings.get(id,settings.get("",DEFAULT)))
		if item.is_empty():
			# Near the last representable timestamp no further subdivision is possible.
			var remaining:float=game.max_horizon()
			if remaining>1.e-3:
				_fail("采样间隔低于当前时钟精度，请减少段数或增加显示跨度。")
				return
			item={"id":id,"horizon_s":remaining,"intervals":1,"offset":0,"turns":0.}
		_queue.append(item)
	if _queue.is_empty():
		_loading=false


func pump() -> void:
	if request!="" or not available():
		return
	var model=game.ui.model
	if _key!=_identity(model) or _start!=game.api.time_s:
		_begin(model)
	if _queue.is_empty() or failed:
		return
	var paths:Array=[]
	for item in _queue:
		var row:={"id":item.id,"horizon_s":item.horizon_s,"intervals":item.intervals,"offset":item.offset}
		if item.has("end_s"):
			row.end_s=item.end_s
		elif item.turns>0.:
			row.turns=item.turns
		paths.append(row)
		if paths.size()>=64:
			break
	request=game.api.send("app.query",{"verb":"sky.paths","args":{"start_s":_start,"paths":paths,"references":_refs}})
	if request=="":
		_fail("无法请求星体轨迹，请重新应用显示设置。")


func _fail(text:String) -> void:
	failed=true
	_loading=false
	_partial={}
	_queue=[]
	game.ui.notify(text)


func receive(packet:Dictionary) -> void:
	request=""
	var model=game.ui.model
	if game.menu.visible or not available() or _start!=game.api.time_s or _key!=_identity(model):
		return
	var pages=packet.get("result",{}).get("paths",[])
	if not packet.ok or not pages is Array or pages.is_empty():
		_fail("星历轨迹读取失败，请检查星历范围或重新应用设置。")
		return
	for page in pages:
		if _queue.is_empty() or page.id!=_queue[0].id:
			_fail("星历轨迹批次不匹配，请重新应用设置。")
			return
		var cursor:Dictionary=_queue[0]
		var next:=int(page.next)
		if next<=cursor.offset or next>cursor.intervals+1 or not page.states.has(page.id) or not page.states.has_all(_refs):
			_fail("星历轨迹的采样范围无效。")
			return
		if not _partial.has(page.id):
			_partial[page.id]={}
		var bundle:Dictionary=_partial[page.id]
		for key in page.states:
			if not bundle.has(key):
				bundle[key]={"a":PackedFloat64Array(),"stride":7,"trajectory_id":model.instance,
					"snapshot_id":model.instance,"sky_path":true}
			var row:Dictionary=bundle[key]
			if row.a.size()!=cursor.offset*7 or page.states[key].size()!=(next-cursor.offset)*7:
				_fail("星历轨迹缺少采样点。")
				return
			row.a.append_array(PackedFloat64Array(page.states[key]))
		cursor.end_s=page.end_s
		cursor.offset=next
		if next==cursor.intervals+1:
			_queue.pop_front()
	if _queue.is_empty():
		model.bind_sky(_partial)
		_partial={}
		_loading=false
		game.ui.console.next_update=0
		game.ui.update_values()
		game.ui.field.refresh()


func status() -> String:
	if failed:
		return "星体轨迹读取失败，重新应用设置可重试。"
	if _loading and not _queue.is_empty():
		return "读取中   ·   剩余 %d 个星体"%_queue.size()
	return ""
