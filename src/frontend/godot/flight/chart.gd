extends "res://flight/proximity.gd"
## Perspective camera in a floating frame. One rendered height is UNIT scene units.
## Keep the same mapping for spheres, path vertices, ship meshes and HUD anchors.
const Geo = preload("res://flight/geometry.gd")
const Sampling = preload("res://flight/sampling.gd")
const Globe = preload("res://flight/globe.gdshader")
const UNIT := 100.0
const FOV := 40.0
const DIST := UNIT * .5 / tan(deg_to_rad(FOV*.5))
const FAR_LAYER := 1800.0
const BASE := Color("#e0e5eb")
const PLAN := Color("#ff995b")
const PATH := Color("#566268")
var worlds := {}
var spheres := {}
var shapes := {}
var labels := {}
var typed_pool: Array[MeshInstance3D] = []
var typed_count := 0
var curves := ImmediateMesh.new()
var guides = preload("res://flight/orbit_guides.gd").new()
var context_paths = preload("res://flight/forecast_context.gd").new()
var pick_paths := []
var stroke := StandardMaterial3D.new()
var globe := SphereMesh.new()
var surface_quad := QuadMesh.new()
var unit_scale := 1.0
var eye := Vector3.ZERO
var pivot := Vector3.ZERO
var view := Basis.IDENTITY
var pixels := 1.0
var under_panels := false
var span := 1.0
var self_point := Vector3.ZERO
var other_point := Vector3.ZERO
var reference_point := Vector3.ZERO
var reference_shift := PackedFloat64Array([0.,0.,0.])
var node_pos := Vector3.INF
var apoapsis := Vector3.INF
var ring_screen := PackedVector2Array()
var model
var look_at_id := ""
var origin_id := ""
var frame_pair := false
var pair_only := false
var geometry = preload("res://flight/plot_geometry.gd").new()
var plot_origin := Vector3.ZERO
var focus_offset := Vector3.ZERO
var planner
var drawing := false
var pool := []
var used := 0
const MAX_MODELS := 36
var cached_extent := 0.0
var extent_session := ""
var extent_frame := -999


# Keep the clearance separately. A metre-scale eye-to-surface distance can
# disappear entirely when a planet-sized centre and radius are rounded to FP32.
class Surface:
	var axis: Vector3
	var angular_radius: float
	var tangent_cos2: float
	var numerator: float
	var triangles: TriangleMesh
	var inverse: Transform3D

	func _init(center: Vector3, distance: float, radius: float):
		axis = center.normalized()
		angular_radius = radius/distance
		numerator = (distance-radius)*(1.+angular_radius)
		tangent_cos2 = numerator/distance

	func hit(ray: Vector3) -> float:
		var cosine := ray.dot(axis)
		if cosine<=0.:
			return INF
		var disc := cosine*cosine-tangent_cos2
		if angular_radius<.1:
			# Tiny distant disks need the sine form to resolve their limb.
			disc = angular_radius*angular_radius-ray.cross(axis).length_squared()
		if disc<0.:
			return INF
		if triangles:
			# The sphere only rejects misses. Convert the triangle hit back to
			# distance along the original unit ray, before depth compression.
			var direction := inverse.basis*ray
			var result := triangles.intersect_ray(inverse.origin,direction.normalized())
			if result.is_empty():
				return INF
			return inverse.origin.distance_to(result.position)/direction.length()
		return numerator/(cosine+sqrt(disc))


func _ready() -> void:
	super()
	surface_quad.size = Vector2(2.,2.)
	globe.radius = 1.0
	globe.height = 2.0
	globe.radial_segments = 112
	globe.rings = 64
	stroke.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	stroke.vertex_color_use_as_albedo = true
	stroke.cull_mode = BaseMaterial3D.CULL_DISABLED
	var lines := MeshInstance3D.new()
	lines.mesh = curves
	lines.custom_aabb = AABB(Vector3.ONE*-4000,Vector3.ONE*8000)
	viewport.add_child(lines)
	viewport.add_child(guides)
	viewport.add_child(context_paths)


