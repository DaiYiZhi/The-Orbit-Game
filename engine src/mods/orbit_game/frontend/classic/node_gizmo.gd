extends RefCounted
## Screen-space projection and hit testing for the active impulse. Keep a
## stable drag direction even if the camera or the node moves underneath it.
const INK := Color("#0d171cf5")
const RADIUS := 13.
var hits := []
var direction := Vector2.ZERO


func start(map, controls, pixel: Vector2, reset: bool) -> bool:
	layout(map,controls)
	for hit in hits:
		if pixel.distance_to(hit.point)<=RADIUS+3. and controls.begin_drag(hit.axis):
			direction = hit.direction
			if reset:
				controls.set_value(0.)
				controls.finish_drag()
			return true
	return false


func project(camera: Basis, position: Vector3, vector: Vector3) -> Vector2:
	# Derivative of the perspective divide, including off-axis depth changes.
	var v := camera*vector
	return Vector2(v.x-position.x*v.z/position.z,-v.y+position.y*v.z/position.z)


func layout(map, controls) -> void:
	hits.clear()
	if not controls.available() or map.model.port_view or map.sky.visible or not map.model.review.event_frame.is_empty():
		return
	var sketch = controls.sketch
	var chart = map.near
	var point: Vector3 = sketch.center(chart)
	if not point.is_finite():
		return
	var center: Vector2 = chart.anchor(point)
	if not map.get_rect_local().has_point(center):
		return
	var rotation: Basis = sketch.rotation(map.model,sketch.state.time)
	var axes: Basis = rotation*controls.axes()
	if not axes.is_finite() or axes.determinant()<.5:
		return
	var camera: Basis = chart.view.transposed()
	var position: Vector3 = camera*chart.camera_position(point)
	var speed := project(camera,position,rotation*sketch.state.course)
	var tangent := speed.normalized() if speed.length()>.0001 else Vector2.RIGHT
	hits.append({"point":center,"axis":3,"direction":tangent})
	for axis in 3:
		var v := project(camera,position,axes[axis])
		var axial := v.length()<.18 or absf((camera*axes[axis]).z)>.975
		# A face-on axis has no screen direction. Offset its dashed handle
		# halfway between the two remaining axes instead of losing a control.
		if axial:
			v = project(camera,position,axes[(axis+1)%3]).rotated(PI*.25)
		var heading := v.normalized()
		var extent := 60.
		# Nearly edge-on axes can project to the same line. Stagger their
		# endpoints instead of changing the direction of the applied impulse.
		for previous in hits:
			if previous.point.distance_to(center+heading*extent)<33.:
				extent += 34.
		for side in [-1.,1.]:
			hits.append({"point":center+heading*extent*side,"axis":axis,"direction":heading,"side":side,"axial":axial})


func paint(map, controls) -> void:
	layout(map,controls)
	if hits.is_empty():
		return
	var canvas: Control = map.node_layer
	var center: Vector2 = hits[0].point
	var font := canvas.get_theme_default_font()
	for hit in hits:
		if hit.axis==3:
			continue
		var color: Color = controls.COLORS[hit.axis]
		if hit.axial:
			canvas.draw_dashed_line(center,hit.point,color,1.5,5.)
		else:
			canvas.draw_line(center,hit.point,color,1.6,true)
	for hit in hits:
		var p: Vector2 = hit.point
		var color: Color = controls.COLORS[hit.axis]
		canvas.draw_circle(p,RADIUS,INK,true,-1.,true)
		canvas.draw_arc(p,RADIUS,0.,TAU,32,color,3. if hit.axis==controls.active_axis else 1.6,true)
		if hit.axis==3:
			canvas.draw_line(p,p+Vector2(0,-7),color,2.,true)
			canvas.draw_line(p,p+Vector2(5,3),color,2.,true)
		else:
			var text: String = ("+" if hit.side>0. else "−")+controls.labels[hit.axis]
			canvas.draw_string(font,p+Vector2(-13,4.5),text,HORIZONTAL_ALIGNMENT_CENTER,26.,13,color)
	if controls.active_axis>=0:
		var axis: int = controls.active_axis
		var label: String = "%s  %+.4f %s    Δv %.3f m/s"%[controls.labels[axis],controls.value(axis),
			"s" if axis==3 else "m/s",controls.magnitude()]
		var right: float = map.size.x-4.
		var nav: Control = controls.game.ui.nav
		if nav.is_visible_in_tree():
			right = minf(right,nav.position.x-6.)
		var at := Vector2(clampf(center.x-140.,4.,maxf(4.,right-280.)),center.y-104. if center.y>127. else center.y+118.)
		canvas.draw_string_outline(font,at,label,HORIZONTAL_ALIGNMENT_CENTER,280.,14,4,INK)
		canvas.draw_string(font,at,label,HORIZONTAL_ALIGNMENT_CENTER,280.,14,controls.COLORS[axis])
