extends RefCounted
## Screen handles for the active impulse. The panel owns the draft, precision,
## undo and preview policy. A drag keeps its initial screen direction.
const Sampling = preload("res://flight/sampling.gd")
const Geo = preload("res://flight/geometry.gd")
const Handles = preload("res://flight/node_handles.gd")
const INK := Color("#0d171cf5")
const RADIUS := 13.
var hits := []
var field
var panel
var controls
var pilot := ""
var node_id := ""
var dragging := -1
var drag_direction := Vector2.ZERO


func current() -> bool:
	return (is_instance_valid(field) and is_instance_valid(panel) and is_instance_valid(controls)
		and panel.handles==controls and controls.is_visible_in_tree() and not field.model.port_view and field.model.review.event_frame.is_empty()
		and panel.pilot==pilot and panel.controlled_pilot()==pilot and not panel.quick
		and panel.focus_index>=0 and panel.focus_index<panel.nodes.size()
		and panel.nodes[panel.focus_index].id==node_id)


func start(pixel: Vector2) -> bool:
	if dragging>=0 or not current():
		return false
	layout(field,panel)
	for hit in hits:
		if pixel.distance_to(hit.point)<=RADIUS+3. and controls.begin_drag(hit.axis):
			dragging = hit.axis
			drag_direction = hit.direction
			field.overlay.queue_redraw()
			return true
	return false


func move_by(delta: Vector2, fine: bool) -> void:
	if dragging<0 or not current() or controls.active_axis!=dragging:
		dragging = -1
		return
	controls.drag_pixels(delta.dot(drag_direction),fine)
	field.overlay.queue_redraw()


func finish(cancel := false) -> void:
	if dragging>=0 and current() and controls.active_axis==dragging:
		controls.finish_drag(cancel)
		field.overlay.queue_redraw()
	dragging = -1


func project(camera: Basis, position: Vector3, vector: Vector3) -> Vector2:
	# Derivative of the perspective divide, including off-axis depth changes.
	var v := camera*vector
	return Vector2(v.x-position.x*v.z/position.z,-v.y+position.y*v.z/position.z)


