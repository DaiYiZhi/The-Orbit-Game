extends MeshInstance3D
## Passive context for local deployments. The interactive paths, picking and
## clock live in the regular flight chart. No fitting or orbit propagation.
var enabled := true
var count := 0
var _stamp := []
var _epoch := 0.
var _material := ShaderMaterial.new()


func _ready() -> void:
	mesh = ArrayMesh.new()
	_material.shader = preload("res://mods/orbit_game/frontend/classic/forecast_context.gdshader")
	material_override = _material
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	hide()


func present(chart) -> void:
	hide()
	var model = chart.model
	var f = model.feed
	if not enabled or not model.local() or model.plot.rotating or chart.close_pair() or not f.metric:
		count = 0
		_stamp.clear()
		return
	if not f.replay.is_empty() or not model.review.event_frame.is_empty() or f.tracks.is_empty():
		return
	var parent: String = model.reference
	if not chart.worlds.has(parent) or not f.tracks.has(parent):
		return
	var sphere: Dictionary = chart.worlds[parent]
	if not model.game.forecast_all and (chart.span<.08*sphere.r or chart.span>120.*sphere.r):
		return
	var key := [model.instance,f.forecast_revision,parent,model.review.selection_track,model.review.watched.keys(),model.engagement,model.partner,model.plot.focus_ship]
	if key!=_stamp:
		_stamp = key
		rebuild(model,parent)
	if count==0:
		return
	var now: float = f.display_clock
	var end: float = INF if model.engagement else model.orbit_window.end
	_material.set_shader_parameter("window",Vector2(now-_epoch,end-_epoch if is_finite(end) else 1.e12))
	transform = Transform3D(Basis.IDENTITY.scaled(Vector3.ONE*chart.unit_scale),chart.camera_position(sphere.p))
	show()


func rebuild(model, parent: String) -> void:
	mesh.clear_surfaces()
	var arrays := _line_arrays(model,parent)
	if not arrays.is_empty():
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES,arrays)


func _line_arrays(model, parent: String) -> Array:
	var f = model.feed
	var origin: Dictionary = f.tracks[parent]
	var a: PackedFloat64Array = origin.a
	count = 0
	if a.size()<14 or a.size()%7 or origin.stride!=7 or not origin.get("gaps",[]).is_empty():
		return []
	_epoch = f.display_clock
	var positions := PackedVector3Array()
	var times := PackedVector2Array()
	var indices := PackedInt32Array()
	# Local FT2 delivers a shared time grid. Never guess a missing reference,
	# join two event sides, repeat an arc or borrow samples from another run.
	var grid := PackedVector2Array()
	for i in range(0,a.size(),7):
		grid.append(Vector2(a[i]-_epoch,0.))
	var scale_m: float = f.scale
	var subject: String = model.analysis_ship() if model.engagement else ""
	for id in f.tracks:
		if model.engagement and (id==model.partner or id==subject):
			continue
		if not model.is_ship(id) or model.primary(id)!=parent or model.review.watched.has(id) or id==model.review.selection_track:
			continue
		var track: Dictionary = f.tracks[id]
		var b: PackedFloat64Array = track.a
		if b.size()!=a.size() or track.stride!=7 or not track.get("gaps",[]).is_empty():
			continue
		var before := positions.size()
		var first_index := indices.size()
		for i in range(0,b.size(),7):
			if a[i]!=b[i]:
				indices.resize(first_index)
				break
			# Share endpoints within a continuous arc. Equal-time knots still
			# have distinct vertices, even when their positions coincide.
			if i>0 and b[i]>b[i-7]:
				indices.append(positions.size()-1)
				indices.append(positions.size())
			positions.append(Vector3((b[i+1]-a[i+1])*scale_m,(b[i+2]-a[i+2])*scale_m,(b[i+3]-a[i+3])*scale_m))
		if indices.size()==first_index:
			positions.resize(before)
			continue
		times.append_array(grid)
		count += 1
	if indices.is_empty():
		return []
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = positions
	arrays[Mesh.ARRAY_TEX_UV] = times
	arrays[Mesh.ARRAY_INDEX] = indices
	return arrays
