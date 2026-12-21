extends Control
## Floating-frame viewer. The renderer never advances or extrapolates the world.
## The view API accepts SI offsets with respect to a named origin.
signal rendered

const SkyShader = preload("res://view/sky.gdshader")
const SurfaceShader = preload("res://view/surface.gdshader")
const DIST := 100.0
const FOV := 36.0
const PALETTE := ["69bcdf", "eba96f", "98f6d5", "b29ffa", "f0cf81", "dda0b9"]
const MAX_MESHES := 192
const MAX_MODEL_TYPES := 32
const MAX_MODEL_BYTES := 16*1024*1024
const MODEL_MIN_PIXELS := 3.

var api
var sky := ColorRect.new()
var container := SubViewportContainer.new()
var scene := SubViewport.new()
var camera := Camera3D.new()
var markers := Control.new()
var globe := SphereMesh.new()
var pool: Array[MeshInstance3D] = []
var _sphere_materials: Array[ShaderMaterial] = []
var _surfaces := {}
var _model_paths := {}
var _assets := {}
var _model_lights: Array[DirectionalLight3D] = []
var _centers: Array = []
var _last_centers: Array = []
var strokes := ImmediateMesh.new()
var stroke_style := StandardMaterial3D.new()
var paths := {}

var slots := {}
var positions := {}
var dots := {}
var previous := PackedFloat64Array()
var current := PackedFloat64Array()
var rotations: Array = []
var last_rotations: Array = []
var epoch := 0.0
var interval := 0.0
var received_at := 0
var blending := false
var generation := -1
var needs_fit := true
var dirty := true
var insets := Vector4.ZERO

var anchor := ""
var pan := Vector3.ZERO
var destination := Vector3.ZERO
var distance := 40.0
var goal := 40.0
var yaw := -.33
var pitch := .56
var axes := Basis.IDENTITY
var focal_px := 1.0
var pointer := Vector2.ZERO
var travel := 0.0
var drag := 0
var hovered := ""


func _ready() -> void:
	clip_contents = true
	mouse_filter = Control.MOUSE_FILTER_STOP
	sky.material = ShaderMaterial.new()
	sky.material.shader = SkyShader
	add_child(sky)
	sky.mouse_filter = Control.MOUSE_FILTER_IGNORE
	sky.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	container.stretch = true
	add_child(container)
	scene.transparent_bg = true
	scene.own_world_3d = true
	scene.handle_input_locally = false
	scene.msaa_3d = Viewport.MSAA_2X
	scene.render_target_update_mode = SubViewport.UPDATE_DISABLED
	container.add_child(scene)
	camera.fov = FOV
	camera.near = .02
	camera.far = 5000.
	scene.add_child(camera)
	camera.current = true
	globe.radius = 1.
	globe.height = 2.
	globe.radial_segments = 96
	globe.rings = 48
	var geometry := MeshInstance3D.new()
	geometry.mesh = strokes
	geometry.custom_aabb = AABB(Vector3.ONE * -5010., Vector3.ONE * 10020.)
	scene.add_child(geometry)
	stroke_style.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	stroke_style.vertex_color_use_as_albedo = true
	stroke_style.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	stroke_style.cull_mode = BaseMaterial3D.CULL_DISABLED
	markers.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(markers)
	markers.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	markers.draw.connect(_draw_dots)
	resized.connect(_layout)
	mouse_exited.connect(_exit_pointer)
	_layout()


func setup(host) -> void:
	api = host
	api.catalog_changed.connect(_catalog)
	api.snapshot.connect(_sample)
	api.timing_changed.connect(_timing)
	api.selection_changed.connect(_selected)
	_catalog()
	if api.ready_state:
		_sample()


func set_insets(left: float, right: float, top: float, bottom: float) -> void:
	insets = Vector4(left,right,top,bottom)
	if is_node_ready():
		_layout()


