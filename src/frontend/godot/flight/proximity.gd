extends SubViewportContainer
## Mesh convention matches the orientation editor directly. Nose −Z, top +Y.
var viewport := SubViewport.new()
var camera := Camera3D.new()
var own := Node3D.new()
var target := Node3D.new()
var materials := {}
const LIGHT := Color("#c5d2df")
const DARK := Color("#30393e")
const CYAN := Color("#edf0ed")
const AMBER := Color("#9ec3d3")
const ARM := 5.5


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	stretch = true
	add_child(viewport)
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
	# The collar's flat face is exactly at -ARM. The dorsal stripe makes roll legible.
	frustum(root,2.7,5.6,2.12,1.86,Color("#566268"))
	frustum(root,-2.2,4.2,1.86,.91,Color("#859499"))
	frustum(root,-4.90,1.20,.91,.51,DARK)
	for spec in [[-4.32,.93],[-.1,1.88],[5.49,2.14]]:
		frustum(root,spec[0],.08,spec[1],spec[1],accent)
	frustum(root,5.55,.03,1.98,1.98,DARK)
	panel(root,Vector3(0,.68,5.57),Vector3(.16,2.5,.04),accent)
	panel(root,Vector3(0,1.98,2.6),Vector3(.16,.19,5.6),accent)
	panel(root,Vector3(0,.39,-5.4995),Vector3(.12,.16,.001),LIGHT)


func place(ship: Node3D, pose: Basis, position_m: Vector3, radius: float) -> void:
	ship.transform = Transform3D(pose.scaled(Vector3.ONE*radius/ARM),position_m)


func project(p: Vector3) -> Vector2:
	return camera.unproject_position(p)


func show_attitude(attitude: Basis, view: Basis) -> void:
	target.visible = false
	place(own,attitude,Vector3.ZERO,ARM)
	camera.set_orthogonal(7.8,.1,60)
	camera.transform = Transform3D(view,view.z*24)
	viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
