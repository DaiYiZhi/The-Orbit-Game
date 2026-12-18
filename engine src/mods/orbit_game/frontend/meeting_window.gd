extends ColorRect
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## The application owns the time grid, costs, budget and recommendations.
## This view only turns a grid index into a selection for search.cell.
const GOALS := {"min_dv":"最低 Δv","earliest":"最早到达","shortest":"最短在途","balanced":"均衡"}
const STATES := {"order":"超出在途时间范围","budget":"超出可用 Δv","contact":"出发时两船重叠","no_solution":"未找到符合方向、圈数和高度约束的初解"}
const RAMP := [Color("#40e3bb"),Color("#297f9d"),Color("#304e96"),Color("#78589c"),Color("#f5a069")]
var game
var board:=Control.new()
var heading:Label
var status:Label
var detail:Label
var review:Button
var stop:Button
var shortcuts:Dictionary={}
var data:Dictionary={}
var selected:=-1
var hover:=-1
var done:=false
var goal:=""
var seconds_per_unit:=1.
var unit:="秒"
var lo:=INF
var hi:=0.
var low_mark:=-1


func setup(owner_mod) -> void:
	game=owner_mod
	color=Color("#03080ed9")
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	hide()
	var ui=game.ui
	var center:=CenterContainer.new()
	add_child(center)
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var card:=PanelContainer.new()
	center.add_child(card)
	card.custom_minimum_size.x=900
	card.add_theme_stylebox_override("panel",ui.style(Color("#0c151f"),Color("#304354"),22))
	var box:=VBoxContainer.new()
	card.add_child(box)
	box.add_theme_constant_override("separation",10)
	var title=ui.row(box)
	heading=ui.expand(ui.label(title,"交会窗口",ui.TEXT,21))
	heading.clip_text=true
	status=ui.label(title,"",ui.CYAN,14)
	ui.button(title,"关闭  Esc",hide)
	ui.divider(box)
	box.add_child(board)
	board.custom_minimum_size=Vector2(830,350)
	board.draw.connect(_paint_grid)
	board.gui_input.connect(_point)
	board.mouse_exited.connect(func():hover=-1;_describe(selected);board.queue_redraw())
	var line=ui.row(box,8)
	for key in GOALS:
		var b=ui.button(line,GOALS[key],pick.bind(key))
		shortcuts[key]=b
		b.tooltip_text={"min_dv":"总速度增量最低","earliest":"等待和飞行时间之和最短","shortest":"只比较出发至到达之间的时间","balanced":"同时考虑 Δv 和到达时间"}[key]
	ui.expand(ui.label(line,""))
	stop=ui.button(line,"停止扫描",game.stop_search)
	review=ui.button(line,"复核所选格点",_review,true)
	detail=ui.label(box,"",ui.TEXT,15)
	detail.custom_minimum_size.y=50
	detail.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	ui.label(box,"格点为脉冲估算  ·  斜线表示不可选  ·  完整复核会应用推力和避碰设置，确认后才执行",ui.DIM,13)


func reset() -> void:
	hide()
	data={}
	selected=-1
	hover=-1
	goal=""
	done=false
	low_mark=-1


func receive(window:Dictionary,complete:bool) -> void:
	var first:=data.is_empty()
	data=window
	done=complete
	var ed=game.editor
	seconds_per_unit=ed._meeting_scale
	unit=Catalog.t(["秒","小时","天"][ed.meet_units.selected])
	heading.text=Catalog.t("交会牛排图     %s   →   %s")%[game.pilot,ed.target.get_item_metadata(ed.target.selected)]
	status.text=Catalog.t("%d / %d 行    ·    上限 %.3f m/s")%[data.rows_done,data.arrivals_s.size(),data.allowance_m_s]
	stop.visible=not done
	lo=INF
	hi=0.
	for c in data.cells:
		if c.status=="estimate":
			lo=minf(lo,c.delta_v_m_s)
			hi=maxf(hi,c.delta_v_m_s)
	for key in shortcuts:
		shortcuts[key].disabled=int(data.best[key])<0
	low_mark=int(data.best.min_dv)
	if selected<0 or goal!="":
		pick(ed.limits.KEYS[ed.limits.objective.selected] if goal=="" else goal)
	_describe(selected)
	board.queue_redraw()
	if first:
		show()
		move_to_front()