func full_extent() -> float:
	if not model.live:
		return model.solar.full
	if not model.feed.ready:
		return 1.0
	var session: String = model.instance
	var frame := int(model.feed.frame.get("frame_sequence",0))
	if model.fleet and cached_extent>0. and session==extent_session and frame>=extent_frame and frame-extent_frame<120:
		return cached_extent
	var central: String = "sun" if model.feed.slots.has("sun") else model.reference
	var high := 0.0
	for key in model.feed.order:
		high = maxf(high,model.feed.relative(key,central).length()+model.radius(key))
	cached_extent = maxf(1e-16,high*2.65)
	extent_session = session
	extent_frame = frame
	return cached_extent


func local_extent(key: String) -> float:
	if model.live:
		if model.feed.lagrange.points.has(key):
			var point: Dictionary = model.feed.lagrange.points[key]
			return maxf(1.,model.feed.display_relative(point.b,point.a).length()*.35)
		if model.is_ship(key):
			if model.hull_models.has(key):
				return maxf(model.hull_radii[key]*5.,1.)
			return maxf(model.hull_radii[key]*14.,50.)
		return maxf(model.radius(key)*3.4,1.)
	if key=="earth":
		return 1.15e9
	if key=="moon" or key=="":
		return 1.24e7
	return maxf(1.0,model.solar.objects[key].r*4.0)


func pair_extent() -> float:
	if not model.live:
		return maxf(15.0,(model.center+Vector3.BACK*ARM).length()+2*ARM)*1.25
	if model.pair_ready():
		var r: float = model.feed.display_relative(model.subject(),model.partner).length()
		return maxf(1,(r+model.hull_radii[model.subject()]+model.hull_radii[model.partner])*1.25)
	return maxf(1,model.radius(model.subject())*4)


func center_on(delta: Vector3) -> void:
	# Blend between nested centres in log-scale navigation. The two limiting
	# cases are exact, so AU terms never enter a metre-scale subtraction.
	var weight := smoothstep(delta.length()*1.85,delta.length()*5.2,span)
	if weight>0.0:
		pivot = pivot.lerp(delta,weight)


func align_practice() -> void:
	origin_id = ""
	# Keep the port offsets small even if the lunar primary is billions of metres away.
	var home: Vector3 = model.port_origin
	var frame: Basis = model.port_frame
	var between: Vector3 = (model.center-Vector3.BACK*ARM)*.5
	pivot = frame*(model.tip()*.5).lerp(between,smoothstep(1.5,12.0,span))
	worlds = {}
	for key in model.solar.objects:
		var entry: Dictionary = model.solar.objects[key]
		worlds[key] = {"p":entry.p-home,"r":entry.r,"label":entry.label}
	if worlds.has(look_at_id):
		pivot = worlds[look_at_id].p
	else:
		for key in ["moon","earth","sun"]:
			if worlds.has(key):
				center_on(worlds[key].p)
	self_point = frame*model.center
	other_point = -frame.z*ARM
	reference_point = -home


func align_live() -> void:
	var f = model.feed
	var key: String = model.subject()
	origin_id = look_at_id
	pivot = Vector3.ZERO
	if f.lagrange.points.has(origin_id) and not f.display_relative(origin_id,f.lagrange.points[origin_id].a).is_finite():
		origin_id = f.lagrange.points[look_at_id].a
	if frame_pair and model.pair_ready() and origin_id=="":
		origin_id = key
		pivot = f.display_relative(model.partner,key)*.5
	else:
		pivot = focus_offset
	self_point = f.display_relative(key,origin_id)
	other_point = f.display_relative(model.partner,origin_id)
	worlds = {}
	for id in model.world_ids:
		var xyz: PackedFloat64Array = f.displacement(id,origin_id,false,true)
		worlds[id] = {"p":Vector3(xyz[0],xyz[1],xyz[2]),"xyz":xyz,"r":model.radius(id),"label":model.label(id)}
	# Recompute this translation on each display tick, independent of forecast
	# cadence. An empty key denotes the inertial origin, never the first body.
	reference_shift = f.displacement(model.reference,origin_id,false,true)
	if reference_shift.is_empty():
		reference_shift = PackedFloat64Array([0.,0.,0.])
	reference_point = Vector3(reference_shift[0],reference_shift[1],reference_shift[2])


