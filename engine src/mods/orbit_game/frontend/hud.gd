extends Control
## Flight-only display. All live readouts use the latest committed server data.
const Ui = preload("res://styles/widgets.gd")
var game
var api
var view
var font: Font
var placed: Array[Rect2] = []
var area := Rect2()
var differences := PackedFloat64Array()
var largest := 0.


func setup(root) -> void:
	game = root
	api = game.api
	view = api.viewport_3d
	font = Ui.typeface()
	view.rendered.connect(queue_redraw)


func _text(p: Vector2, text: String, color := Ui.INK, pixels := 14, width := -1.) -> void:
	draw_string_outline(font,p,text,HORIZONTAL_ALIGNMENT_LEFT,width,pixels,3,Color("#050d18ba"))
	draw_string(font,p,text,HORIZONTAL_ALIGNMENT_LEFT,width,pixels,color)


func _width(text: String, pixels := 14) -> float:
	return font.get_string_size(text,HORIZONTAL_ALIGNMENT_LEFT,-1.,pixels).x


func _draw() -> void:
	if not is_instance_valid(game) or game.level.is_empty():
		return
	area = view.container.get_rect()
	if area.size.x < 160.:
		return
	var size_x := area.size.x
	var size_y := area.size.y
	placed.clear()
	if not api.selected.is_empty():
		_marker(api.selected,0)
	if game.pilot != api.selected and not game.pilot.is_empty():
		_marker(game.pilot,1)
	if not view.hovered.is_empty() and view.hovered != api.selected and view.hovered != game.pilot:
		_marker(view.hovered,2)
	if api.bodies.size() <= 250:
		for b in api.bodies:
			if placed.size() >= 8:
				break
			if b.body_id not in [api.selected,game.pilot,view.hovered] and b.tags.get("dynamic",false):
				_marker(b.body_id,3)
	var dot := Vector2(36,37)
	draw_circle(dot,6.,Ui.CYAN,true,-1.,true)
	draw_arc(dot,12.,-.4,4.95,60,Ui.CYAN,1.5,true)
	_text(Vector2(61,43),str(game.level.title),Ui.INK,20,size_x*.57)
	_text(Vector2(28,72),"%s    /    %d 个物体"%[str(game.level.get("epoch","")),api.bodies.size()],Ui.MUTED,13)
	var clock := "T + %.2f s"%float(api.time_s)
	_text(Vector2(size_x-26.-_width(clock,19),43),clock,Ui.INK,19)
	var mode := "已暂停" if api.paused else "运行中    ×1"
	_text(Vector2(size_x-26.-_width(mode),71),mode,Ui.AMBER if api.paused else Ui.CYAN)
	if game.dock.visible and not game.dock.data.is_empty():
		_draw_connection(size_x,size_y)
	if game.preview_mode=="journey" and not game.preview.get("encounters",[]).is_empty():
		_draw_stations(size_x,size_y)
	if not game.tracks.is_empty():
		draw_line(Vector2(30.,106.),Vector2(52.,106.),Ui.CYAN,2.,true)
		_text(Vector2(64.,111.),"当前轨迹",Ui.CYAN,13)
		if not game.preview.is_empty():
			draw_line(Vector2(147.,106.),Vector2(169.,106.),Ui.AMBER,2.,true)
			_text(Vector2(180.,111.),"机动草稿",Ui.AMBER,13)
			if game.preview_mode == "fit":
				draw_line(Vector2(262.,106.),Vector2(284.,106.),Ui.BLUE,2.,true)
				_text(Vector2(295.,111.),"理想脉冲",Ui.BLUE,13)
			if differences.size()>1:
				_comparison()
	if not game.reference.is_empty() and not api.selected.is_empty() and api.ready_state:
		var distance: float = game.relative(api.selected,game.reference).length()
		var speed: float = game.relative(api.selected,game.reference,true).length()
		var badge := str(api.body(api.selected).get("id",api.selected))+"    /    "+str(api.body(game.reference).get("id",game.reference))
		_text(Vector2(28.,size_y-111.),badge,Ui.CYAN,16)
		_text(Vector2(28.,size_y-83.),"距离   %s     相对速率   %s/s"%[_distance(distance),_distance(speed)],Ui.INK,15)
		if game.reference != api.selected:
			var sum := float(api.body(api.selected).get("r",0.))+float(api.body(game.reference).get("r",0.))
			var surface:="船体净距  " if game.dock.visible else "表面净距  "
			_text(Vector2(28.,size_y-58.),surface+_distance(distance-sum),Ui.MUTED,13)
	var help: String="拖动旋转   ·   滚轮缩放   ·   F 跟随"
	if not game.dock.visible:
		help+="   ·   Home 轨道视角   ·   M 计划"
	_text(Vector2(28.,size_y-25.),help,Ui.MUTED,13)
	if size_x > 615.:
		_scale(size_x,size_y)