func _layout() -> void:
	container.position = Vector2(insets.x,insets.z)
	container.size = Vector2(maxf(2.,size.x-insets.x-insets.y),maxf(2.,size.y-insets.z-insets.w))
	focal_px = container.size.y * .5 / tan(deg_to_rad(FOV*.5))
	dirty = true


func _catalog() -> void:
	var was_empty := slots.is_empty()
	_release_models()
	slots.clear()
	for i in api.bodies.size():
		slots[str(api.bodies[i].body_id)] = i
	positions.clear()
	dots.clear()
	current = PackedFloat64Array()
	previous = PackedFloat64Array()
	rotations = []
	last_rotations = []
	_centers = []
	_last_centers = []
	blending = false
	needs_fit = was_empty or not slots.has(anchor)
	dirty = true


func _selected(_id: String) -> void:
	dirty = true


func _timing() -> void:
	blending = false
	dirty = true


func _sample() -> void:
	if api.rows.size() != 6*slots.size():
		return
	var now := float(api.time_s)
	var revision := int(api.header.get("motion_revision",0))
	var next_rotations: Array = api.header.get("orientation_xyzw",[])
	var next_centers: Array = api.header.centers_m if api.header.get("centers_m") is Array else []
	var cut: bool = api.header.get("trajectory_break",false)
	# Same-epoch status/command frames acknowledge real work, but they do
	# not start another interpolation segment or move its wall-clock origin.
	if not cut and now == epoch and current == api.rows and rotations == next_rotations and _centers == next_centers:
		generation = revision
		return
	interval = now - epoch
	# Older peers only provide the less precise input revision.
	var continuous: bool = not cut if api.header.has("trajectory_break") else revision == generation
	blending = (not api.paused and continuous and current.size() == api.rows.size()
			and interval > 0. and interval <= .2)
	previous = current
	current = api.rows
	last_rotations = rotations
	rotations = next_rotations
	_last_centers = _centers
	_centers = next_centers
	received_at = Time.get_ticks_usec()
	epoch = now
	generation = revision
	if needs_fit and not slots.is_empty():
		fit_all()
	dirty = true


func _exit_pointer() -> void:
	hovered = ""
	dirty = true


func body_color(id: String) -> Color:
	if _surfaces.has(id):
		return _surfaces[id].color
	return Color(PALETTE[int(slots.get(id,0)) % PALETTE.size()])


func screen_position(id: String) -> Vector2:
	if not positions.has(id):
		return Vector2.INF
	return positions[id].point


func screen_radius(id: String) -> float:
	return float(positions[id].radius) if positions.has(id) else 0.


func pick(position: Vector2) -> String:
	if not container.get_rect().has_point(position):
		return ""
	var best := INF
	var winner := ""
	for id in positions:
		var item: Dictionary = positions[id]
		var delta := position.distance_to(item.point)
		if delta > maxf(10.,item.radius):
			continue
		var score: float = item.depth if item.radius >= 10. else delta * .003 + item.depth
		if score < best:
			best = score
			winner = id
	return winner


func _delta(values: PackedFloat64Array, index: int, origin: int, column := 0) -> Vector3:
	# These three differences are FP64. Godot's default Vector3 stores FP32.
	var a := 6*index + column
	var b := 6*origin + column
	return Vector3(values[a]-values[b], values[a+1]-values[b+1], values[a+2]-values[b+2])


func fit_all() -> void:
	if slots.is_empty() or current.size() != 6*slots.size():
		needs_fit = true
		return
	var primary := 0
	for i in api.bodies.size():
		if float(api.bodies[i].m) > float(api.bodies[primary].m):
			primary = i
	anchor = str(api.bodies[primary].body_id)
	var reach := 0.
	for i in api.bodies.size():
		var offset := _delta(current,i,primary)
		if offset.is_finite():
			var largest := maxf(absf(offset.x),maxf(absf(offset.y),absf(offset.z)))
			var span := largest*(offset/largest).length() if largest>0 else 0.
			reach = maxf(reach,span+float(api.bodies[i].r))
	if reach < 1.e-8:
		reach = 5.
	goal = clampf(reach * focal_px / maxf(1.,.385 * minf(container.size.x,container.size.y)) + reach*.23,1.e-7,1.e26)
	distance = goal
	needs_fit = false
	destination = Vector3.ZERO
	pan = Vector3.ZERO
	dirty = true
	if is_inside_tree():
		_present(1.)