func camera_position(point: Vector3) -> Vector3:
	return (point-pivot)*unit_scale - eye


func render_bounds() -> Rect2:
	if under_panels:
		return Rect2(-global_position,get_viewport_rect().size)
	return super()


func screen_point(p: Vector3) -> Vector2:
	var q := view.transposed()*p
	if q.z>=-.05:
		return Vector2.INF
	return size*.5+Vector2(q.x,-q.y)*pixels/(-q.z)


func visible_point(p: Vector3, ignore := "") -> bool:
	if p.dot(view.z)>=-camera.near:
		return false
	var distance := p.length()
	var ray := p/distance
	for key in spheres:
		if key==ignore:
			continue
		var surface: Surface = spheres[key]
		if surface.hit(ray)<distance:
			return false
	return true


func surface_at(pixel: Vector2) -> String:
	var uv := (pixel-size*.5)/pixels
	var ray := view*Vector3(uv.x,-uv.y,-1.).normalized()
	var nearest := INF
	var id := ""
	for key in spheres:
		var surface: Surface = spheres[key]
		var depth := surface.hit(ray)
		if depth<nearest:
			nearest = depth
			id = key
	return id


func anchor(world: Vector3) -> Vector2:
	var p := camera_position(world)
	return screen_point(p) if visible_point(p) else Vector2.INF


func track_position(q: Vector3) -> Vector3:
	if not model.plot.active() or not model.plot.rotating:
		return q
	return plot_origin+model.plot.axes*q if model.plot.valid and q.is_finite() else Vector3.INF


func track_anchor(q: Vector3) -> Vector2:
	var p := track_position(q)
	return anchor(p) if p.is_finite() else Vector2.INF


func sample_point(id: String, time: float, edge: String, branch: String) -> Vector3:
	var draft := branch in ["draft","ideal"]
	if model.plot.active():
		var q: PackedFloat64Array = model.plot.sample(model,id,time,edge,branch)
		if q.size()<3:
			return Vector3.INF
		if not model.plot.rotating:
			return Sampling.translated(q,[],1.,reference_shift)
		return track_position(Vector3(q[0],q[1],q[2]))
	var sample := Sampling.relative(model.review.tracks_for(model.feed,branch,model.reference),id,model.reference,time,edge,
			1. if draft else model.feed.scale,model.feed.inertial_shift)
	if sample.is_empty():
		return Vector3.INF
	return Sampling.translated(sample,[],1.,reference_shift)


func make_sphere(key: String) -> MeshInstance3D:
	var sphere := MeshInstance3D.new()
	sphere.mesh = globe
	var mat := ShaderMaterial.new()
	mat.shader = Globe
	mat.render_priority = Material.RENDER_PRIORITY_MIN
	mat.set_shader_parameter("far_layer",FAR_LAYER)
	mat.set_shader_parameter("max_depth",camera.far*.99)
	sphere.material_override = mat
	viewport.add_child(sphere)
	shapes[key] = sphere
	return sphere


func eye_distance(item: Dictionary) -> float:
	var xyz = item.get("xyz",item.p)
	var x: float = (xyz[0]-pivot.x)*unit_scale-eye.x
	var y: float = (xyz[1]-pivot.y)*unit_scale-eye.y
	var z: float = (xyz[2]-pivot.z)*unit_scale-eye.z
	return sqrt(x*x+y*y+z*z)


func clear_surfaces() -> void:
	# Panning, changing focus or zooming about a ship can put the nominal
	# eye inside a world. Back up along the optical axis until the whole
	# near plane clears the surface. Every layer uses this corrected eye.
	var margin := camera.near*maxf(2.,size.length()/pixels)
	for key in worlds:
		var item: Dictionary = worlds[key]
		item.art = model.appearance.current.get("body/"+key,{})
		var r: float = item.r*unit_scale*item.art.get("bound",1.)
		if r<=0.:
			continue
		var d := eye_distance(item)
		if d>=r+margin:
			continue
		var along := camera_position(item.p).dot(view.z)
		var deficit := (r+margin-d)*(r+margin+d)
		var root := sqrt(along*along+deficit)
		var shift := along+root if along>=0. else deficit/(root-along)
		eye += view.z*(shift*1.000001)


