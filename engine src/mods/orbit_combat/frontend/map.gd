extends RefCounted
## This transparent drawing layer has no camera, time control or input capture.
## Every inertial sample is projected by the ordinary flight chart.
const U=preload("res://mods/orbit_game/frontend/addons/orbit_combat/style.gd")
var game
var canvas: Control
var packets: Dictionary={}
var picked:=""
var samples:=PackedVector3Array()
var displayed:=PackedVector3Array()
var applied: Array=[]
var time:=0.
var area:=Rect2()
var visible_count:=0
var anchor:=""
var follow_id:=""
var member_positions: Dictionary={}
var last_view: Array=[]


func setup(owner_game,layer: Control) -> void:
	game=owner_game
	canvas=layer
	canvas.draw.connect(draw)
	var random:=RandomNumberGenerator.new()
	random.seed=1073
	for i in 384:
		samples.append(Vector3(random.randfn(),random.randfn(),random.randfn()))


func detach() -> void:
	if is_instance_valid(canvas) and canvas.draw.is_connected(draw):
		canvas.draw.disconnect(draw)
	game=null


func stop_follow() -> void:
	if anchor!="":
		game.port.release.call()
	anchor=""
	follow_id=""
	last_view=[]
	game.track=""


func clear() -> void:
	stop_follow()
	applied=[]
	displayed.clear()
	picked=""
	packets.clear()
	member_positions.clear()
	refresh()


func refresh() -> void:
	if is_instance_valid(canvas):
		canvas.queue_redraw()


# A compact trajectory can disappear while its original members survive.
# The inspector and camera may have different targets. Migrate each by ID.
func _survivor(id: String, previous: Dictionary) -> String:
	if id=="" or packets.has(id):
		return id
	for member in previous.get(id,{}).get("members",[]):
		if packets.has(member.id):
			return member.id
	return ""


func update(state: Dictionary) -> void:
	if state.result!="":
		clear()
		return
	var previous:=packets
	packets={}
	member_positions.clear()
	for p in state.packets:
		packets[p.id]=p
		if p.missile:
			for member in p.members:
				member_positions[member.id]=[p,U.vector(member.offset_m),member]
	picked=_survivor(picked,previous)
	if game.track!="":
		if follow_id!="":
			game.track=member_positions[follow_id][0].id if member_positions.has(follow_id) else ""
		else:
			game.track=_survivor(game.track,previous)
		if game.track=="":
			stop_follow()
		else:
			follow(false)
	refresh()


# Display-only motion for the short gap between committed packet samples.
# A camera target and its marker must use the same display epoch.
func display_point(p: Dictionary, at_time: float) -> Array:
	var dt:=clampf(at_time-game.state.packet_time_s,-1.,.25)
	var r: Array=p.row
	return [r[0]+dt*r[3],r[1]+dt*r[4],r[2]+dt*r[5]]


func tracked_point(at_time: float) -> Array:
	if follow_id!="" and member_positions.has(follow_id):
		return member_point(follow_id,at_time)
	return display_point(packets[game.track],at_time) if packets.has(game.track) else []


func member_point(id:String,at_time:float) -> Array:
	var loc:Array=member_positions[id]
	var center:=display_point(loc[0],at_time)
	var off:Array=loc[2].offset_m
	return [center[0]+off[0],center[1]+off[1],center[2]+off[2]]


func round_at(pixel:Vector2) -> String:
	var info:Dictionary=game.port.viewport.call()
	if info.is_empty():
		return ""
	var best:=81.
	var found:=""
	for id in member_positions:
		var point:=project(member_point(id,info.time))
		var d:=pixel.distance_squared_to(point)
		if point.is_finite() and d<best:
			best=d
			found=id
	return found


func follow(initial: bool,view_height:=0.) -> void:
	var p: Dictionary=packets.get(game.track,{})
	if p.is_empty():
		stop_follow()
		return
	var info: Dictionary=game.port.viewport.call()
	if info.is_empty():
		return
	var stamp:=[p.id,info.time,game.state.packet_time_s,info.focus]
	if not initial and stamp==last_view:
		return
	anchor=p.owner
	var height:=100.
	if initial:
		for axis in p.get("cloud_m",[]):
			height=maxf(height,U.vector(axis).length()*5.5)
		for m in p.get("members",[]):
			height=maxf(height,U.vector(m.offset_m).length()*2.8)
	if game.port.follow.call(anchor,tracked_point(info.time),maxf(height,view_height) if initial else 0.,tracked_point)==false:
		stop_follow()
	else:
		last_view=stamp


func project(p: Array,offset:=Vector3.ZERO) -> Vector2:
	return game.port.project.call(p,offset)


func inside(pixel: Vector2) -> bool:
	return pixel.is_finite() and area.has_point(pixel)