func _draw_connection(w:float,h:float) -> void:
	var data: Dictionary=game.dock.data
	var ink:=Ui.CYAN if data.locked else Ui.AMBER
	var label: String="A1   /   已锁定" if data.locked else ("A1   /   允许锁定" if data.armed else "A1   /   未授权")
	var center := Vector2(w*.5,h*.22)
	_text(center-Vector2(_width(label,17)*.5,0),label,ink,17)
	var value:="接口净距   %.3f m"%maxf(0.,float(data.gap_m))
	_text(center+Vector2(-_width(value,14)*.5,25.),value,Ui.INK,14)
	var a: Vector2=view.screen_position("SC-01")
	var b: Vector2=view.screen_position("SC-02")
	if a.is_finite() and b.is_finite():
		var distance: float=game.relative("SC-01","SC-02").length()
		if distance>0. and a.distance_to(b)>35.:
			var pa:=a.lerp(b,3./distance)
			var pb:=b.lerp(a,3./distance)
			var radius:=clampf(a.distance_to(b)*.25/distance,2.,60.)
			for pair in [[a,pa],[b,pb]]:
				var p: Vector2=pair[1]
				var start: Vector2=pair[0].lerp(p,.61)
				draw_line(start,p,Color("#546276"),radius*1.2,true)
				draw_line(start,p,Color("#b7cad8"),radius*.65,true)
				draw_circle(p,radius,Ui.WELL)
				draw_arc(p,radius,0.,TAU,28,ink,2.,true)
				draw_circle(p,radius*.42,ink)
			if data.locked:
				draw_line(pa,pb,ink,radius*.7,true)


func _draw_stations(w:float,h:float) -> void:
	if w<710.:
		return
	var review: Dictionary=game.preview
	var left:=Vector2(378.,h-112.)
	var right:=Vector2(w-76.,left.y)
	var duration:=float(review.end_s)-float(api.time_s)
	if duration<=0.:
		return
	draw_line(left,right,Ui.OUTLINE,2.,true)
	_text(left-Vector2(0,17),"转移窗口   /   %.2f 天"%(duration/86400.),Ui.MUTED,14)
	draw_circle(left,4.,Ui.CYAN)
	var last:=-INF
	for station in review.encounters:
		var p:=left.lerp(right,(float(station.time_s)-float(api.time_s))/duration)
		draw_circle(p,5.,Ui.AMBER)
		var text:=str(station.id)
		if p.x>last+80.:
			_text(p+Vector2(-.5*_width(text),26.),text,Ui.AMBER)
			last=p.x


func compare(rows: Array) -> void:
	# Both paths are sampled on the same grid by the backend. Subtract
	# before converting to screen coordinates so subpixel changes remain legible.
	differences = PackedFloat64Array()
	largest = 0.
	var paths := {}
	for track in rows:
		if track.id == game.pilot:
			paths[track.kind] = track.points_m
	if not paths.has("draft") or not paths.has("base") or paths.draft.size() != paths.base.size():
		return
	for i in paths.draft.size():
		var a: Array = paths.draft[i]
		var b: Array = paths.base[i]
		var delta := sqrt(pow(float(a[0])-b[0],2.)+pow(float(a[1])-b[1],2.)+pow(float(a[2])-b[2],2.))
		largest = maxf(largest,delta)
		differences.append(delta)


func _comparison() -> void:
	var panel := Rect2(25.,129.,230.,107.)
	draw_style_box(Ui.box(Color("#081626dc"),Ui.OUTLINE,11,0),panel)
	placed.append(panel)
	_text(Vector2(40.,154.),"相对原轨迹的位移",Ui.MUTED,13)
	_text(Vector2(40.,177.),"末端    "+_distance(differences[-1]),Ui.AMBER,15)
	var path := PackedVector2Array()
	for i in differences.size():
		path.append(Vector2(41.+198.*i/(differences.size()-1.),220.-33.*differences[i]/maxf(largest,1.e-12)))
	draw_line(Vector2(41.,220.),Vector2(239.,220.),Ui.OUTLINE)
	draw_polyline(path,Ui.AMBER,1.5,true)
	draw_circle(path[-1],3.,Ui.AMBER,true,-1.,true)