func layout(map, planner) -> void:
	if dragging>=0:
		# A first edit invalidates the preview. Keep the original handle at
		# the cursor until release even if the next node has no valid track.
		if current() and controls.active_axis==dragging:
			return
		dragging = -1
	hits.clear()
	panel = planner
	field = map
	if not is_instance_valid(panel) or not is_instance_valid(panel.handles):
		return
	if panel.focus_index<0 or panel.focus_index>=panel.nodes.size():
		return
	controls = panel.handles
	pilot = panel.pilot
	var node: Dictionary = panel.nodes[panel.focus_index]
	node_id = node.id
	if not current() or node.get("kind")!="impulse" or not is_finite(node.start_s):
		return
	var feed = panel.feed
	var preview: bool = not panel.draft_tracks.is_empty()
	# Later impulses depend on all preceding edits. Only the first one can
	# safely use the unmodified reference forecast before a full preview.
	if panel.focus_index>0 and (not preview or not panel.node_times.has(node_id)):
		return
	var branch: String = panel.handle_branch()
	var tracks: Dictionary = map.model.review.tracks_for(feed,branch,map.model.reference)
	var scale: float = 1. if preview else feed.scale
	var time: float = panel.node_times.get(node_id,feed.clock+panel.library.delay+node.start_s)
	var ref: String = map.model.reference
	var plot = map.model.plot
	var sample := Sampling.relative(tracks,pilot,plot.anchor if plot.active() else ref,time,"left",scale,feed.inertial_shift)
	var axes := Basis.IDENTITY
	if node.direction.mode=="frame":
		var id: String = node.direction.reference_body_id
		var state := Sampling.relative(tracks,pilot,id,time,"left",scale,feed.inertial_shift)
		if state.size()!=6:
			return
		axes = Geo.rtn(Vector3(state[0],state[1],state[2]),Vector3(state[3],state[4],state[5]))
		if not axes.is_finite() or axes.determinant()<.5:
			return
	var chart = map.near
	var point: Vector3 = chart.sample_point(pilot,time,"left",branch)
	if not point.is_finite():
		return
	if plot.valid:
		axes = plot.rotation_at(map.model,time,"left")*axes
		if not axes.is_finite() or axes.determinant()<.5:
			return
	var center: Vector2 = chart.anchor(point)
	if not map.get_rect_local().has_point(center):
		return
	var camera: Basis = chart.view.transposed()
	var position: Vector3 = camera*chart.camera_position(point)
	var tangent := Vector2.RIGHT
	if plot.valid:
		var next: Vector3 = chart.sample_point(pilot,time+.05,"right",branch)
		if next.is_finite() and next.distance_squared_to(point)>.000001:
			var projected := project(camera,position,next-point)
			if projected.length()>.0001:
				tangent = projected.normalized()
	elif sample.size()==6:
		var speed := project(camera,position,Vector3(sample[3],sample[4],sample[5]))
		if speed.length()>.0001:
			tangent = speed.normalized()
	hits.append({"point":center,"axis":3,"direction":tangent})
	for axis in 3:
		var v := project(camera,position,axes[axis])
		var axial := v.length()<.025
		# A face-on axis has no screen direction. Offset its dashed handle
		# halfway between the two remaining axes instead of losing a control.
		if axial:
			v = project(camera,position,axes[(axis+1)%3]).rotated(PI*.25)
		var direction := v.normalized()
		var extent := 60.
		# Nearly edge-on axes can project to the same line. Stagger their
		# endpoints instead of changing the direction of the applied impulse.
		for previous in hits:
			if previous.point.distance_to(center+direction*extent)<33.:
				extent += 34.
		for side in [-1.,1.]:
			hits.append({"point":center+direction*extent*side,"axis":axis,"direction":direction,"side":side,"axial":axial})


func paint(map, planner) -> void:
	layout(map,planner)
	if hits.is_empty():
		return
	var canvas: Control = map.overlay
	var center: Vector2 = hits[0].point
	var font := canvas.get_theme_default_font()
	for hit in hits:
		if hit.axis==3:
			continue
		var color: Color = Handles.COLORS[hit.axis]
		if hit.axial:
			canvas.draw_dashed_line(center,hit.point,color,1.5,5.)
		else:
			canvas.draw_line(center,hit.point,color,1.6,true)
	for hit in hits:
		var p: Vector2 = hit.point
		var color: Color = Handles.COLORS[hit.axis]
		canvas.draw_circle(p,RADIUS,INK,true,-1.,true)
		canvas.draw_arc(p,RADIUS,0.,TAU,32,color,3. if hit.axis==controls.active_axis else 1.6,true)
		if hit.axis==3:
			canvas.draw_line(p,p+Vector2(0,-7),color,2.,true)
			canvas.draw_line(p,p+Vector2(5,3),color,2.,true)
		else:
			var text: String = ("+" if hit.side>0. else "−")+controls.labels[hit.axis]
			canvas.draw_string(font,p+Vector2(-13,4.5),text,HORIZONTAL_ALIGNMENT_CENTER,26.,13,color)
	if dragging>=0:
		var amount: float = controls.value(dragging)
		var label: String = "%s   %s  %+.4f %s"%[node_id,controls.labels[dragging],amount,"s" if dragging==3 else "m/s"]
		var magnitude: float = planner.nodes[planner.focus_index].delta_v_m_s
		label += "    Δv  %.3f m/s"%magnitude
		var at := Vector2(clampf(center.x-152.,4.,map.size.x-308.),center.y-96. if center.y>120. else center.y+112.)
		canvas.draw_string_outline(font,at,label,HORIZONTAL_ALIGNMENT_CENTER,304.,14,4,INK)
		canvas.draw_string(font,at,label,HORIZONTAL_ALIGNMENT_CENTER,304.,14,Handles.COLORS[dragging])