func path(start: Array,points: Array,color: Color) -> void:
	var prev:=Vector2.INF
	for point in points:
		var end:=project(start,U.vector(point))
		if end.is_finite() and prev.is_finite() and (inside(end) or inside(prev)):
			canvas.draw_line(prev,end,color,1.6,true)
		prev=end


func ellipse(p: Array,a: Vector3,b: Vector3,color: Color,offset:=Vector3.ZERO) -> void:
	var pts:=PackedVector2Array()
	for i in 49:
		var t:=TAU*i/48.
		var q:=project(p,offset+a*cos(t)+b*sin(t))
		if not q.is_finite():
			return
		pts.append(q)
	canvas.draw_polyline(pts,color,1.2,true)


func line(a: Vector2,b: Vector2,color: Color) -> void:
	if a.is_finite() and b.is_finite() and (inside(a) or inside(b)):
		canvas.draw_line(a,b,color,1.4,true)


func draw() -> void:
	if game==null or not game.active:
		return
	var info: Dictionary=game.port.viewport.call()
	if info.is_empty():
		return
	time=info.time
	area=Rect2(Vector2.ZERO,canvas.size)
	visible_count=0
	var units: Dictionary=game.port.visible_units.call()
	var blue:=PackedVector2Array()
	var red:=PackedVector2Array()
	for id in units:
		if not game.markers.has(id):
			if game.collateral.has(id):
				canvas.draw_arc(units[id],7.,0.,TAU,16,U.GOLD,1.5,true)
			continue
		var item: Dictionary=game.markers[id]
		var at: Vector2=units[id]
		if not inside(at):
			continue
		visible_count+=1
		var selected: bool=id==game.lead or id==game.target
		var col: Color=item.color
		if item.hp<=0.:
			canvas.draw_line(at-Vector2(4,4),at+Vector2(4,4),U.DIM,1.2)
			canvas.draw_line(at-Vector2(4,-4),at+Vector2(4,-4),U.DIM,1.2)
			continue
		if selected:
			canvas.draw_arc(at,13.,0.,TAU,24,col,1.8,true)
			var bar:=at+Vector2(-22.,17.)
			line(bar,bar+Vector2(44,0),U.EDGE)
			line(bar,bar+Vector2(.44*item.integrity,0),col)
		else:
			var dots:=blue if item.blue else red
			dots.append(at-Vector2(1.9,0.))
			dots.append(at+Vector2(1.9,0.))
		if item.power>0. and game.state.result=="":
			if units.has(item.beam):
				line(at,units[item.beam],Color(U.GOLD,.76))
			elif member_positions.has(item.beam):
				var loc: Array=member_positions[item.beam]
				line(at,project(display_point(loc[0],time),loc[1]),Color(U.GOLD,.76))
	if not blue.is_empty():
		canvas.draw_multiline(blue,U.BLUE,4.,true)
	if not red.is_empty():
		canvas.draw_multiline(red,U.RED,4.,true)
	if game.is_visible_in_tree() and game.marker_button.button_pressed and game.fleet.has(game.lead):
		var p: Array=game.port.pose.call(game.lead)
		for m in game.fleet[game.lead].mounts:
			var axis:=U.vector(m.axis)
			var u:=axis.cross(Vector3.BACK if absf(axis.z)<.9 else Vector3.RIGHT).normalized()
			var w:=axis.cross(u)
			var arc:=deg_to_rad(m.arc_deg)
			var reach:float=info.span*.21
			var center:=axis*reach*cos(arc)
			ellipse(p,u*reach*sin(arc),w*reach*sin(arc),Color(U.BLUE,.57),center)
			for y in [-1.,1.]:
				line(project(p),project(p,center+u*reach*sin(arc)*y),Color(U.BLUE,.45))
			line(project(p),project(p,U.vector(m.pointing)*reach),U.GOLD)
	if not game.trial.is_empty():
		var base: Array=game.port.pose.call(game.lead)
		for ship in game.trial.ships:
			var prev:=Vector2.INF
			for point in ship.path:
				var here:=project(base,U.vector(point))
				line(prev,here,Color(U.BLUE,.8))
				prev=here
			if inside(prev):
				canvas.draw_arc(prev,7.,0.,TAU,18,U.GOLD,1.5,true)
	if game.shot.get("valid",false):
		var shot: Dictionary=game.shot
		path(shot.origin_m,shot.path,U.GOLD)
		path(shot.origin_m,shot.track,Color(U.RED,.65))
		var end:=U.vector(shot.path.back())
		var marker:=project(shot.origin_m,end)
		if inside(marker):
			canvas.draw_arc(marker,9.,0.,TAU,26,U.GOLD,1.5,true)
			ellipse(shot.origin_m,U.vector(shot.axis1),U.vector(shot.axis2),U.GOLD,end)
	for p in packets.values():
		projectile(p,info)
	for shell in game.state.shells:
		var dt:=clampf(time-game.state.packet_time_s,-1.,.25)
		var radius:float=shell.radius_m+dt*shell.speed_m_s
		if radius>0. and radius<=shell.range_m and radius*canvas.size.y>info.span*1.5:
			var pos:=display_point(shell,time)
			ellipse(pos,info.view.x*radius,info.view.y*radius,Color(U.GOLD,.78))
			ellipse(pos,info.view.x*radius,info.view.y*radius*.33,Color(U.GOLD,.38))
	if game.rounds.id!="" and member_positions.has(game.rounds.id):
		var launch:Dictionary=game.rounds.trajectory
		if not launch.is_empty() and game.data.show_future:
			path(launch.origin_m,launch.path,U.GOLD)
			path(launch.origin_m,launch.target_path,Color(U.RED,.67))
			var last:=project(launch.origin_m,U.vector(launch.path.back()))
			if inside(last):
				canvas.draw_arc(last,7.,0.,TAU,24,U.GOLD,1.5,true)
			if launch.has("shell"):
				var shell:Dictionary=launch.shell
				var center:=U.vector(shell.center_m)
				var radius:float=shell.radius_m
				ellipse(launch.origin_m,info.view.x*radius,info.view.y*radius,Color(U.GOLD,.85),center)
				line(last,project(launch.origin_m,center),Color(U.GOLD,.45))
				var arrival:=project(launch.origin_m,U.vector(shell.receiver_m))
				if inside(arrival):
					canvas.draw_arc(arrival,5.,0.,TAU,20,U.RED,1.6,true)
		var marker:=project(member_point(game.rounds.id,time))
		if inside(marker):
			canvas.draw_arc(marker,10.,0.,TAU,32,U.GOLD,2.,true)
			canvas.draw_string(canvas.get_theme_default_font(),marker+Vector2(12.,-12.),game.rounds.id,
				HORIZONTAL_ALIGNMENT_LEFT,-1,14,U.GOLD)


