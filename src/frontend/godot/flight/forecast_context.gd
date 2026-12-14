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
	_material.shader = preload("res://flight/forecast_context.gdshader")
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
	if chart.span<.08*sphere.r or chart.span>120.*sphere.r:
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
	var f = model.feed
	var origin: Dictionary = f.tracks[parent]
	var a: PackedFloat64Array = origin.a
	mesh.clear_surfaces()
	count = 0
	_epoch = f.display_clock
	var positions := PackedVector3Array()
	var times := PackedVector2Array()
	# Local FT2 delivers a shared time grid. Never guess a missing reference,
	# join two event sides, repeat an arc or borrow samples from another run.
	var subject: String = model.analysis_ship() if model.engagement else ""
	for id in f.tracks:
		if model.engagement and (id==model.partner or id==subject):
			continue
		if not model.is_ship(id) or model.primary(id)!=parent or model.review.watched.has(id) or id==model.review.selection_track:
			continue
		var track: Dictionary = f.tracks[id]
		var b: PackedFloat64Array = track.a
		if b.size()!=a.size() or b.size()<14 or origin.stride!=7 or track.stride!=7 or not track.get("gaps",[]).is_empty() or not origin.get("gaps",[]).is_empty():
			continue
		var before := positions.size()
		var prior := Vector3.ZERO
		for i in range(0,b.size(),7):
			if a[i]!=b[i]:
				positions.resize(before)
				times.resize(before)
				break
			var p := Vector3((b[i+1]-a[i+1])*f.scale,(b[i+2]-a[i+2])*f.scale,(b[i+3]-a[i+3])*f.scale)
			if i>0 and b[i]>b[i-7]:
				positions.append(prior)
				positions.append(p)
				times.append(Vector2(b[i-7]-_epoch,0.))
				times.append(Vector2(b[i]-_epoch,0.))
			prior = p
		if positions.size()>before:
			count += 1
	if positions.is_empty():
		return
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = positions
	arrays[Mesh.ARRAY_TEX_UV] = times
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES,arrays)
