extends Control
## Angular directions live at infinity in the chart camera. Nearby bodies are
## picked at their visible centres, but point from the ship, not the camera.
const WHITE := Color("#f2f6fa")
const MUTED := Color("#b6c6d3")
const AMBER := Color("#ff995b")
const ICE := Color("#8ad6ff")
const SNAP_RADIUS := 19.
const ANGLE := PI/180.
const XYZ := ["+X","+Y","+Z","−X","−Y","−Z"]
const RTN := ["径向外","顺轨","法向","径向内","逆轨","负法向"]
signal aimed(direction: Vector3)
var field
var chart
var model
var cursor := Vector2.INF
var alt := false
var continuous := false
var snapped := {}
var grid_lines := []
var readout := Label.new()
var roll = preload("res://flight/roll_ring.gd").new()


func setup(owner_field) -> void:
	field = owner_field
	model = field.model
	chart = field.near
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_and_offsets_preset(PRESET_FULL_RECT)
	readout.mouse_filter = Control.MOUSE_FILTER_IGNORE
	readout.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	readout.add_theme_font_size_override("font_size",13)
	readout.add_theme_color_override("font_color",WHITE)
	readout.clip_text = true
	add_child(readout)
	for lon in range(-180,180,10):
		add_grid_line(lon,true)
	for lat in range(-80,90,10):
		add_grid_line(lat,false)
	hide()


func add_grid_line(degrees: int, longitude: bool) -> void:
	var limit := 90 if longitude else 180
	var points := PackedVector3Array()
	for i in range(-limit,limit+1,2):
		var a := (degrees if longitude else i)*ANGLE
		var e := (i if longitude else degrees)*ANGLE
		points.append(Vector3(sin(a)*cos(e),cos(a)*cos(e),sin(e)))
	grid_lines.append([degrees,longitude,points])


func sky_point(direction: Vector3) -> Vector2:
	return chart.screen_point(direction)


func sky_ray(pixel: Vector2) -> Vector3:
	var uv: Vector2 = (pixel-chart.size*.5)/chart.pixels
	return chart.view*Vector3(uv.x,-uv.y,-1.).normalized()


func reviewing() -> bool:
	return model.live and (is_finite(model.review.time()) or not model.review.event_frame.is_empty() or not model.feed.replay.is_empty())


func can_aim() -> bool:
	return model.can_aim()


func names() -> Array:
	if model.port_view or model.inertial or model.node_frame().determinant()<.5:
		return XYZ
	return RTN


func alignment() -> Vector3:
	if not model.live:
		return -model.port_frame.z if model.docking else Vector3.ZERO
	var frame: Dictionary = model.feed.frame
	var pair: Dictionary = frame.get("proximity",{})
	if not pair.get("compatible",false) or pair.get("locked",false) or model.pilot=="" or model.partner=="":
		return Vector3.ZERO
	if frame.get("pilot","")!=model.pilot or frame.get("target","")!=model.partner:
		return Vector3.ZERO
	var axis: Array = pair.get("align_direction",[])
	return Vector3(axis[0],axis[1],axis[2]).normalized() if axis.size()==3 else Vector3.ZERO


func body_direction(id: String) -> Vector3:
	if model.live:
		return model.feed.display_relative(id,model.subject()).normalized()
	return model.practice_direction(id)


