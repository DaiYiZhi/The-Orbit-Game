extends RefCounted
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## The dial lives in the target's tangent plane. Positive roll is clockwise
## looking forward from the stern, even when the target is off screen.
const RADIUS := 44.
const BAND := 9.
const INK := Color("#070b10")
const AMBER := Color("#ffad68")
const WHITE := Color("#f2f6fa")
var center := Vector2.INF
var heading := Vector2.ZERO
var hovered := false
var drag := {}
var delta := 0.


func available(model) -> bool:
	if not model.sky_open or not model.can_aim() or model.steering.busy():
		return false
	var pose: Dictionary = model.attitude(model.pilot)
	var kind = model.feed.bodies[model.pilot].get("tags",{}).get("ship_type")
	var spec: Dictionary = model.feed.info.get("ship_types",{}).get(kind,{})
	return pose.has("goal") and not pose.get("automatic",false) and not pose.get("locked_to") and spec.get("turn_deg_s",1.)


func hit(p: Vector2) -> bool:
	return center.is_finite() and absf(p.distance_to(center)-RADIUS)<=BAND


func bounds() -> Rect2:
	if not center.is_finite():
		return Rect2()
	return Rect2(center,Vector2.ZERO).grow(RADIUS+BAND+3.)


func begin(model, p: Vector2) -> bool:
	if not hit(p) or not available(model):
		return false
	drag = {"id":model.pilot,"session":model.instance,"sequence":model.point_sequence,
			"start":p,"last":p-center}
	delta = 0.
	return true


func move_to(p: Vector2, fine: bool) -> void:
	if drag.is_empty():
		return
	var ray := p-center
	if ray.length()<10.:
		drag.last = Vector2.ZERO
		return
	if drag.last!=Vector2.ZERO:
		delta = wrapf(delta+drag.last.angle_to(ray)*(.1 if fine else 1.),-PI,PI)
	drag.last = ray


func finish(model, p: Vector2, fine: bool) -> bool:
	if drag.is_empty():
		return false
	move_to(p,fine)
	var apply: bool = (available(model) and model.pilot==drag.id and model.instance==drag.session
			and model.point_sequence==drag.sequence and p.distance_to(drag.start)>2. and not drag.last.is_zero_approx())
	var degrees := snappedf(rad_to_deg(delta),.1)
	clear()
	if not apply or degrees==0.:
		return false
	model.command_roll(degrees)
	return true


func clear() -> void:
	drag = {}
	center = Vector2.INF
	delta = 0.
	hovered = false


func layout(sky, goal: Basis) -> void:
	var dest: Vector2 = sky.sky_point(-goal.z)
	var local: Vector3 = sky.chart.view.transposed()*-goal.z
	heading = Vector2(local.x,-local.y).normalized()
	if heading.is_zero_approx():
		heading = Vector2.DOWN
	# Keep a fixed pivot throughout a drag, including while tracking.
	if not drag.is_empty():
		return
	var size: Vector2 = sky.size
	var margin := RADIUS+BAND+5.
	var mid := size*.5
	var half := mid-Vector2.ONE*margin
	center = dest
	if not dest.is_finite() or not Rect2(Vector2.ZERO,size).has_point(dest):
		var scale := minf(half.x/maxf(.001,absf(heading.x)),half.y/maxf(.001,absf(heading.y)))
		center = mid+heading*scale
	center = center.clamp(Vector2.ONE*margin,size-Vector2.ONE*margin)
	if center.x>size.x-220. and (center.y<430. or (sky.field.miniature.visible and center.y>size.y-244.)):
		center.x = size.x-246.
	if center.x<sky.readout.position.x+minf(620.,size.x-188.)+margin:
		center.y = maxf(center.y,sky.readout.position.y+32.+margin)
	hovered = hit(sky.cursor)


func draw(sky, body: Basis, goal: Basis, dest: Vector2) -> void:
	var local: Basis = sky.chart.view.transposed()*goal
	var active := not drag.is_empty()
	var lit := hovered or active
	if not dest.is_finite() or not Rect2(Vector2.ZERO,sky.size).has_point(dest):
		for side in [-1.,1.]:
			sky.draw_line(center+heading*7.,center-heading*5.+heading.orthogonal()*side*7.,AMBER,2.,true)
		sky.text_at(center+Vector2(-12,24),Catalog.t("目标"),AMBER,12)
	elif center.distance_to(dest)>1.:
		sky.draw_dashed_line(center,dest,Color(AMBER,.75),1.,4.)
	# Transport both dorsal vectors to the same plane so their separation
	# measures pure roll, independent of the outstanding change in heading.
	var up: Vector3 = Quaternion(local.z.normalized(),Vector3.BACK)*local.y
	var arm := Vector2(up.x,-up.y).normalized()
	var dorsal: Vector3 = Quaternion(body.z.normalized(),goal.z.normalized())*body.y
	var actual := arm.rotated(goal.y.signed_angle_to(dorsal,-goal.z))
	var tip := arm.rotated(delta)
	sky.draw_arc(center,RADIUS,0.,TAU,96,Color(INK,.7),4.,true)
	sky.draw_arc(center,RADIUS,0.,TAU,96,Color(AMBER,1. if lit else .65),1.6 if lit else 1.,true)
	var ticks := 24 if lit else 12
	for i in ticks:
		var n := Vector2.UP.rotated(TAU*i/ticks)
		var length := 6. if (4*i)%ticks==0 else 3.
		sky.draw_line(center+n*(RADIUS-length),center+n*RADIUS,Color(AMBER,.8),1.3,true)
	if active:
		sky.draw_arc(center,RADIUS,arm.angle(),arm.angle()+delta,64,AMBER,3.,true)
		sky.draw_circle(center+arm*RADIUS,3.,AMBER,false,1.5,true)
	sky.draw_line(center+actual*(RADIUS-14.),center+actual*(RADIUS-6.),WHITE,2.5,true)
	var handle := center+tip*RADIUS
	sky.draw_circle(handle,8. if lit else 6.,INK,true,-1,true)
	sky.draw_circle(handle,6. if lit else 4.5,AMBER,true,-1,true)
	if lit:
		var text := Catalog.t("滚转  %+.1f°")%rad_to_deg(delta) if active else Catalog.t("拖动调滚转")
		var pos := center+Vector2(0,69. if center.y<sky.size.y-89. else -69.)
		var tag := Rect2(pos-Vector2(55.,13.),Vector2(110.,26.))
		sky.draw_style_box(sky.readout.get_theme_stylebox("normal"),tag)
		sky.draw_string(sky.get_theme_default_font(),pos+Vector2(-55.,5.),text,HORIZONTAL_ALIGNMENT_CENTER,110.,14,AMBER)
