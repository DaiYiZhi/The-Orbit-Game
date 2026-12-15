extends Control
## Mesh convention matches the orientation editor directly. Nose −Z, top +Y.
var viewport := SubViewport.new()
var render_rect := Rect2()
var camera := Camera3D.new()
var own := Node3D.new()
var aft_mesh: MeshInstance3D
var target := Node3D.new()
var materials := {}
const LIGHT := Color("#c5d2df")
const DARK := Color("#13191f")
const CYAN := Color("#edf0ed")
const AMBER := Color("#8ad6ff")
const ARM := 5.5
const AssemblyVisual = preload("res://flight/appearance.gd")
var moving_hulls := {}
var visual_seconds := 0.


func bind_hull(node: MeshInstance3D, spec: Dictionary) -> void:
	var rig: Dictionary = spec.get("rig",{})
	var fixed: Mesh = rig.fixed if not rig.is_empty() else spec.get("mesh")
	if node.mesh==fixed:
		return
	if moving_hulls.has(node):
		for part in moving_hulls[node]:
			part.hide()
			part.queue_free()
		moving_hulls.erase(node)
	node.mesh = fixed
	if rig.is_empty():
		return
	var nodes: Array[MeshInstance3D] = []
	for joint in rig.parts:
		var part := MeshInstance3D.new()
		if joint.mesh.get_surface_count()>0:
			part.mesh = joint.mesh
		var parent: MeshInstance3D = node if joint.parent<0 else nodes[joint.parent]
		parent.add_child(part)
		part.set_meta("revolute",joint)
		part.transform = AssemblyVisual.joint_pose(joint,visual_seconds)
		nodes.append(part)
	moving_hulls[node] = nodes


func _process(dt: float) -> void:
	if moving_hulls.is_empty() or not is_visible_in_tree():
		return
	visual_seconds += dt
	for hull in moving_hulls:
		if not hull.visible or not hull.is_visible_in_tree():
			continue
		var changed := false
		for part in moving_hulls[hull]:
			var joint: Dictionary = part.get_meta("revolute")
			if joint.sweep>0.:
				part.transform = AssemblyVisual.joint_pose(joint,visual_seconds)
				changed = true
		if changed:
			viewport.render_target_update_mode = SubViewport.UPDATE_ONCE


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(viewport)
	resized.connect(sync_resolution)
	get_window().size_changed.connect(sync_resolution.call_deferred)
	sync_resolution()
	viewport.own_world_3d = true
	viewport.transparent_bg = true
	viewport.msaa_3d = Viewport.MSAA_2X
	viewport.add_child(camera)
	camera.current = true
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color("#9ab3cc")
	env.ambient_light_energy = 0.65
	camera.environment = env
	var light := DirectionalLight3D.new()
	viewport.add_child(light)
	light.rotation_degrees = Vector3(-35,-29,0)
	light.light_energy = 1.1
	viewport.add_child(target)
	viewport.add_child(own)
	build_ship(own,CYAN)
	build_ship(target,AMBER)


func render_bounds() -> Rect2:
	return Rect2(Vector2.ZERO,size)


func _draw() -> void:
	draw_texture_rect(viewport.get_texture(),render_rect,false)


func sync_resolution() -> void:
	if not is_inside_tree() or size.x<=0. or size.y<=0.:
		return
	var window := get_window()
	var logical := window.get_visible_rect().size
	if logical.x<1. or logical.y<1.:
		return
	# The texture covers the rendered area at native pixel density. Layout,
	# labels and input still use the control's logical coordinates.
	var bounds := render_bounds()
	if render_rect!=bounds:
		render_rect = bounds
		queue_redraw()
	var pixels := Vector2i((render_rect.size*Vector2(window.size)/logical).round()).maxi(2)
	if viewport.size!=pixels:
		viewport.size = pixels
		viewport.render_target_update_mode = SubViewport.UPDATE_ONCE


func part(parent: Node3D, mesh: Mesh, pos: Vector3, color: Color) -> MeshInstance3D:
	var model := MeshInstance3D.new()
	if not materials.has(color):
		var mat := StandardMaterial3D.new()
		mat.albedo_color = color
		mat.roughness = 0.83
		mat.metallic = 0.05
		mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		materials[color] = mat
	model.mesh = mesh
	model.material_override = materials[color]
	model.position = pos
	parent.add_child(model)
	return model


