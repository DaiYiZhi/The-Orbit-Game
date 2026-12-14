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
				return {"source":state.get_meshes()[0].mesh,"local":local}
	return {}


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
			cache[file] = {"mesh":mesh,"local":result.local}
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