func irregular_body(node: MeshInstance3D, art: Dictionary, surface: Surface,
		p: Vector3, radius: float, distance: float, light: Vector3) -> void:
	var local: Transform3D = art.local.scaled(Vector3.ONE*radius)
	local.origin += p
	surface.triangles = art.surface
	surface.inverse = local.affine_inverse()
	var ratio := minf(1.,FAR_LAYER/distance)
	node.transform = local.scaled(Vector3.ONE*ratio)
	if node.mesh!=art.mesh:
		node.material_override = null
		node.mesh = art.mesh
		for i in node.mesh.get_surface_count():
			var mat := ShaderMaterial.new()
			mat.shader = Globe
			mat.render_priority = Material.RENDER_PRIORITY_MIN
			mat.set_shader_parameter("far_layer",FAR_LAYER)
			mat.set_shader_parameter("max_depth",camera.far*.99)
			mat.set_shader_parameter("irregular",true)
			var src = node.mesh.surface_get_material(i)
			if src is BaseMaterial3D:
				mat.set_shader_parameter("tint",src.albedo_color)
				mat.set_shader_parameter("mapped",src.albedo_texture!=null)
				mat.set_shader_parameter("albedo_map",src.albedo_texture)
			node.set_surface_override_material(i,mat)
	for i in node.mesh.get_surface_count():
		var mat: ShaderMaterial = node.get_surface_override_material(i)
		mat.set_shader_parameter("inv_ratio",1./ratio)
		mat.set_shader_parameter("sunlight",light)


func place_spheres() -> void:
	for key in shapes.keys():
		if not worlds.has(key) or worlds[key].art.has("mesh")!=(shapes[key].material_override==null):
			shapes[key].queue_free()
			shapes.erase(key)
		else:
			shapes[key].visible = false
	spheres.clear()
	for key in worlds:
		var item: Dictionary = worlds[key]
		var p := camera_position(item.p)
		var art: Dictionary = item.art
		var r: float = item.r*unit_scale*art.get("bound",1.)
		var d := eye_distance(item)
		if r<=0 or p.dot(view.z)>=r or pixels*r/d<.8:
			continue
		var surface := Surface.new(p,d,r)
		spheres[key] = surface
		var sphere: MeshInstance3D = shapes[key] if shapes.has(key) else make_sphere(key)
		sphere.visible = true
		var light := Vector3.ZERO
		if not art.is_empty() and worlds.has("sun"):
			light = (worlds.sun.p-item.p).normalized()
		if art.has("mesh"):
			irregular_body(sphere,art,surface,p,item.r*unit_scale,d,light)
			continue
		var mat: ShaderMaterial = sphere.material_override
		mat.set_shader_parameter("mapped",art.has("albedo"))
		mat.set_shader_parameter("albedo_map",art.get("albedo"))
		mat.set_shader_parameter("sunlight",light)
		var close := surface.angular_radius>.35
		mat.set_shader_parameter("analytic",close)
		if close:
			# A huge mesh has neither the precision nor the tessellation for
			# a local horizon. Rasterize just the near ray/sphere intersection.
			sphere.mesh = surface_quad
			sphere.transform = Transform3D(Basis.IDENTITY,-view.z)
			mat.set_shader_parameter("axis",surface.axis)
			mat.set_shader_parameter("numerator",surface.numerator)
			mat.set_shader_parameter("tangent_cos2",surface.tangent_cos2)
			mat.set_shader_parameter("inv_distance",1./d)
		else:
			# Compress distant directions around the eye without changing angular size.
			var ratio := minf(1.0,FAR_LAYER/(d-r))
			mat.set_shader_parameter("inv_ratio",1./ratio)
			sphere.mesh = globe
			sphere.transform = Transform3D(Basis.IDENTITY.scaled(Vector3.ONE*r*ratio),p*ratio)
	for key in worlds:
		var item: Dictionary = worlds[key]
		var p := camera_position(item.p)
		var q := screen_point(p)
		if not render_rect.grow(12).has_point(q) or not visible_point(p,key):
			continue
		var r := float(item.r)*unit_scale*pixels/maxf(.01,-p.dot(view.z))
		if r < size.y*.54:
			labels[key] = {"pos":q,"name":item.label,"radius":r,"ship":false}