func _surviving_samples(p: Dictionary) -> PackedVector3Array:
	if p.footprints==0:
		return samples
	if not p.has("shadows"):
		return PackedVector3Array()
	if applied==[p.id,p.footprints]:
		return displayed
	applied=[p.id,p.footprints]
	displayed=samples.duplicate()
	for band in p.shadows:
		var u:=U.vector(band[0])
		var v:=U.vector(band[1])
		var left:=PackedVector3Array()
		for z in displayed:
			var x: float=(z.dot(u)-band[2])/band[4]
			var y: float=(z.dot(v)-band[3])/band[5]
			if x*x+y*y>1.:
				left.append(z)
		displayed=left
	return displayed


func projectile(p: Dictionary,info: Dictionary) -> void:
	var point:=display_point(p,time)
	var at:=project(point)
	if not inside(at):
		return
	var color:=U.BLUE if p.blue else U.RED
	if p.missile:
		var target:=Vector2.INF
		var row: Array=game.port.pose.call(p.target)
		if not row.is_empty():
			target=project(row)
		elif member_positions.has(p.target):
			target=project(member_point(p.target,time))
		var v: Vector2=(target-at).normalized() if target.is_finite() else Vector2.UP
		if v.length_squared()<.5:
			v=Vector2.UP
		var w:=v.orthogonal()
		line(at-v*16.,at,Color(color,.53))
		canvas.draw_colored_polygon(PackedVector2Array([at+v*5.,at-v*4.+w*3.,at-v*4.-w*3.]),color)
		if p.count>1 and info.span<10000.:
			for member in p.members:
				var pos:=project(point,U.vector(member.offset_m))
				if inside(pos):
					canvas.draw_circle(pos,1.8,color)
	else:
		canvas.draw_circle(at,2.,U.GOLD,true,-1.,true)
		var c: Array=p.cloud_m
		var axes:=Basis(U.vector(c[0]),U.vector(c[1]),U.vector(c[2]))
		var x: Vector3=axes.transposed()*info.view.x
		var y: Vector3=axes.transposed()*info.view.y
		var theta:=.5*atan2(2.*x.dot(y),x.length_squared()-y.length_squared())
		var major: Vector3=axes*(x*cos(theta)+y*sin(theta)).normalized()
		var minor: Vector3=axes*(y*cos(theta)-x*sin(theta)).normalized()
		if major.length()*canvas.size.y>info.span*2.:
			ellipse(point,major,minor,Color(U.GOLD,.74))
			if p.id==picked:
				ellipse(point,major*2.,minor*2.,Color(U.GOLD,.38))
				for sample in _surviving_samples(p):
					var q:=project(point,axes*sample)
					if inside(q):
						canvas.draw_circle(q,1.1,Color(U.GOLD,.58))
	if p.id==picked and game.rounds.id=="":
		canvas.draw_arc(at,8.,0.,TAU,24,U.GOLD,1.4,true)
		canvas.draw_string(canvas.get_theme_default_font(),at+Vector2(10,-10),"%s  ×%d"%[p.id,ceil(p.count)],
				HORIZONTAL_ALIGNMENT_LEFT,-1,13,U.GOLD)
