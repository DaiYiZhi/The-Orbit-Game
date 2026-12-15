extends RefCounted
## Only the local launcher publishes files here. A stream cannot supply a path.
var directory := OS.get_environment("THE_ORBIT_GAME_FLIGHT_ASSETS")
var current := {}
var desired := {}
var errors := {}
var error_since := {}
var warning := ""
var cache := {}
var rejected := {}
var worker := Thread.new()
var loading := ""
var next_poll := 0


func rescan() -> bool:
	if directory.is_empty():
		return false
	var marker := FileAccess.open(directory.path_join("rescan"),FileAccess.WRITE)
	if not marker:
		return false
	marker.close()
	rejected.clear()
	errors.clear()
	error_since.clear()
	warning = ""
	return true


static func decode(path: String) -> Dictionary:
	var file := FileAccess.open(path,FileAccess.READ)
	if not file:
		return {"retired":true}
	var bytes := file.get_buffer(file.get_length())
	if not path.ends_with(".glb"):
		var img := Image.new()
		var result := img.load_png_from_buffer(bytes) if path.ends_with(".png") else img.load_jpg_from_buffer(bytes)
		if result!=OK or img.is_empty():
			return {}
		img.generate_mipmaps()
		return {"image":img}
	var state := GLTFState.new()
	state.handle_binary_image_mode = GLTFState.HANDLE_BINARY_IMAGE_MODE_EMBED_AS_UNCOMPRESSED
	var doc := GLTFDocument.new()
	if doc.append_from_buffer(bytes,"",state)!=OK or state.get_meshes().size()!=1:
		return {}
	# Keep the node-to-model transform, including empty parent nodes exported
	# by DCC tools. Never instantiate an imported scene, camera or light.
	var nodes := state.get_nodes()
	for node in nodes:
		if node.mesh==0:
			var local := Transform3D.IDENTITY
			var cursor := node
			while cursor!=null:
				local = cursor.xform*local
				cursor = nodes[cursor.parent] if cursor.parent>=0 else null
			if local.is_finite() and local.basis.determinant()!=0.:
				var extras = state.json.meshes[0].get("extras")
				var joints = extras.get("orbit_revolute_v1",[]) if extras is Dictionary else []
				return {"source":state.get_meshes()[0].mesh,"local":local,"joints":joints}
	return {}


static func triple(values) -> bool:
	if not values is Array or values.size()!=3:
		return false
	for v in values:
		if not (v is float or v is int) or not is_finite(v) or absf(v)>1.e8:
			return false
	return true


static func split_visual(mesh: ArrayMesh, joints, limits: Dictionary = {}) -> Dictionary:
	# Never instantiate a scene from an asset. Only the editor's bounded list
	# of rigid rotations is interpreted. Invalid metadata leaves the rest mesh.
	if not joints is Array or joints.is_empty() or joints.size()>64:
		return {}
	var owners := {}
	var ids := {"":-1}
	var parts := []
	for j in joints:
		if not j is Dictionary or not j.get("id") is String or j.id.length()>128 or ids.has(j.id):
			return {}
		if not j.get("parent") is String or not ids.has(j.parent) or not triple(j.get("pivot")) or not triple(j.get("axis")):
			return {}
		if not triple([j.get("sweep"),j.get("period"),0]) or j.sweep<0 or j.sweep>180 or j.period<.25 or j.period>600:
			return {}
		var settings: Dictionary = limits.get(j.id,j)
		var lo = settings.get("minDeg",-180.)
		var hi = settings.get("maxDeg",180.)
		var rest = settings.get("restDeg",0.)
		if not triple([lo if lo!=null else 0.,hi if hi!=null else 0.,rest]) or absf(rest)>360. or not settings.get("enabled",true) is bool:
			return {}
		if (lo!=null and (lo < -360. or lo>rest)) or (hi!=null and (hi>360. or hi<rest)) or (lo!=null and hi!=null and hi-lo>360.):
			return {}
		var axis := Vector3(j.axis[0],j.axis[1],j.axis[2])
		var pivot := Vector3(j.pivot[0],j.pivot[1],j.pivot[2])
		if not axis.is_normalized() or not j.get("surfaces") is Array or j.surfaces.size()>64:
			return {}
		var piece := ArrayMesh.new()
		for i in j.surfaces:
			if not (i is float or i is int) or not is_finite(i) or i<0 or i>=mesh.get_surface_count() or i!=int(i) or owners.has(int(i)):
				return {}
			owners[int(i)] = piece
		ids[j.id] = parts.size()
		var moving: bool = settings.get("enabled",true) and (lo==null or hi==null or hi>lo)
		parts.append({"mesh":piece,"parent":ids[j.parent],"axis":axis,"pivot":pivot,
			"sweep":deg_to_rad(j.sweep) if moving else 0.,"period":j.period,
			"rest":deg_to_rad(rest),"low":deg_to_rad(lo) if lo!=null else -INF,
			"high":deg_to_rad(hi) if hi!=null else INF})
	if owners.is_empty() or not parts.any(func(p): return p.sweep>0 or p.rest!=0.):
		return {}
	var fixed := ArrayMesh.new()
	for i in mesh.get_surface_count():
		var piece: ArrayMesh = owners.get(i,fixed)
		var arrays := mesh.surface_get_arrays(i)
		if arrays.is_empty():
			return {}
		piece.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES,arrays)
		piece.surface_set_material(piece.get_surface_count()-1,mesh.surface_get_material(i))
	return {"fixed":fixed,"parts":parts}


