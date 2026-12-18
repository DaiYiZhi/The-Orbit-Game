extends Node3D
## A small interactive set stays on the chart. Background batches contain
## geometry only and cannot change which tracks or samples are available.
const Lines=preload("res://mods/orbit_game/frontend/classic/forecast_lines.gd")
const Sampling=preload("res://mods/orbit_game/frontend/classic/sampling.gd")
const MAX_WORKERS:=4
const UPLOAD_USEC:=2000
var enabled:=true
var zoom_goal:=0.
var detail_level:=0
var count:=0
var _stamp:Array=[]
var _epoch:=0.
var _material:=ShaderMaterial.new()
var _generation:=0
var _queued:Array=[]
var _active:Array=[]
var _pieces:Array[MeshInstance3D]=[]
var _retired:Array[MeshInstance3D]=[]
var _shown:=false
var _warm:=false

func _ready() -> void:
	_material.shader=preload("res://mods/orbit_game/frontend/classic/forecast_context.gdshader")
	set_process(false)
	hide()

func _exit_tree() -> void:
	_queued.clear()
	for job in _active:
		WorkerThreadPool.wait_for_task_completion(job.task_id)
	_active.clear()

func building() -> bool:
	return not _active.is_empty() or not _queued.is_empty()

func _reset() -> void:
	_generation+=1
	_queued.clear()
	_stamp.clear()
	count=0
	for part in _pieces:
		part.hide()
		_retired.append(part)
	_pieces.clear()
	set_process(building() or not _retired.is_empty())

func _submit() -> void:
	while _active.size()<MAX_WORKERS and not _queued.is_empty():
		var job:Lines=_queued.pop_front()
		job.task_id=WorkerThreadPool.add_task(job.build,false,"Fleet trajectories")
		_active.append(job)
	set_process(building() or not _retired.is_empty())

func _piece(arrays:Array) -> MeshInstance3D:
	# Keep per-batch bounds. A camera near Earth should not submit all
	# distant systems just because they share the same time axis.
	var part:=MeshInstance3D.new() if _retired.is_empty() else _retired.pop_back() as MeshInstance3D
	if not part.is_inside_tree():
		part.material_override=_material
		part.cast_shadow=GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(part)
	var geometry:=ArrayMesh.new()
	geometry.add_surface_from_arrays(Mesh.PRIMITIVE_LINES,arrays)
	part.mesh=geometry
	_pieces.append(part)
	part.show()
	return part

func warm_up() -> void:
	if _warm or not _pieces.is_empty():
		return
	# Prime the actual line shader during level load using a clipped segment.
	_warm=true
	var a:=[]
	a.resize(Mesh.ARRAY_MAX)
	a[Mesh.ARRAY_VERTEX]=PackedVector3Array([Vector3(0.,0.,-2.),Vector3(.01,0.,-2.)])
	a[Mesh.ARRAY_TEX_UV]=PackedVector2Array([Vector2(-1.,0.),Vector2(-1.,0.)])
	a[Mesh.ARRAY_INDEX]=PackedInt32Array([0,1])
	_material.set_shader_parameter("window",Vector2.ZERO)
	_piece(a)
	show()
	RenderingServer.frame_post_draw.connect(_warmed,CONNECT_ONE_SHOT)

func _warmed() -> void:
	if _stamp.is_empty() and count==0:
		hide()
		_reset()

func _upload(job:Lines) -> void:
	if job.generation!=_generation or job.arrays.is_empty():
		return
	_piece(job.arrays)
	count+=job.count
	if _shown and count==job.count:
		show()
		var view:=get_viewport() as SubViewport
		if view:
			view.render_target_update_mode=SubViewport.UPDATE_ONCE