func snap_at(pixel: Vector2) -> Dictionary:
	if not model.sky_open or not can_aim() or not Rect2(Vector2.ZERO,size).has_point(pixel):
		return {}
	var best := SNAP_RADIUS*SNAP_RADIUS
	var result := {}
	var axis := alignment()
	var p := sky_point(axis)
	var rect := Rect2(Vector2.ZERO,size)
	if rect.has_point(p) and p.distance_squared_to(pixel)<=best:
		best = p.distance_squared_to(pixel)
		result = {"kind":"align","id":model.partner,"name":"接口配平","direction":axis,"point":p}
	var skip: String = model.subject() if model.live else "@own"
	var nearest := ""
	var center := Vector2.ZERO
	for id in chart.labels:
		if id==skip:
			continue
		var at: Vector2 = chart.labels[id].pos
		var d := at.distance_squared_to(pixel)
		if d<best and rect.has_point(at):
			best = d
			center = at
			nearest = id
	# Very large disks may have a visible centre but no normal map label.
	for id in chart.worlds:
		if id==skip or chart.labels.has(id):
			continue
		var pos: Vector3 = chart.camera_position(chart.worlds[id].p)
		var at: Vector2 = chart.screen_point(pos)
		var d := at.distance_squared_to(pixel)
		if d<best and rect.has_point(at) and chart.visible_point(pos,id):
			best = d
			center = at
			nearest = id
	if nearest!="":
		var dir := body_direction(nearest)
		if dir.is_finite() and not dir.is_zero_approx():
			var title: String = chart.labels[nearest].name if chart.labels.has(nearest) else chart.worlds[nearest].label
			result = {"kind":"body","id":nearest,"name":title,"direction":dir,"point":center}
	var axes: Basis = model.axes()
	for i in 6:
		var dir := axes[i%3]*(1. if i<3 else -1.)
		var at := sky_point(dir)
		var d := at.distance_squared_to(pixel)
		if d<best and rect.has_point(at):
			best = d
			result = {"kind":"axis","id":str(i),"name":names()[i],"direction":dir,"point":at}
	return result


func preview(pixel: Vector2, held: bool, shift := false) -> void:
	cursor = pixel
	var over: bool = not held and roll.hit(pixel)
	if over!=roll.hovered:
		roll.hovered = over
		queue_redraw()
	if not held and not alt:
		return
	continuous = held and shift
	if alt!=held:
		alt = held
		readout.add_theme_color_override("font_color",ICE if alt else WHITE)
	refresh()


func refresh() -> void:
	snapped = snap_at(cursor) if alt else {}
	queue_redraw()


func clear_pointer() -> void:
	preview(Vector2.INF,false)


func point(pixel: Vector2, held: bool, shift := false) -> void:
	if not model.sky_open or not Rect2(Vector2.ZERO,size).has_point(pixel) or not can_aim():
		return
	var snap := snap_at(pixel) if held else {}
	if held and snap.is_empty():
		return
	var dir: Vector3 = snap.direction if held else sky_ray(pixel)
	var tracking := {}
	if held and shift:
		if snap.kind=="body" and model.live and not model.feed.slots.has(snap.id):
			model.notice.emit("虚拟点仅支持 Alt 单次定向")
			return
		tracking = {"kind":snap.kind,"id":snap.id}
		if snap.kind=="axis":
			tracking.kind = "xyz" if names()==XYZ else "rtn"
		if not model.live:
			tracking.name = snap.name
			tracking.earth = model.previous_ref=="earth"
	model.command_direction(dir,snap.get("kind","")=="align",tracking)
	aimed.emit(dir)
	queue_redraw()


func tracking_name() -> String:
	if not model.live:
		return model.practice_tracking.get("name","")
	var target: Dictionary = model.attitude(model.pilot).get("tracking",{})
	match target.get("kind"):
		"body": return model.label(target.id)
		"align": return "接口配平 · "+str(target.id)
		"rtn": return RTN[int(target.id)]
		"xyz": return XYZ[int(target.id)]
	return ""


func text_at(p: Vector2, value: String, col := MUTED, px := 13) -> void:
	var font := get_theme_default_font()
	draw_string_outline(font,p,value,HORIZONTAL_ALIGNMENT_LEFT,-1,px,4,Color("#070b10"))
	draw_string(font,p,value,HORIZONTAL_ALIGNMENT_LEFT,-1,px,col)