func _distance(meters: float) -> String:
	if absf(meters) > 1.e9:
		return "%.4f AU"%(meters/149597870700.)
	return "%.3f km"%(meters/1000.) if absf(meters) > 1000. else "%.3f m"%meters


func _scale(right: float, bottom: float) -> void:
	var step := float(view.distance)/float(view.focal_px)
	if not step > 0. or not is_finite(step):
		return
	var length := pow(10.,floor(log(step*100.)/log(10.)))
	if length < 23.*step:
		length *= 5.
	elif length < 51.*step:
		length *= 2.
	var text := _distance(length)
	var end := Vector2(right-27.,bottom-32.)
	var start := end-Vector2(length/step,0.)
	draw_line(start,end,Ui.MUTED,1.,true)
	for p in [start,end]:
		draw_line(p-Vector2(0.,6.),p,Ui.MUTED,1.,true)
	_text(end-Vector2(_width(text,13),13.),text,Ui.MUTED,13)


func _marker(id: String, role: int) -> void:
	var p: Vector2 = view.screen_position(id)
	if not p.is_finite() or not area.has_point(p):
		return
	var radius := maxf(5.,float(view.screen_radius(id)))
	var ink := Ui.CYAN if role <= 1 else (Ui.AMBER if role == 2 else Ui.MUTED)
	var title := str(api.body(id).get("id",id))
	if role <= 1:
		for i in 4:
			var angle := i*PI*.5
			draw_arc(p,radius+7.,angle-.42,angle+.42,14,ink,1.7,true)
		if game.pilot == id:
			title += "   /   驾驶"
	var w := minf(_width(title)+6.,190.)
	var dx := 1. if p.x+radius+w+58. < area.end.x else -1.
	var sign_y := 1. if p.y < 185. else -1.
	var dir := Vector2(dx,.78*sign_y).normalized()
	var corner := p+dir*(radius+34.)
	var end := corner + Vector2(15.*dx,0.)
	var x := end.x+6. if dx > 0. else end.x-w-6.
	var box := Rect2(x-4.,end.y-16.,w+8.,29.)
	if not area.encloses(box) or box.position.y < 116. or box.end.y > area.end.y-145.:
		return
	for used in placed:
		if used.intersects(box):
			return
	placed.append(box)
	draw_line(p+dir*(radius+8.),corner,Color(ink,.69),1.,true)
	draw_line(corner,end,Color(ink,.69),1.,true)
	draw_circle(end,2.,ink,true,-1.,true)
	_text(Vector2(x,end.y+5.),title,ink,14,w)


func guides() -> void:
	# Osculating ellipses are only a guide. The cyan and orange tracks come
	# from a separate backend trajectory query, including the reference body.
	var paths := []
	if game._guides:
		var ids: Array = [game.pilot,api.selected,game.level.get("target","")]
		var seen := {}
		for id in ids:
			if id == "" or seen.has(id):
				continue
			seen[id] = true
			var body: Dictionary = api.body(id)
			var parent := str(body.get("tags",{}).get("primary",""))
			var mu := 6.67430e-11*float(api.body(parent).get("m",0.))
			if mu <= 0. or not body.get("tags",{}).get("dynamic",false):
				continue
			var p: Vector3 = game.relative(id,parent)
			var v: Vector3 = game.relative(id,parent,true)
			var h := p.cross(v)
			if p.length_squared() < 1.e-12 or h.length_squared() < 1.e-12:
				continue
			var e := v.cross(h)/mu - p.normalized()
			var ecc := e.length()
			if not is_finite(ecc) or ecc >= .998:
				continue
			var major := e.normalized() if ecc > 1.e-5 else p.normalized()
			var minor := h.normalized().cross(major)
			var a := h.length_squared()/mu/(1.-ecc*ecc)
			var b := a*sqrt(1.-ecc*ecc)
			var points := PackedVector3Array()
			for j in 257:
				var angle := j*TAU/256.
				points.append(major*(a*(cos(angle)-ecc)) + minor*(b*sin(angle)))
			var ink := Color(Ui.BLUE,.54) if id == game.pilot else Color(Ui.MUTED,.32)
			paths.append({"origin":parent,"points_m":points,"color":ink})
	api.viewport_3d.set_paths(game.GUIDE,paths)
