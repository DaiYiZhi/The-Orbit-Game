extends Node3D
## Visual context only. Each bound osculating orbit is one affine instance
## of a shared unit circle. FT2 alone owns future samples and time picking.

enum Display { ALL, FOCUS, OFF }
var display := Display.OFF
var visible_count := 0
var session := ""
var batches := {}
var members := {}
var circle := ArrayMesh.new()


func _ready() -> void:
	var vertices := PackedVector3Array()
	for i in 160:
		var angle := TAU*i/160.
		vertices.append(Vector3(cos(angle),sin(angle),0.))
		angle = TAU*(i+1)/160.
		vertices.append(Vector3(cos(angle),sin(angle),0.))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	circle.add_surface_from_arrays(Mesh.PRIMITIVE_LINES,arrays)
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.vertex_color_use_as_albedo = true
	material.no_depth_test = false
	circle.surface_set_material(0,material)


func reset(model) -> void:
	for batch in batches.values():
		batch.node.queue_free()
	batches.clear()
	members.clear()
	session = model.instance
	for id in model.ship_ids:
		var parent: String = model.primary(id)
		if parent!="" and not model.is_ship(parent):
			if not members.has(parent):
				members[parent] = []
			members[parent].append(id)


func make_batch(parent: String) -> Dictionary:
	var node := MultiMeshInstance3D.new()
	var mesh := MultiMesh.new()
	mesh.transform_format = MultiMesh.TRANSFORM_3D
	mesh.use_colors = true
	mesh.mesh = circle
	mesh.instance_count = members[parent].size()
	mesh.visible_instance_count = 0
	node.multimesh = mesh
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(node)
	var batch := {"node":node,"stamp":[],"time":-INF}
	batches[parent] = batch
	return batch


static func ellipse(r: Vector3, v: Vector3, gm: float, radius: float) -> Transform3D:
	var h := r.cross(v)
	if r.is_zero_approx() or h.is_zero_approx() or gm<=0. or radius<=0.:
		return Transform3D(Basis(Vector3.ZERO,Vector3.ZERO,Vector3.ZERO),Vector3.ZERO)
	var eccentricity := v.cross(h)/gm-r.normalized()
	var e := eccentricity.length()
	var inv_a := 2./r.length()-v.length_squared()/gm
	if e>=1. or inv_a<=0. or not is_finite(e):
		return Transform3D(Basis(Vector3.ZERO,Vector3.ZERO,Vector3.ZERO),Vector3.ZERO)
	var a := 1./(inv_a*radius)
	var x := eccentricity/e if e>1e-6 else r.normalized()
	var z := h.normalized()
	var y := z.cross(x)*sqrt(1.-e*e)
	return Transform3D(Basis(a*x,a*y,z),-a*eccentricity)


func update_batch(batch: Dictionary, model, parent: String, radius: float, gm: float, stamp: Array) -> void:
	var feed = model.feed
	if batch.stamp==stamp and feed.display_clock>=batch.time and feed.display_clock-batch.time<1.:
		return
	batch.time = feed.display_clock
	batch.stamp = stamp
	var mesh: MultiMesh = batch.node.multimesh
	var ids: Array = members[parent]
	var faint := Color("#d9e0e7",clampf(1.6/sqrt(float(ids.size())),.032,.25))
	var index := 0
	for id in ids:
		if model.review.hidden.has(id):
			continue
		var focus: bool = id==model.selected or id==model.pilot or id==model.partner or model.review.watched.has(id)
		if not focus and display==Display.FOCUS:
			continue
		# The stream subtracts the primary in FP64 before forming either vector.
		var basis := ellipse(feed.display_relative(id,parent),feed.display_relative(id,parent,true),gm,radius)
		if basis.basis.x.is_zero_approx() or not basis.is_finite():
			continue
		var color := faint
		if id==model.pilot:
			color = Color("#ff995d",.96)
		elif id==model.selected:
			color = Color("#fff3bf",.98)
		elif focus:
			color = Color("#8ad8ed",.67)
		mesh.set_instance_transform(index,basis)
		mesh.set_instance_color(index,color)
		index += 1
	mesh.visible_instance_count = index


func present(chart) -> void:
	var model = chart.model
	var feed = model.feed
	visible_count = 0
	visible = display!=Display.OFF and model.local() and not chart.close_pair() and not model.plot.rotating and feed.metric
	if not visible:
		return
	if session!=model.instance:
		reset(model)
	var stamp := [display,model.pilot,model.partner,model.selected,model.review.line_revision,
		feed.frame.get("origin_revision"),feed.frame.get("motion_revision")]
	for parent in members:
		var item: Dictionary = chart.worlds[parent]
		var r: float = item.r
		var at: Vector3 = chart.camera_position(item.p)
		# Avoid both subpixel distant orbits and planet-sized local coordinates
		# in a close-up. A camera turn only changes this shared transform.
		if chart.span<.08*r or chart.span>120.*r or at.length()>1600.:
			if batches.has(parent):
				batches[parent].node.hide()
			continue
		var gm: float = feed.info.get("G",0.)*feed.bodies[parent].m*pow(feed.scale,3)
		var batch: Dictionary = batches[parent] if batches.has(parent) else make_batch(parent)
		update_batch(batch,model,parent,r,gm,stamp)
		batch.node.transform = Transform3D(Basis.IDENTITY.scaled(Vector3.ONE*r*chart.unit_scale),at)
		batch.node.show()
		visible_count += batch.node.multimesh.visible_instance_count