func draw_grid(frame: Basis) -> void:
	var transform: Basis = chart.view.transposed()*frame
	var focal: float = chart.pixels
	var mid := size*.5
	var reach: Vector2 = (mid-chart.render_rect.position).max(chart.render_rect.end-mid)
	var min_depth := focal/sqrt(focal*focal+reach.length_squared())-.06
	# Leave space for the heading strip, compass, scale and aft view.
	var bounds := Rect2(Vector2(14.,120.),size-Vector2(72.,173.))
	for line in grid_lines:
		var angle: int = line[0]
		var major := angle%30==0
		var lon: bool = line[1]
		var ink := Color(WHITE,.26 if angle==0 else .165 if major else .083)
		var path := PackedVector2Array()
		var label_at := Vector2.INF
		for dir in line[2]:
			var v: Vector3 = transform*dir
			if -v.z<min_depth:
				if path.size()>1:
					draw_polyline(path,ink,1.,true)
				path.clear()
				continue
			var q := mid+Vector2(v.x,-v.y)*(focal/-v.z)
			path.append(q)
			if label_at.is_finite() or angle%20!=0 or not bounds.has_point(q):
				continue
			if q.x<213. and q.y>size.y-96.:
				continue
			if q.x>size.x-236. and (q.y<390. or (field.miniature.visible and q.y>size.y-186.)):
				continue
			if (lon and q.y>size.y*.74) or (not lon and q.x<size.x*.19):
				label_at = q
		if path.size()>1:
			draw_polyline(path,ink,1.,true)
		if label_at.is_finite():
			text_at(label_at+Vector2(6,-4),("%+d°"%angle) if angle else "0°",Color(MUTED,.8),11)


func pointer_marker(p: Vector2, ink: Color) -> void:
	for i in 4:
		var d := Vector2.RIGHT.rotated(i*PI*.5)
		draw_line(p+d*12.,p+d*22.,ink,1.6,true)
		draw_arc(p,15.,i*PI*.5+.25,(i+1)*PI*.5-.25,12,ink,1.4,true)


func edge_hint(dir: Vector3, title: String, ink: Color) -> void:
	var v: Vector3 = chart.view.transposed()*dir
	var delta := Vector2(v.x,-v.y).normalized()
	if delta.is_zero_approx():
		delta = Vector2.DOWN
	var mid := size*.5
	var half := mid-Vector2(64,80)
	var scale := minf(half.x/maxf(.001,absf(delta.x)),half.y/maxf(.001,absf(delta.y)))
	var p := mid+delta*scale
	if p.x>size.x-160. and (p.y<390. or p.y>size.y-182.):
		p.x = size.x-188.
	for sign_x in [-1.,1.]:
		draw_line(p,p-delta*10.+delta.orthogonal()*6.*sign_x,ink,1.6,true)
	text_at(p-delta*25.+Vector2(-12,4),title,ink,12)


func draw_pose(target: Basis, frame: Basis) -> void:
	if model.live and not model.attitude(model.subject()).has("q"):
		return
	var body: Basis = model.body()
	var goal: Vector3 = model.pending_direction if model.live and model.pending_point!="" else -target.z
	var nose := sky_point(-body.z)
	var dest := sky_point(goal)
	var area := Rect2(Vector2.ZERO,size).grow(-16.)
	var dial: bool = roll.center.is_finite()
	if area.has_point(nose):
		draw_arc(nose,12.,0,TAU,5,WHITE,1.8,true)
		var up := sky_point(-body.z+body.y*.02)
		if up.is_finite():
			draw_line(nose,nose+nose.direction_to(up)*30.,WHITE,1.6,true)
	elif not dial or (-body.z).angle_to(goal)>.03:
		edge_hint(-body.z,"舰首",WHITE)
	var gap := rad_to_deg(goal.angle_to(-body.z))
	if area.has_point(dest):
		for sign_x in [-1.,1.]:
			var p := dest+Vector2(17.*sign_x,0)
			draw_line(p-Vector2(0,12),p+Vector2(0,12),AMBER,1.8,true)
			for j in [-1,1]:
				draw_line(p+Vector2(0,12*j),p+Vector2(-6*sign_x,12*j),AMBER,1.8,true)
		if gap>.01 and area.has_point(nose):
			draw_dashed_line(nose,dest,AMBER,1.,5.)
	elif gap>2. and not dial:
		edge_hint(goal,"目标",AMBER)
	if dial:
		roll.draw(self,body,target,dest)
		var actual: float = model.Geo.angles(frame,body).z
		var desired := wrapf(model.Geo.angles(frame,target).z+rad_to_deg(roll.delta),-180.,180.)
		readout.text += "   滚转 %+.1f°"%actual
		if absf(wrapf(desired-actual,-180.,180.))>=.05:
			readout.text += " → %+.1f°"%desired
	if gap>.01:
		readout.text += "   /   Δ %.2f°"%gap