func pick(key:String) -> void:
	goal=key
	selected=int(data.best[key])
	_update_choice()


func _update_choice() -> void:
	for key in shortcuts:
		game.ui.paint(shortcuts[key],key==goal)
	_describe(selected)
	board.queue_redraw()


func _review() -> void:
	if done and selected>=0 and not review.disabled:
		game.review_window_cell(selected)


func _describe(index:int) -> void:
	review.disabled=not done or selected<0
	if data.is_empty():
		return
	if index<0 or index>=data.cells.size():
		detail.text=Catalog.t("预算内暂无可选格点。可放宽时间范围或速度增量限制。") if done else Catalog.t("正在计算交会窗口…")
		return
	var c:Dictionary=data.cells[index]
	var text:=(Catalog.t("选中   ") if selected==index else Catalog.t("悬停   "))+Catalog.t("出发 +%.4f %s     到达 +%.4f %s     在途 %.4f %s")%[
		(c.departure_s-data.epoch_s)/seconds_per_unit,unit,(c.arrival_s-data.epoch_s)/seconds_per_unit,unit,(c.arrival_s-c.departure_s)/seconds_per_unit,unit]
	if c.has("delta_v_m_s"):
		text+=Catalog.t("\nΔv %.6f m/s     预计用油 %.5f kg     %d 圈")%[c.delta_v_m_s,c.fuel_kg,c.turns]
	if c.status!="estimate":
		text+="    ·    "+Catalog.t(STATES.get(c.status,"无解"))
	detail.text=text


func _area() -> Rect2:
	return Rect2(85,39,board.size.x-106,board.size.y-84)


func cell_rect(i:int) -> Rect2:
	var nx:int=data.departures_s.size()
	var ny:int=data.arrivals_s.size()
	var step:=_area().size/Vector2(nx,ny)
	return Rect2(_area().position+Vector2(i%nx,ny-1-floori(float(i)/nx))*step,step)


func _point(event:InputEvent) -> void:
	if data.is_empty() or not (event is InputEventMouseMotion or event is InputEventMouseButton):
		return
	var p:Vector2=event.position
	hover=-1
	if _area().has_point(p):
		var uv:Vector2=(p-_area().position)/_area().size
		var nx:int=data.departures_s.size()
		var ny:int=data.arrivals_s.size()
		var i:=floori(uv.x*nx)+(ny-1-floori(uv.y*ny))*nx
		if i>=0 and i<data.cells.size():
			hover=i
			if event is InputEventMouseButton and event.pressed and event.button_index==MOUSE_BUTTON_LEFT and data.cells[i].status=="estimate":
				goal=""
				selected=i
				_update_choice()
				board.accept_event()
	_describe(hover if hover>=0 else selected)
	board.queue_redraw()


func _tint(t:float) -> Color:
	var x:=clampf(t,0.,1.)*(RAMP.size()-1)
	var j:=mini(floori(x),RAMP.size()-2)
	return RAMP[j].lerp(RAMP[j+1],x-j)


func _text(at:Vector2,s:String,align:=HORIZONTAL_ALIGNMENT_LEFT,w:=-1.) -> void:
	board.draw_string(board.get_theme_default_font(),at,s,align,w,13,Color("#c1d2de"))


func _contours(nx:int) -> void:
	if nx<2 or hi<=lo:
		return
	for y in range(1,int(data.rows_done)):
		for x in range(1,nx):
			var i:=y*nx+x
			var ids:=[i-nx-1,i-nx,i,i-1]
			var values:PackedFloat64Array=[]
			for id in ids:
				if data.cells[id].status=="estimate":
					values.append(data.cells[id].delta_v_m_s)
			if values.size()!=4:
				continue
			for j in range(1,8):
				var level:=lo+(hi-lo)*.02*(pow(51.,j/8.)-1.)
				var cuts:PackedVector2Array=[]
				for k in 4:
					var next:=(k+1)%4
					if (values[k]<level)!=(values[next]<level):
						var a:=cell_rect(ids[k]).get_center()
						var b:=cell_rect(ids[next]).get_center()
						cuts.append(a.lerp(b,inverse_lerp(values[k],values[next],level)))
				for k in range(1,cuts.size(),2):
					board.draw_line(cuts[k-1],cuts[k],Color("#d4eaffae"),1.15,true)