func focus(id: String) -> void:
	if not slots.has(id) or current.is_empty():
		return
	if slots.has(anchor):
		pan -= _delta(current,slots[id],slots[anchor])
		if not pan.is_finite() or pan.length_squared()>1.e34:
			pan=Vector3.ZERO
	anchor = id
	destination = Vector3.ZERO
	var radius := float(api.bodies[slots[id]].r)
	goal = clampf(maxf(radius*5.8, minf(distance, maxf(distance*.38, radius*12.))),1.e-7,1.e26)
	dirty = true


func set_paths(layer: String, curves: Array) -> void:
	# Curve entries contain origin (body ID), points_m (PackedVector3Array)
	# and color (Color). Optional layers can be removed independently.
	if curves.is_empty():
		paths.erase(layer)
	else:
		paths[layer] = curves
	dirty = true


func _process(dt: float) -> void:
	if api == null:
		return
	var weight := 1.-exp(-13.*dt)
	if absf(goal-distance) > distance*1.e-5 or pan.distance_to(destination) > distance*1.e-6:
		distance = exp(lerpf(log(distance),log(goal),weight))
		var moved:=pan.lerp(destination,weight)
		# A small FP32 lerp may round back to its starting point.
		pan=destination if moved==pan and weight>0. else moved
		dirty = true
	if not (dirty or blending):
		return
	var phase := 1.
	if blending:
		phase = clampf((Time.get_ticks_usec()-received_at)*1.e-6/interval,0.,1.)
		if phase >= 1.:
			blending = false
	_present(phase)


func bind_surface(id: String, material: ShaderMaterial, color := Color.WHITE, source_id := "") -> void:
	# Each local material can opt into an inertial direction towards an
	# illuminator. The connection supplies only the physical state rows.
	if material==null:
		_surfaces.erase(id)
		for i in pool.size():
			if pool[i].mesh==globe:
				pool[i].material_override=_sphere_materials[i]
	else:
		_surfaces[id]={"material":material,"color":color,"source":source_id}
	dirty=true


func _surface(id: String,index: int) -> ShaderMaterial:
	if not _surfaces.has(id):
		return null
	var entry: Dictionary=_surfaces[id]
	var mat: ShaderMaterial=entry.material
	var source: String=entry.source
	if not source.is_empty():
		var axis := Vector3.ZERO
		if slots.has(source):
			var ray := _delta(current,int(slots[source]),index)
			var largest := maxf(absf(ray.x),maxf(absf(ray.y),absf(ray.z)))
			if ray.is_finite() and largest>0.:
				axis=(ray/largest).normalized()
		mat.set_shader_parameter("light_direction",axis)
	return mat


func bind_model(kind: String, path: String) -> bool:
	# Only the local presentation layer supplies a filename. The producer
	# selects a previously registered key, never a path or a script.
	if kind.is_empty() or kind.length()>128:
		return false
	if not path.is_empty():
		if (not path.begins_with("res://") or not path.ends_with(".glb")
				or path.contains("..") or path.contains("\\") or not FileAccess.file_exists(path)):
			return false
		if not _model_paths.has(kind) and _model_paths.size()>=MAX_MODEL_TYPES:
			return false
	if _model_paths.get(kind,"")==path:
		return true
	if path.is_empty():
		_model_paths.erase(kind)
	else:
		_model_paths[kind]=path
	_release_models()
	dirty=true
	return true


func _release_models() -> void:
	for i in pool.size():
		var item := pool[i]
		item.visible=false
		if item.mesh!=globe:
			item.mesh=globe
		item.material_override=_sphere_materials[i]
	_assets.clear()
	for light in _model_lights:
		light.visible=false