func _process(_dt:float) -> void:
	var deadline:=Time.get_ticks_usec()+UPLOAD_USEC
	for i in range(_active.size()-1,-1,-1):
		var job:Lines=_active[i]
		if WorkerThreadPool.is_task_completed(job.task_id):
			WorkerThreadPool.wait_for_task_completion(job.task_id)
			_active.remove_at(i)
			_upload(job)
			if Time.get_ticks_usec()>=deadline:
				break
	_submit()
	if _shown and count>0 and not building() and get_viewport() is SubViewport:
		get_viewport().render_target_update_mode=SubViewport.UPDATE_ONCE
	# Retire buffers incrementally. Releasing the entire previous day's
	# fleet in the same frame as the new forecast can stall the driver.
	for i in mini(3,_retired.size()):
		if Time.get_ticks_usec()>=deadline or not _queued.is_empty():
			break
		var old:MeshInstance3D=_retired.pop_back()
		old.mesh=null
		old.queue_free()

func present(chart) -> void:
	var model=chart.model
	var f=model.feed
	var review=model.review
	_shown=false
	if not review.show_future or not review.bulk_paths() or not model.local() or not f.metric or f.tracks.is_empty():
		if not _stamp.is_empty():
			_reset()
		hide()
		if model.fleet:
			warm_up()
		return
	if chart.close_pair() or not f.replay.is_empty() or not review.event_frame.is_empty():
		hide()
		return
	var plot=model.plot
	if plot.active() and not plot.valid:
		hide()
		return
	var rotating:bool=plot.active() and plot.rotating
	var parent:String=plot.anchor if plot.active() else model.reference
	var primary:String=plot.primary if rotating else ""
	# Subdivide once at the finest scale of the current zoom. The camera
	# still moves each frame. Retain the finer geometry on the way out.
	var finest:float=minf(chart.span,zoom_goal) if zoom_goal>0. else chart.span
	var level:=floori(log(maxf(finest,1.e-12)/maxf(chart.size.y,1.))/log(2.))
	var key:=[model.instance,f.forecast_revision,parent,primary,model.selected,review.line_revision,
		enabled,review.all_ships,model.engagement,model.partner,model.pilot,plot.focus_ship]
	_shown=true
	if key!=_stamp or level<detail_level or (zoom_goal==chart.span and level>detail_level+2):
		_reset()
		_stamp=key
		detail_level=level
		_epoch=f.display_clock
		rebuild(model,parent,primary,pow(2.,level))
	var now:float=f.display_clock
	var end:float=INF if model.engagement or plot.active() else model.orbit_window.end
	_material.set_shader_parameter("window",Vector2(now-_epoch,end-_epoch if is_finite(end) else 1.e12))
	var frame:Basis=plot.axes if rotating else Basis.IDENTITY
	transform=Transform3D(frame.scaled(Vector3.ONE*chart.unit_scale),chart.camera_position(chart.reference_point))
	visible=count>0

func rebuild(model,parent:String,primary:String,tolerance:float) -> void:
	var f=model.feed
	var tracks:=Sampling.with_point(f.tracks,parent,f.lagrange.points)
	if (parent!="" and not tracks.has(parent)) or (primary!="" and not tracks.has(primary)):
		return
	var origin:Dictionary=tracks.get(parent,{})
	var center:Dictionary=tracks.get(primary,{})
	var budget:=maxi(1,300000/maxi(1,f.tracks.size()))
	var batch:=maxi(12000,ceili(float(model.times.size())*f.tracks.size()/128.))
	var total:=0
	var job:Lines
	for id in f.tracks:
		if id==parent or not model.ships.has(id) or not model.review.context_ship(model,id):
			continue
		var track:Dictionary=f.tracks[id]
		if track.stride!=7 or track.a.size()<14:
			continue
		if job==null or total>=batch:
			job=Lines.new(origin,center,f.scale,_epoch,tolerance,budget,_generation)
			_queued.append(job)
			total=0
		job.tracks.append(track)
		total+=track.a.size()/7
	if _queued.size()==1 and total<=2048:
		_queued.clear()
		job.build()
		_upload(job)
	else:
		_submit()