func path(points: PackedVector3Array, origin: Vector3, color: Color, dashed := false, thick := 2.0, tail := false,
		palette := PackedColorArray()) -> void:
	if points.size()<2:
		return
	var a := camera_position(points[0]+origin)
	var forward := -view.z
	for i in range(1,points.size()):
		var b := camera_position(points[i]+origin)
		if i%2 or not dashed or (tail and i==points.size()-1):
			var z1 := a.dot(forward)
			var z2 := b.dot(forward)
			if maxf(z1,z2)>.2 and minf(z1,z2)<FAR_LAYER:
				var start := a if z1>=.2 else a.lerp(b,(.2-z1)/(z2-z1))
				var end := b if z2>=.2 else b.lerp(a,(.2-z2)/(z1-z2))
				var axis := start.cross(end)
				if axis.length_squared()>1e-16:
					if not drawing:
						curves.surface_begin(Mesh.PRIMITIVE_TRIANGLES,stroke)
						drawing = true
					var unit := axis.normalized()*(thick*.5/pixels)
					var l := unit*maxf(.2,z1)
					var r := unit*maxf(.2,z2)
					curves.surface_set_color(color if palette.is_empty() else palette[i-1])
					curves.surface_add_vertex(start+l)
					curves.surface_add_vertex(start-l)
					if not palette.is_empty():
						curves.surface_set_color(palette[i])
					curves.surface_add_vertex(end+r)
					curves.surface_add_vertex(end+r)
					curves.surface_add_vertex(end-r)
					if not palette.is_empty():
						curves.surface_set_color(palette[i-1])
					curves.surface_add_vertex(start-l)
		a = b


func orbit_parent(id: String) -> String:
	return model.parent_body(id)


func close_pair() -> bool:
	# Framing a pair sets only the pivot. Zooming out brings the rest of the
	# scene back, including in the large fleet scenario.
	return pair_only or (frame_pair and model.pair_ready() and span<=minf(100000.,pair_extent()*4.))


func live_guides() -> void:
	# Context only. A moon's orbit is relative to its planet, independent of
	# the selected display reference or the extent of the numerical forecast.
	var f = model.feed
	if guides.display==guides.Display.OFF or not f.metric or close_pair() or model.plot.rotating:
		return
	for key in worlds:
		var watched: bool = model.review.watched.has(key)
		if guides.display==guides.Display.FOCUS and not watched and model.selected!=key:
			continue
		if not watched and (key=="moon" or span<1e9):
			continue
		var parent := orbit_parent(key)
		if not worlds.has(parent):
			continue
		var mass := float(f.bodies[parent].get("m",0))+float(f.bodies[key].get("m",0))
		var gm: float = float(f.info.get("G",0))*mass*pow(f.scale,3)
		if not is_finite(gm) or gm<=0.:
			continue
		var r: Vector3 = f.display_relative(key,parent)
		var v: Vector3 = f.display_relative(key,parent,true)
		if not r.is_zero_approx() and not r.cross(v).is_zero_approx() and span>r.length()*.02 and span<r.length()*1200:
			var ring := preload("res://flight/solar.gd").ellipse(r,v,gm,worlds[parent].p)
			if not ring.is_empty():
				path(ring.points,Vector3.ZERO,Color("#77b4cf") if watched else PATH,false,1.7)