func _exit_tree() -> void:
	_release_models()
	_model_paths.clear()
	_surfaces.clear()


func _lighting() -> void:
	if not _model_lights.is_empty():
		return
	for setup_data in [[Vector3(-41.,-49.,0.),Color("#fff1db"),1.9],
			[Vector3(34.,127.,0.),Color("#aedaff"),1.4],
			[Vector3(-3.,-155.,0.),Color("#a2d9f7"),.72]]:
		var light := DirectionalLight3D.new()
		light.rotation_degrees=setup_data[0]
		light.light_color=setup_data[1]
		light.light_energy=setup_data[2]
		scene.add_child(light)
		_model_lights.append(light)


func _decode_model(path: String) -> Dictionary:
	var file := FileAccess.open(path,FileAccess.READ)
	if file==null or file.get_length()<20 or file.get_length()>MAX_MODEL_BYTES:
		return {}
	var data := file.get_buffer(file.get_length())
	file.close()
	if (data.size()<20 or data.decode_u32(0)!=0x46546c67 or data.decode_u32(4)!=2
			or data.decode_u32(8)!=data.size() or data.decode_u32(16)!=0x4e4f534a):
		return {}
	var end := 20+data.decode_u32(12)
	if end>data.size() or end>2*1024*1024:
		return {}
	var header = JSON.parse_string(data.slice(20,end).get_string_from_utf8())
	if not header is Dictionary:
		return {}
	for name_key in ["buffers","images"]:
		var parts = header.get(name_key,[])
		if not parts is Array:
			return {}
		for part in parts:
			if not part is Dictionary or part.has("uri"):
				return {}
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	state.handle_binary_image_mode=GLTFState.HANDLE_BINARY_IMAGE_MODE_EMBED_AS_UNCOMPRESSED
	if document.append_from_buffer(data,"",state)!=OK or state.get_meshes().size()!=1:
		return {}
	# Keep only the mesh and its local node transform, never imported scene
	# objects. One cached ArrayMesh is shared by every visible instance.
	var mesh: ArrayMesh=state.get_meshes()[0].mesh.get_mesh()
	if mesh==null or mesh.get_surface_count()==0:
		return {}
	var nodes := state.get_nodes()
	for node in nodes:
		if node.mesh!=0:
			continue
		var local := Transform3D.IDENTITY
		var cursor = node
		var depth := 0
		while cursor!=null:
			depth+=1
			if depth>nodes.size() or cursor.parent>=nodes.size():
				return {}
			local=cursor.xform*local
			cursor=nodes[cursor.parent] if cursor.parent>=0 else null
		var bounds := local*mesh.get_aabb()
		var extent := bounds.get_longest_axis_size()*.5
		if (not local.is_finite() or not bounds.is_finite() or not is_finite(extent)
				or extent<1.e-7 or extent>1.e8 or absf(local.basis.determinant())<1.e-15):
			return {}
		local.origin-=bounds.get_center()
		_lighting()
		return {"mesh":mesh,"local":local,"extent":extent}
	return {}


func _asset(body: Dictionary) -> Dictionary:
	if _model_paths.is_empty():
		return {}
	var tags = body.get("tags",{})
	if not tags is Dictionary:
		return {}
	var key := str(tags.get("model",""))
	if not _model_paths.has(key):
		return {}
	var path: String=_model_paths[key]
	if not _assets.has(path):
		_assets[path]=_decode_model(path)
	return _assets[path]