func _tick(value:float) -> String:
	return String.num(value,4 if absf(value)<100. else (2 if absf(value)<10000. else 0))


func _paint_grid() -> void:
	if data.is_empty():
		return
	var area:=_area()
	var nx:int=data.departures_s.size()
	var ny:int=data.arrivals_s.size()
	_text(Vector2(0,20),Catalog.t("到达 (")+unit+") ↑")
	_text(Vector2(area.position.x,20),Catalog.t("相对当前时刻   /   估算 Δv  ·  m/s    ◇ 最低 Δv"))
	if is_finite(lo):
		_text(Vector2(area.end.x-370,20),"%.4f"%lo,HORIZONTAL_ALIGNMENT_RIGHT,85)
		for j in 90:
			board.draw_rect(Rect2(area.end.x-275+j*2,9,2.1,10),_tint(float(j)/89.))
		_text(Vector2(area.end.x-85,20),"%.4f"%hi)
	board.draw_rect(area,Color("#0a1019"))
	for i in data.cells.size():
		var rect:=cell_rect(i).grow(-.6)
		var c:Dictionary=data.cells[i]
		var col:=Color("#1c2936")
		if c.status=="estimate":
			var z:=log(1.+maxf(0.,c.delta_v_m_s-lo)/maxf(1.e-12,(hi-lo)*.02))/log(51.)
			col=_tint(z)
		elif c.status=="budget":
			col=Color("#543236")
		board.draw_rect(rect,col)
		if c.status!="estimate":
			board.draw_line(rect.position,rect.end,Color("#b86a60") if c.status=="budget" else Color("#405265"),1.)
	_contours(nx)
	for k in 5:
		var x:=roundi((nx-1)*k*.25)
		var y:=roundi((ny-1)*k*.25)
		if nx>1 or k==0:
			_text(Vector2(cell_rect(x).get_center().x-42,area.end.y+21),_tick((data.departures_s[x]-data.epoch_s)/seconds_per_unit),HORIZONTAL_ALIGNMENT_CENTER,84)
		if ny>1 or k==0:
			_text(Vector2(0,cell_rect(y*nx).get_center().y+4),_tick((data.arrivals_s[y]-data.epoch_s)/seconds_per_unit),HORIZONTAL_ALIGNMENT_RIGHT,75)
	_text(Vector2(area.position.x,board.size.y-2),Catalog.t("出发 (")+unit+") →")
	if low_mark>=0:
		var m:=cell_rect(low_mark).get_center()
		var diamond:=PackedVector2Array([m+Vector2.UP*6,m+Vector2.RIGHT*6,m+Vector2.DOWN*6,m+Vector2.LEFT*6,m+Vector2.UP*6])
		board.draw_polyline(diamond,Color("#092330"),4.,true)
		board.draw_polyline(diamond,Color("#defff3"),1.7,true)
	if selected>=0:
		var box:=cell_rect(selected)
		var p:=box.get_center()
		board.draw_line(Vector2(area.position.x,p.y),p,Color("#d8fffb96"),1.)
		board.draw_line(Vector2(p.x,area.end.y),p,Color("#d8fffb96"),1.)
		board.draw_rect(box.grow(-1),Color("#092230"),false,3.)
		board.draw_rect(box.grow(-2),Color.WHITE,false,1.5)
		board.draw_circle(p,4.,Color("#072732"))
		board.draw_circle(p,2.,Color.WHITE)
	if hover>=0:
		board.draw_rect(cell_rect(hover),Color("#ffffff"),false,1.5)