func draw_paths() -> void:
	curves.clear_surfaces()
	pick_paths.clear()
	drawing = false
	apoapsis = Vector3.INF
	node_pos = Vector3.INF
	ring_screen.clear()
	if not model.live:
		for key in model.solar.rings:
			var ring: Dictionary = model.solar.rings[key]
			if not ring.is_empty() and span>ring.a*.12 and span<ring.a*1200:
				path(ring.points,reference_point,PATH,false,1.7)
		if span>1e5 and span<1.2e9:
			path(model.example.base,reference_point,BASE)
			if model.delta>0:
				path(model.example.future,reference_point,PLAN,true,1.9)
				var far := Vector3.ZERO
				for v in model.example.future:
					if v.length_squared()>far.length_squared():
						far = v
				if model.previous_ref!="earth" and model.example.pe>0:
					apoapsis = far+reference_point
			node_pos = model.example.future[0]+reference_point
			for v in model.example.base:
				ring_screen.append(anchor(v+reference_point))
	else:
		live_guides()
		var plot = model.plot
		if not plot.active() and model.feed.replay.is_empty():
			model.orbit_window.sync(model.feed)
		if plot.valid:
			plot_origin = reference_point
			geometry.draw(self)
		for group in model.review.groups:
			if not model.feed.replay.is_empty() or not model.review.event_frame.is_empty():
				break
			# Preserve the zero history for readouts but never pick the
			# reference object's stationary base line as an orbit.
			if group.id==model.reference and group.branch in ["base","history"]:
				continue
			if plot.active() and not plot.valid:
				continue
			if pair_only:
				continue
			var live: Vector3 = model.feed.display_relative(group.id,origin_id)
			if not live.is_finite():
				continue
			if plot.valid and plot.rotating:
				live = plot.axes.transposed()*model.feed.display_relative(group.id,plot.anchor)
			var part := Sampling.display_group(group,plot.zero_shift if plot.valid and plot.rotating else reference_shift,model.feed.display_clock,live,span,size.y)
			if not part.is_empty() and not plot.active():
				part = model.orbit_window.trim(part)
			if part.is_empty():
				continue
			var col := PLAN if group.branch=="draft" else (Color("#748188") if group.branch=="history" else BASE)
			if group.branch=="base":
				col = model.visual_color(group.id,"orbit_color",Color("#8ad6ff") if group.id==model.partner else BASE)
			var vertices: PackedVector3Array = part.display
			var dashed: bool = group.branch!="base"
			if plot.valid:
				geometry.draw_drops(self,part)
				if plot.rotating:
					vertices = Transform3D(plot.axes,plot_origin)*vertices
				dashed = group.id==model.pilot and group.branch=="base" and model.review.draft.has(group.id)
				if group.id==model.pilot and group.branch=="base":
					col = Color("#c0c7ce") if dashed else Color("#ffb483")
			var width := 2.1 if group.id in [model.pilot,model.selected,model.partner] else 1.15
			if group.branch=="ideal":
				# A close fit can put both curves in the same screen pixel.
				# Leave a dashed rim around the solid engine prediction.
				width = 4.5
				col = Color("#cda4ff")
				dashed = true
			elif group.branch=="draft" and not model.review.ideal.is_empty():
				dashed = false
			var palette := PackedColorArray()
			if plot.valid and plot.proximity:
				palette = geometry.profile.palette(part,col)
				if not palette.is_empty():
					width = 2.7
			path(vertices,Vector3.ZERO,col,dashed,width,group.branch=="history",palette)
			if group.branch!="history":
				pick_paths.append(part)
	if drawing:
		curves.surface_end()


func vessel(node: Node3D, key: String, title: String, p: Vector3, attitude: Basis, radius: float) -> void:
	var at := camera_position(p)
	var q := screen_point(at)
	var r := radius*unit_scale
	var px := r*pixels/maxf(.01,-at.dot(view.z))
	node.visible = px>=1.5 and at.length()<FAR_LAYER and at.dot(view.z)<r
	if node.visible:
		place(node,attitude,at,r)
	if render_rect.grow(10).has_point(q) and visible_point(at):
		labels[key] = {"pos":q,"name":title,"radius":px,"ship":true}


func place_model(key: String, at: Vector3, ratio := 1.) -> bool:
	var com = model.attitude(key).get("com_body_m")
	if model.review.event_frame.is_empty() and model.feed.replay.is_empty():
		com = model.feed.frame.get("centers",{}).get(key,com)
	if not com is Array or com.size()!=3:
		return false
	if typed_count==typed_pool.size():
		var extra := MeshInstance3D.new()
		viewport.add_child(extra)
		typed_pool.append(extra)
	var node := typed_pool[typed_count]
	typed_count += 1
	var spec: Dictionary = model.hull_models[key]
	if node.mesh!=spec.mesh:
		node.mesh = spec.mesh
	var origin := Vector3(com[0],com[1],com[2])
	if model.review.event_frame.is_empty() and model.feed.replay.is_empty():
		origin = model.feed.motion.com(key,origin)
	var base: Basis = model.basis_for(key).scaled(Vector3.ONE*unit_scale*ratio)
	node.transform = Transform3D(base*spec.basis,at+base*(spec.offset-origin))
	node.visible = true
	return true