func _mesh(index: int, tint: Color, asset: Dictionary, surface: ShaderMaterial) -> MeshInstance3D:
	if index == pool.size():
		var item := MeshInstance3D.new()
		item.mesh = globe
		item.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		var mat := ShaderMaterial.new()
		mat.shader = SurfaceShader
		item.material_override = mat
		_sphere_materials.append(mat)
		pool.append(item)
		scene.add_child(item)
	var node := pool[index]
	if asset.is_empty():
		if node.mesh!=globe:
			node.mesh=globe
		if surface==null:
			surface=_sphere_materials[index]
			surface.set_shader_parameter("tint",tint)
		if node.material_override!=surface:
			node.material_override=surface
	elif node.mesh!=asset.mesh:
		node.material_override=null
		node.mesh=asset.mesh
	node.visible = true
	return node


func _quat(frames: Array, i: int) -> Quaternion:
	if i >= frames.size():
		return Quaternion.IDENTITY
	var q: Array = frames[i]
	if q.size() != 4:
		return Quaternion.IDENTITY
	var value := Quaternion(q[0],q[1],q[2],q[3])
	var length_sq := value.length_squared()
	return value.normalized() if is_finite(length_sq) and length_sq>1.e-12 else Quaternion.IDENTITY


func _center_at(samples: Array,i: int) -> Vector3:
	if i>=samples.size() or not samples[i] is Array or samples[i].size()!=3:
		return Vector3.ZERO
	var row: Array=samples[i]
	for value in row:
		if not (value is int or value is float):
			return Vector3.ZERO
	var center := Vector3(row[0],row[1],row[2])
	return center if center.is_finite() else Vector3.ZERO


func _present(phase: float) -> void:
	dirty = false
	if not is_finite(distance) or distance<=0.:
		distance=40.
		goal=distance
	if not pan.is_finite() or not destination.is_finite():
		pan=Vector3.ZERO
		destination=pan
	var back := Vector3(cos(pitch)*sin(yaw),-cos(pitch)*cos(yaw),sin(pitch))
	axes = Basis.looking_at(-back,Vector3.BACK)
	var scale_m := DIST/distance
	camera.transform = Transform3D(axes, back*DIST)
	sky.material.set_shader_parameter("turn",Vector2(yaw,pitch)*260.)
	positions.clear()
	dots.clear()
	var used := 0
	var has_models := false
	var mids := {}
	var canvas := container.get_rect()
	var origin := int(slots.get(anchor,0))
	var blend := phase < 1. and current.size() == previous.size()
	var u2 := phase*phase
	var u3 := u2*phase
	if current.size() == slots.size()*6:
		for id in slots:
			var i := int(slots[id])
			var point := _delta(current,i,origin)
			if blend:
				point = (_delta(previous,i,origin)*(2.*u3-3.*u2+1.) + point*(3.*u2-2.*u3)
						+ _delta(previous,i,origin,3)*((u3-2.*u2+phase)*interval)
						+ _delta(current,i,origin,3)*((u3-u2)*interval))
			point = (point-pan)*scale_m
			if not point.is_finite():
				continue
			mids[id] = point
			var relative := axes.transposed()*point
			var depth := DIST-relative.z
			if not relative.is_finite() or depth <= .02 or depth >= camera.far:
				continue
			var body: Dictionary=api.bodies[i]
			var radius := float(body.r)*scale_m
			if not _model_paths.is_empty() and body.get("tags") is Dictionary:
				var visual = body.tags.get("display_radius_m")
				if (visual is float or visual is int) and visual>0 and is_finite(visual):
					radius=float(visual)*scale_m
			if not is_finite(radius) or radius<0. or radius>camera.far:
				continue
			var center := canvas.get_center()+Vector2(relative.x,-relative.y)*focal_px/depth
			var pixels := focal_px*radius/depth
			if not center.is_finite() or not is_finite(pixels) or not canvas.grow(pixels+5.).has_point(center):
				continue
			positions[id] = {"point":center,"radius":pixels,"depth":depth}
			if pixels < 1.8 or used >= MAX_MESHES:
				dots[id] = center
				continue
			var asset: Dictionary = _asset(body) if pixels>=MODEL_MIN_PIXELS else {}
			var node := _mesh(used,body_color(id),asset,_surface(id,i))
			var q := _quat(rotations,i)
			if blend and i < last_rotations.size():
				q = _quat(last_rotations,i).slerp(q,phase).normalized()
			if asset.is_empty():
				node.transform = Transform3D(Basis(q).scaled(Vector3.ONE*radius), point)
			else:
				var offset := _center_at(_centers,i)
				if blend and not _last_centers.is_empty():
					offset=_center_at(_last_centers,i).lerp(offset,phase)
				var local: Transform3D=asset.local
				var model_scale := radius/float(asset.extent)
				var basis := Basis(q)
				var origin_3d := point-basis*(offset*scale_m)
				var transform_3d := Transform3D(basis.scaled(Vector3.ONE*model_scale),origin_3d)*local
				if not transform_3d.is_finite():
					node.visible=false
					continue
				node.transform=transform_3d
				has_models=true
			used += 1
	for i in range(used,pool.size()):
		pool[i].visible = false
	for light in _model_lights:
		light.visible=has_models
	strokes.clear_surfaces()
	for layer in paths.values():
		for curve in layer:
			var points: PackedVector3Array = curve.points_m
			if points.size() < 2 or not mids.has(curve.origin):
				continue
			var base: Vector3 = mids[curve.origin]
			var drawing := false
			var last := Vector3.ZERO
			var previous_valid := false
			for pt in points:
				var vertex: Vector3 = base+pt*scale_m
				if not vertex.is_finite() or vertex.length_squared()>1.e30:
					if drawing:
						strokes.surface_end()
					drawing=false
					previous_valid=false
					continue
				if not drawing and previous_valid:
					strokes.surface_begin(Mesh.PRIMITIVE_LINE_STRIP,stroke_style)
					strokes.surface_set_color(curve.color)
					strokes.surface_add_vertex(last)
					drawing=true
				if drawing:
					strokes.surface_add_vertex(vertex)
				last=vertex
				previous_valid=true
			if drawing:
				strokes.surface_end()
	scene.render_target_update_mode = SubViewport.UPDATE_ONCE
	markers.queue_redraw()
	rendered.emit()


