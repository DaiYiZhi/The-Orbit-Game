extends SceneTree

const Appearance = preload("res://flight/appearance.gd")
const View = preload("res://flight/proximity.gd")

func _initialize():
	verify.call_deferred()


func verify():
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
	if doc.id=="tern-01":
		var rig := Appearance.split_visual(mesh,result.joints)
		if rig.is_empty() or rig.parts.size()!=1 or rig.fixed.get_surface_count()==0:
			push_error("Missing moving component")
			quit(1)
			return
		var part: Dictionary = rig.parts[0]
		var restricted: Array = result.joints.duplicate(true)
		restricted[0].minDeg = -15.
		restricted[0].maxDeg = 32.
		var limited := Appearance.split_visual(mesh,restricted)
		if limited.is_empty():
			quit(1)
			return
		var test: Dictionary = limited.parts[0]
		var high := Appearance.joint_pose(test,test.period/4.)
		var low := Appearance.joint_pose(test,test.period*.75)
		if not high.basis.is_equal_approx(Basis(test.axis,deg_to_rad(32.))) or not low.basis.is_equal_approx(Basis(test.axis,deg_to_rad(-15.))):
			quit(1)
			return
		restricted[0].enabled = false
		if not Appearance.split_visual(mesh,restricted).is_empty():
			quit(1)
			return
		var catalog: Dictionary = doc.extensions["orbit.rotation_constraints"].joints
		if not catalog.has(restricted[0].id):
			quit(1)
			return
		var override := {}
		override[restricted[0].id] = {"minDeg":10.,"maxDeg":null,"restDeg":25.,"enabled":false}
		var locked := Appearance.split_visual(mesh,result.joints,override)
		if locked.is_empty() or not Appearance.joint_pose(locked.parts[0],1.5).basis.is_equal_approx(Basis(part.axis,deg_to_rad(25.))):
			push_error("JSON rotation limits not applied to the cached GLB")
			quit(1)
			return
		override[restricted[0].id].enabled = true
		var open_end := Appearance.split_visual(mesh,result.joints,override)
		if not Appearance.joint_pose(open_end.parts[0],part.period*.75).basis.is_equal_approx(Basis(part.axis,deg_to_rad(10.))):
			push_error("Lower stop not enforced")
			quit(1)
			return
		var pose := Appearance.joint_pose(part,part.period/4.)
		if part.mesh.get_surface_count()==0 or not (pose*part.pivot).is_equal_approx(part.pivot) or pose.basis.is_equal_approx(Basis.IDENTITY):
			push_error("Invalid revolute transform")
			quit(1)
			return
		if not Appearance.split_visual(mesh,[{"parent":"missing"}]).is_empty():
			quit(1)
			return
		if not Appearance.split_visual(mesh,[result.joints[0],result.joints[0]]).is_empty():
			quit(1)
			return
		var view := View.new()
		root.add_child(view)
		var hull := MeshInstance3D.new()
		view.viewport.add_child(hull)
		view.bind_hull(hull,{"mesh":mesh,"rig":rig})
		view._process(part.period/4.)
		if hull.mesh!=rig.fixed or hull.get_child_count()!=1 or not hull.get_child(0).transform.is_equal_approx(pose):
			push_error("Animated assembly did not rotate in the flight viewport")
			quit(1)
			return
		view.bind_hull(hull,{"mesh":mesh})
		if not view.moving_hulls.is_empty() or hull.mesh!=mesh:
			quit(1)
			return
		view.free()
	print("SHIPYARD_OK")
	quit(0)