func ship_depth_scale(depth: float) -> float:
	# Match globe.gdshader beyond the local layer. Scale both the centre
	# and the mesh about the eye so crossing it never changes angular size.
	if depth<=FAR_LAYER:
		return 1.
	var amount := minf(1.,log(depth/FAR_LAYER)/(40.*log(2.)))
	return lerpf(FAR_LAYER,camera.far*.99,amount)/depth


func place_ships() -> void:
	own.visible = false
	target.visible = false
	for i in typed_count:
		typed_pool[i].visible = false
	typed_count = 0
	for i in used:
		pool[i].visible = false
	used = 0
	if not model.live:
		fit_legacy(own,{})
		fit_legacy(target,{})
		vessel(own,"@own",model.practice_names[0],self_point,model.body(),ARM)
		vessel(target,"@target",model.practice_names[1],other_point,model.port_frame*Basis(Vector3.UP,PI),ARM)
		return
	var f = model.feed
	if model.plot.valid and not is_finite(model.review.hover) and not model.review.shows_live_time(f):
		# Never fill an unsampled preview with live positions or attitudes.
		return
	var selected: String = model.subject()
	var keys: Array = model.ship_ids
	var priority := []
	if model.fleet and close_pair() and not model.engagement:
		keys = [selected,model.partner]
	elif keys.size()>MAX_MODELS:
		# Reserve visible slots before scanning the roster in catalogue order.
		for id in [selected,model.partner,model.selected,look_at_id]:
			if model.ships.has(id) and not priority.has(id):
				priority.append(id)
	var projection := view.transposed()
	var viewport_rect := Rect2(Vector2.ZERO,size)
	var half_size := size*.5
	var radii: Dictionary = model.hull_radii
	var names: Dictionary = model.titles
	var attitudes: Dictionary = f.frame.get("attitudes",{})
	var replay: bool = not model.review.event_frame.is_empty()
	# Resolve the common origin once per fleet draw. Subtract the FP64
	# columns before constructing Vector3, retaining the dedicated relative
	# particle path for the docking pair and virtual reference frames.
	var state: PackedFloat64Array = f.display_rows
	var slots: Dictionary = f.slots
	var ref: int = int(slots.get(origin_id,-1))*6
	var direct: bool = model.fleet and ref>=0 and not replay and not origin_id in f.pair_ids
	var factor: float = f.scale
	for index in range(-priority.size(),keys.size()):
		var key: String = priority[index] if index<0 else keys[index]
		if index>=0 and priority.has(key):
			continue
		var p: Vector3
		if direct:
			var i: int = slots[key]*6
			p = Vector3((state[i]-state[ref])*factor,(state[i+1]-state[ref+1])*factor,
						(state[i+2]-state[ref+2])*factor)
		else:
			p = f.display_relative(key,origin_id)
		if replay:
			p = model.review.event_position(key,model.plot.anchor if model.plot.valid else origin_id)
			if model.plot.valid:
				p += plot_origin
			if not p.is_finite():
				continue
		var at := camera_position(p)
		var v := projection*at
		if v.z>=-.05:
			continue
		var q := half_size+Vector2(v.x,-v.y)*pixels/(-v.z)
		var r: float = radii[key]
		var px := r*unit_scale*pixels/(-v.z)
		var extent := minf(px+6,size.y)
		if not render_rect.grow(extent).has_point(q) or not visible_point(at):
			continue
		var known: bool = not model.attitude(key).is_empty() if replay else attitudes.has(key)
		# Preserve every visible ID for picking. The overlay batches small
		# markers and limits text independently from the 3D instance budget.
		labels[key] = {"pos":q,"name":names[key],"radius":px if known else 0.,"ship":true}
		if not known or px<1.5:
			continue
		# Keep the mesh budget available for ships in the clear part of the map.
		if key!=selected and key!=model.partner and not viewport_rect.grow(extent).has_point(q):
			labels[key].radius = 0.
			continue
		var ratio := ship_depth_scale(-v.z)
		at *= ratio
		if model.hull_models.has(key):
			if used+typed_count>=MAX_MODELS or not place_model(key,at,ratio):
				labels[key].radius = 0.
			continue
		var node: Node3D
		if key==selected:
			node = own
		elif key==model.partner:
			node = target
		else:
			if used+typed_count>=MAX_MODELS:
				labels[key].radius = 0.
				continue
			if used==pool.size():
				var extra := own.duplicate()
				viewport.add_child(extra)
				pool.append(extra)
			node = pool[used]
			used += 1
		node.visible = true
		fit_legacy(node,model.hull_for(key))
		place(node,model.basis_for(key),at,r*unit_scale*ratio)