func _draw_dots() -> void:
	for id in dots:
		if container.get_rect().has_point(dots[id]):
			markers.draw_circle(dots[id],2.1,body_color(id),true,-1.,true)


func _gui_input(event: InputEvent) -> void:
	if api == null:
		return
	if event is InputEventMouseButton:
		if event.pressed and not container.get_rect().has_point(event.position):
			return
		match event.button_index:
			MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN:
				if not event.pressed:
					return
				var radius := 0.
				if slots.has(anchor):
					radius = float(api.bodies[slots[anchor]].r)
				var zoom := -.2 if event.button_index == MOUSE_BUTTON_WHEEL_UP else .2
				goal = clampf(goal*exp(zoom * maxf(.25,event.factor)),maxf(radius*1.08,1.e-7),1.e26)
			MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE:
				if event.pressed:
					drag = event.button_index
					travel = 0.
					pointer = event.position
					if event.double_click and drag == MOUSE_BUTTON_LEFT:
						var chosen := pick(event.position)
						if not chosen.is_empty():
							api.select(chosen)
							focus(chosen)
				else:
					if drag == MOUSE_BUTTON_LEFT and travel < 4.:
						var chosen := pick(event.position)
						if not chosen.is_empty():
							api.select(chosen)
					drag = 0
		dirty = true
		accept_event()
	elif event is InputEventMouseMotion:
		if drag:
			var movement: Vector2 = event.position-pointer
			pointer = event.position
			travel += movement.length()
			if drag == MOUSE_BUTTON_LEFT and not event.shift_pressed:
				yaw -= movement.x*.006
				pitch = clampf(pitch+movement.y*.006,-1.54,1.54)
			else:
				destination += (axes.y*movement.y - axes.x*movement.x)*(distance/focal_px)
			dirty = true
		else:
			var id := pick(event.position)
			if id != hovered:
				hovered = id
				dirty = true