func frustum(root: Node3D, z: float, length: float, r_back: float, r_front: float, color: Color) -> void:
	# Exact triangular sections, with the apex on the +Y dorsal axis.
	var a := PackedVector3Array()
	var b := PackedVector3Array()
	for i in 3:
		var v := Vector3(sin(TAU*i/3.),cos(TAU*i/3.),0)
		a.append(v*r_back+Vector3.BACK*length*.5)
		b.append(v*r_front+Vector3.FORWARD*length*.5)
	var vertices := PackedVector3Array([a[0],a[1],a[2],b[2],b[1],b[0]])
	for i in 3:
		var j := (i+1)%3
		vertices.append_array(PackedVector3Array([a[j],a[i],b[i],b[i],b[j],a[j]]))
	var layers := []
	layers.resize(Mesh.ARRAY_MAX)
	layers[Mesh.ARRAY_VERTEX] = vertices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES,layers)
	part(root,mesh,Vector3(0,0,z),color)


func panel(root: Node3D, pos: Vector3, dims: Vector3, color: Color, angle := 0.0) -> void:
	var box := BoxMesh.new()
	box.size = dims
	part(root,box,pos,color).rotation.z = angle


func build_ship(root: Node3D, accent: Color) -> void:
	# Trace each taper with its actual three edges and cross-sections.
	var outline := PackedVector3Array()
	for i in 3:
		var axis := Vector3(sin(TAU*i/3.),cos(TAU*i/3.),0)
		var next := Vector3(sin(TAU*(i+1)/3.),cos(TAU*(i+1)/3.),0)
		var previous := Vector3.INF
		for spec in [[5.5,2.12],[2.7,1.99],[-.1,1.86],[-2.2,1.385],[-4.3,.91],[-5.5,.51]]:
			var at: Vector3 = axis*spec[1]*1.009+Vector3.BACK*spec[0]
			if previous.is_finite():
				outline.append(previous)
				outline.append(at)
			outline.append(at)
			outline.append(next*spec[1]*1.009+Vector3.BACK*spec[0])
			previous = at
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = outline
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES,arrays)
	part(root,mesh,Vector3.ZERO,LIGHT)
	# The collar's flat face is exactly at -ARM. The dorsal stripe makes roll legible.
	frustum(root,2.7,5.6,2.12,1.86,Color("#121920"))
	frustum(root,-2.2,4.2,1.86,.91,Color("#1a232b"))
	frustum(root,-4.90,1.20,.91,.51,DARK)
	for spec in [[-4.32,.93],[-.1,1.88],[5.49,2.14]]:
		frustum(root,spec[0],.08,spec[1],spec[1],accent)
	frustum(root,5.55,.03,1.98,1.98,DARK)
	panel(root,Vector3(0,.68,5.57),Vector3(.16,2.5,.04),accent)
	panel(root,Vector3(0,1.98,2.6),Vector3(.16,.19,5.6),accent)
	panel(root,Vector3(0,.39,-5.4995),Vector3(.12,.16,.001),LIGHT)


func place(ship: Node3D, pose: Basis, position_m: Vector3, radius: float) -> void:
	ship.transform = Transform3D(pose.scaled(Vector3.ONE*radius/ARM),position_m)


func fit_legacy(ship: Node3D, art: Dictionary) -> void:
	# Keep the existing normalized nose and port transforms for the HUD.
	var visual := ship.get_node_or_null("HullGLB") as MeshInstance3D
	if not visual and art.is_empty():
		return
	if not visual:
		visual = MeshInstance3D.new()
		visual.name = "HullGLB"
		ship.add_child(visual)
	if art.is_empty()!=(visual.mesh==null):
		for child in ship.get_children():
			child.visible = (child==visual) != art.is_empty()
	if art.is_empty():
		bind_hull(visual,{})
	else:
		bind_hull(visual,art)
		visual.transform = Transform3D(art.basis,art.offset).scaled(Vector3.ONE*art.aft_scale)


func project(p: Vector3) -> Vector2:
	return render_rect.position+camera.unproject_position(p)*render_rect.size/Vector2(viewport.size)


func show_attitude(attitude: Basis, view: Basis, spec: Dictionary = {}) -> void:
	target.visible = false
	own.visible = spec.is_empty()
	if own.visible:
		place(own,attitude,Vector3.ZERO,ARM)
		if aft_mesh:
			aft_mesh.hide()
	else:
		if not aft_mesh:
			aft_mesh = MeshInstance3D.new()
			viewport.add_child(aft_mesh)
		aft_mesh.show()
		bind_hull(aft_mesh,spec)
		# Fit the hull's transverse envelope in this body-fixed view. A
		# shifting COM moves the hull and camera together, not the outline.
		var base := attitude.scaled(Vector3.ONE*float(spec.aft_scale))
		aft_mesh.transform = Transform3D(base*spec.basis,base*spec.offset)
	camera.set_orthogonal(7.8,.1,60)
	camera.transform = Transform3D(view,view.z*24)
	viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
