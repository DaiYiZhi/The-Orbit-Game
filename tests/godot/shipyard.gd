extends SceneTree

const Appearance = preload("res://appearance.gd")

func _initialize():
	var folder = OS.get_cmdline_user_args()[0]
	var doc = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join("ship.json")))
	var result = Appearance.decode(folder.path_join("model.glb"))
	if not result.has("source"):
		quit(1)
		return
	var mesh: ArrayMesh = result.source.get_mesh()
	var dims = doc.hull.dimensions_m
	var size = Vector3(dims.width, dims.height, dims.length)
	var aabb = mesh.get_aabb()
	if not aabb.size.is_equal_approx(size) or aabb.get_center().length() > .0001:
		push_error("Exported envelope mismatch: ", aabb, " vs ", size)
		quit(1)
		return
	if mesh.get_surface_count() < 2 or not mesh.surface_get_material(0):
		quit(1)
		return
	print("SHIPYARD_OK")
	quit(0)