static func joint_pose(part: Dictionary, seconds: float) -> Transform3D:
	var angle := clampf(part.rest+part.sweep*sin(TAU*seconds/part.period),part.low,part.high)
	var rotation := Basis(part.axis,angle)
	return Transform3D(rotation,part.pivot-rotation*part.pivot)


func read_index(ui) -> void:
	var file := FileAccess.open(directory.path_join("index.json"),FileAccess.READ)
	if not file:
		return
	var index = JSON.parse_string(file.get_as_text())
	if not index is Dictionary:
		return
	ui.menu.update_ship_choices(index.choices)
	desired = index.assets
	# Atomic renames can race a stat, and an exporter may briefly leave only
	# the header. Keep the old appearance quietly while saving is in progress.
	var now := Time.get_ticks_msec()
	for key in errors:
		if index.errors.get(key)!=errors[key]:
			error_since.erase(key)
			if warning.begins_with("外观未更新 · "+key+" · "):
				if ui.toast.text==warning:
					ui.toast.hide()
				warning = ""
	for key in index.errors:
		if not error_since.has(key):
			error_since[key] = now
		elif error_since[key]>=0 and now-error_since[key]>=700:
			warning = "外观未更新 · "+key+" · "+index.errors[key]
			ui.notify(warning)
			error_since[key] = -1
	errors = index.errors


func finish(ui) -> void:
	var result: Dictionary = worker.wait_to_finish()
	var file := loading
	loading = ""
	if result.has("retired") or not desired.values().any(func(spec): return spec.file==file):
		return
	if result.has("image"):
		cache[file] = {"albedo":ImageTexture.create_from_image(result.image)}
	elif result.has("source") and result.source:
		var mesh: ArrayMesh = result.source.get_mesh()
		if mesh and mesh.get_surface_count()>0 and mesh.get_aabb().is_finite():
			cache[file] = {"mesh":mesh,"local":result.local,"joints":result.joints}
	if not cache.has(file):
		rejected[file] = true
		ui.notify("外观解码失败，保留原外观 · "+file.left(8))


func bind_asset(spec: Dictionary) -> Dictionary:
	var resource: Dictionary = cache[spec.file]
	if spec.mode=="globe":
		return {"file":spec.file,"albedo":resource.albedo,"spec":spec}
	var q: Array = spec.get("rotation_xyzw",[0.,0.,0.,1.])
	var rotation := Basis(Quaternion(q[0],q[1],q[2],q[3]).normalized())
	var v: Array = spec.get("offset_m",[0.,0.,0.])
	var tr := Transform3D(rotation.scaled(Vector3.ONE*spec.get("scale",1.)),Vector3(v[0],v[1],v[2]))
	tr = tr*resource.local
	var entry := {"file":spec.file,"mesh":resource.mesh,"basis":tr.basis,"offset":tr.origin,"spec":spec}
	var joints = resource.get("joints")
	if not spec.has("reference_radius") and joints is Array and not joints.is_empty():
		var limits: Dictionary = spec.get("rotation_limits",{})
		if resource.get("limits")!=limits:
			resource.limits = limits
			resource.rig = split_visual(resource.mesh,resource.joints,limits)
		if not resource.rig.is_empty():
			entry.rig = resource.rig
	if spec.has("reference_radius"):
		if not resource.has("surface"):
			resource.surface = resource.mesh.generate_triangle_mesh()
		if not resource.surface:
			return {}
		entry.surface = resource.surface
		entry.local = tr.scaled(Vector3.ONE/float(spec.reference_radius))
		var bounds: AABB = entry.local*resource.mesh.get_aabb()
		entry.bound = (bounds.position.abs().max(bounds.end.abs())).length()
	return entry


func poll(ui) -> bool:
	if directory.is_empty():
		return false
	var now := Time.get_ticks_msec()
	var done := worker.is_started() and not worker.is_alive()
	if now<next_poll and not done:
		return false
	next_poll = now+150
	read_index(ui)
	if done:
		finish(ui)
	var changed := false
	var busy := {}
	for key in current.keys():
		if not desired.has(key):
			current.erase(key)
			changed = true
	for key in desired:
		var spec: Dictionary = desired[key]
		var file: String = spec.file
		busy[file] = true
		if current.has(key) and current[key].spec==spec:
			continue
		if cache.has(file):
			var next := bind_asset(spec)
			if not next.is_empty():
				current[key] = next
				changed = true
		elif loading.is_empty() and not rejected.has(file):
			if worker.start(decode.bind(directory.path_join(file)))==OK:
				loading = file
	for pool in [cache,rejected]:
		for file in pool.keys():
			if not busy.has(file):
				pool.erase(file)
	return changed


func close() -> void:
	if worker.is_started():
		worker.wait_to_finish()