func _draw() -> void:
	if not model or not chart.visible or size.x<1. or size.y<1.:
		roll.clear()
		readout.hide()
		return
	var frame: Basis = model.axes()
	var axis_names := names()
	var caption := "天球   /   "+("接口" if model.port_view else "XYZ" if axis_names[0]=="+X" else "RTN")
	var help := "点空白定向   拖环滚转   Alt 吸附   Shift+Alt 跟随"
	if reviewing():
		help = "回看中  ·  仅观察"
	elif not can_aim():
		help = "接管航天器后可定向" if model.local() else "仅观察"
	elif not roll.drag.is_empty():
		help = "松开确认   Shift 微调   Esc 取消"
	elif alt:
		help = "Shift+Alt  持续对准" if continuous else "Alt  单次对准"
		help += "   ·   "+("移近目标或轴向" if snapped.is_empty() else "已吸附  "+str(snapped.name))
	else:
		var tracking := tracking_name()
		if not tracking.is_empty():
			help = "持续对准  "+tracking.left(18)+"   ·   拖环滚转"
	readout.text = caption+"     "+help
	readout.position = Vector2(16,68 if model.live else 14)
	readout.show()
	var target: Basis = model.basis_for(model.subject(),"goal") if model.live else model.body()
	if not alt and roll.available(model):
		roll.layout(self,target)
	else:
		roll.clear()
	var ring: Rect2 = roll.bounds()
	if model.grid:
		draw_grid(frame)
	for i in 6:
		var dir := frame[i%3]*(1. if i<3 else -1.)
		var at := sky_point(dir)
		if Rect2(Vector2.ZERO,size).has_point(at):
			draw_arc(at,7,0,TAU,28,WHITE,1.25,true)
			draw_circle(at,2,WHITE)
			var pos := at+Vector2(11,-9)
			if ring.has_point(at):
				pos = roll.center+Vector2(60,-7)
			text_at(pos,axis_names[i],WHITE)
	if not reviewing():
		var port := sky_point(alignment())
		if Rect2(Vector2.ZERO,size).has_point(port):
			draw_arc(port,23,0,TAU,42,ICE,1.4,true)
			text_at(roll.center+Vector2(60,15) if ring.has_point(port) else port+Vector2(28,6),"接口配平",ICE)
		draw_pose(target,frame)
	var width := readout.get_theme_font("font").get_string_size(readout.text,HORIZONTAL_ALIGNMENT_LEFT,-1,13).x
	readout.size = Vector2(minf(width+18.,size.x-188.),30.)
	if not reviewing() and not snapped.is_empty():
		var p: Vector2 = snapped.point
		pointer_marker(p,ICE)
		var label_pos := Vector2(clampf(p.x+22.,12.,size.x-150.),clampf(p.y-28.,24.,size.y-28.))
		text_at(label_pos,"+  "+str(snapped.name).left(16),ICE,14)
		if cursor.distance_to(p)>6.:
			draw_line(cursor,p,Color(ICE,.7),1.,true)