func present(state, axes: Basis, height_m: float, pan: Vector2, anchor_id: String, port_zoom: float) -> void:
	if size.x<1 or size.y<1:
		return
	sync_resolution()
	model = state
	view = axes
	span = height_m
	look_at_id = anchor_id
	unit_scale = UNIT/span
	pixels = size.y*DIST/UNIT
	eye = view.z*DIST - (view.x*pan.x-view.y*pan.y)*(UNIT/size.y)
	camera.transform = Transform3D(view,Vector3.ZERO)
	labels.clear()
	if model.live:
		align_live()
	else:
		align_practice()
	var port: bool = model.port_view and not model.live
	var min_span := maxf(2.5,model.hull_radii.get(look_at_id,0.))
	if not port and span<min_span and (not model.live or model.feed.metric):
		# Narrow the lens once the eye approaches the focused hull.
		var ratio := span/min_span
		unit_scale *= ratio
		pixels /= ratio
	if port:
		unit_scale = UNIT/3.0
		pivot = self_point
		eye = -view.z*(ARM-1.4)*unit_scale
		var port_fov := clampf(64.0/port_zoom,12,105)
		pixels = size.y*.5/tan(deg_to_rad(port_fov*.5))
	# Extend the same lens under the HUD. Offset the near plane so the
	# optical axis still passes through the centre used by screen_point(),
	# picking and the sky grid, including with asymmetric drawers.
	var near_plane := .2
	var shift := (render_rect.get_center()-size*.5)*Vector2(1.,-1.)
	camera.set_frustum(render_rect.size.y*near_plane/pixels,shift*near_plane/pixels,near_plane,4200.)
	clear_surfaces()
	place_spheres()
	guides.present(self)
	draw_paths()
	context_paths.present(self)
	place_ships()
	if model.live and not model.plot.rotating and model.review.event_frame.is_empty():
		place_points()
	if port:
		own.visible = false
		labels.clear()
	viewport.render_target_update_mode = SubViewport.UPDATE_ONCE


func place_points() -> void:
	var f = model.feed
	var lagrange = f.lagrange
	var ids: Array = lagrange.visible_ids().duplicate()
	for key in [look_at_id,model.reference,model.selected]:
		if lagrange.points.has(key) and not ids.has(key):
			ids.append(key)
	for id in ids:
		var point: Dictionary = lagrange.points[id]
		var p: Vector3 = f.display_relative(id,origin_id)
		var review = model.review
		if is_finite(review.time()):
			var tracks: Dictionary = review.tracks_for(f,review.branch,model.reference)
			tracks = Sampling.with_point(tracks,id,lagrange.points)
			var scale: float = f.scale if review.branch=="base" else 1.
			var state := Sampling.relative(tracks,id,model.reference,review.time(),review.side,scale,f.inertial_shift)
			if state.is_empty():
				continue
			p = Sampling.translated(state,[],1.,reference_shift)
		if not p.is_finite():
			continue
		var at := anchor(p)
		if not Rect2(Vector2.ZERO,size).has_point(at):
			continue
		var priority: bool = id in [look_at_id,model.reference,model.selected]
		if not priority and f.display_relative(point.a,point.b).length()*size.y/span<78.:
			continue
		var secondary := anchor(worlds[point.b].p)
		var crowded: bool = point.n<=2 and at.distance_to(secondary)<35.
		labels[id] = {"pos":at,"name":point.name,"radius":0.,"ship":false,"lagrange":point.n,"crowded":crowded}
