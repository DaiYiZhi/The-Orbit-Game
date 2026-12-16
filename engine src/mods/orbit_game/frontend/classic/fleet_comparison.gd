extends PanelContainer
## A pinned roster independent of current selection, the pilot and the one
## docking target. Rows always use the same epoch, branch and reference.
const Observation=preload("res://mods/orbit_game/frontend/classic/observation.gd")
const PAGE_SIZE:=48
var ui
var ids:Array=[]
var table:=Tree.new()
var heading:Label
var source:Label
var reference:=OptionButton.new()
var previous:Button
var following:Button
var page_label:Label
var page:=0
var rows:Dictionary={}
var predict:Button
var arrive:Button
var _stamp:Array=[]
var _last:=0


func setup(parent) -> void:
	ui=parent
	set_anchors_preset(Control.PRESET_TOP_LEFT)
	offset_left=12
	offset_top=74
	offset_right=765
	offset_bottom=409
	var box:=VBoxContainer.new()
	add_child(box)
	var bar=ui.row(box)
	heading=ui.expand(ui.label(bar,"多船对比",ui.CYAN,16))
	reference.add_item("相对驾驶船")
	reference.add_item("相对地图原点")
	reference.add_item("相对首行飞船")
	reference.item_selected.connect(func(_i):refresh(true))
	bar.add_child(reference)
	ui.button(bar,"加入所选",func():pin(true))
	ui.button(bar,"移除本行",_remove)
	ui.button(bar,"清空",reset)
	ui.button(bar,"×",hide)
	source=ui.label(box,"",ui.DIM,13)
	table.columns=7
	table.hide_root=true
	table.column_titles_visible=true
	table.select_mode=Tree.SELECT_ROW
	table.size_flags_vertical=Control.SIZE_EXPAND_FILL
	var titles:=["飞船","距离","相对速率 m/s","接近 m/s","余油 kg","可用 Δv m/s","抵达 T+天"]
	for j in titles.size():
		table.set_column_title(j,titles[j])
		table.set_column_expand_ratio(j,[10,15,16,13,11,15,13][j])
	table.item_activated.connect(func():
		if table.get_selected():
			ui.field.focus_on(table.get_selected().get_metadata(0)))
	box.add_child(table)
	var foot=ui.row(box)
	previous=ui.button(foot,"上一页",func():page-=1;_rebuild())
	page_label=ui.expand(ui.label(foot,"",ui.DIM,13))
	following=ui.button(foot,"下一页",func():page+=1;_rebuild())
	ui.button(foot,"选中全组",func():ui.select_ships(ids))
	ui.button(foot,"取景",func():ui.field.frame_selection(ids))
	predict=ui.button(foot,"一起预测",_forecast,true)
	arrive=ui.button(foot,"至最晚抵达",func():ui.game._seek(_last_arrival()))
	hide()


func reset() -> void:
	hide()
	table.clear()
	rows.clear()
	ids=[]
	page=0
	reference.select(0)
	_stamp=[]
	_sync_tracks()


func _sync_tracks() -> void:
	if not ui.feed.ready:
		return
	var review=ui.model.review
	var current:Dictionary={}
	for id in ids:
		current[id]=true
	if current!=review.compared:
		review.compared=current
		review.comparison_revision+=1
		ui.model.refresh_track()
		ui.field.refresh()


func pin(add:=false) -> void:
	var selection:Dictionary=ui.model.fleet_selection.members
	if selection.is_empty():
		ui.notify("请先选中飞船。")
		return
	var names:Dictionary={}
	if add:
		for id in ids:
			names[id]=true
	names.merge(selection)
	ids=names.keys()
	page=0
	open()


func open() -> void:
	if ids.is_empty():
		pin()
		return
	ui.roster.hide()
	show()
	_rebuild()


func _forecast() -> void:
	ui.game.forecast_all=false
	ui.game.forecast_sky_only=false
	ui.game.forecast()


func _remove() -> void:
	if not table.get_selected():
		ui.notify("请先选中对比表中的一行。")
		return
	ids.erase(table.get_selected().get_metadata(0))
	if ids.is_empty():
		reset()
	else:
		_rebuild()


func _rebuild() -> void:
	_sync_tracks()
	rows.clear()
	table.clear()
	var root:=table.create_item()
	page=clampi(page,0,maxi(0,(ids.size()-1)/PAGE_SIZE))
	var first:=page*PAGE_SIZE
	var end:=mini(first+PAGE_SIZE,ids.size())
	for i in range(first,end):
		var item:=table.create_item(root)
		item.set_metadata(0,ids[i])
		item.set_text(0,ids[i])
		rows[ids[i]]=item
	heading.text="多船对比  ·  %d 艘"%ids.size()
	previous.disabled=first==0
	following.disabled=end==ids.size()
	page_label.text="%d–%d / %d"%[first+1,end,ids.size()]
	refresh(true)


func _last_arrival() -> float:
	var last:=0.
	for id in ids:
		last=maxf(last,ui.game._arrivals.get(id,{}).get("end_s",0.))
	return last


func refresh(force:=false) -> void:
	if not visible or not ui.feed.ready or ids.is_empty():
		return
	var m=ui.model
	var ref:String=[m.pilot,m.reference,ids[0]][reference.selected]
	var future:bool=is_finite(m.review.time())
	var t:float=m.review.time() if future else m.feed.clock
	var busy:bool=ui.game._pending!="" or ui.game._cruise or not ui.game.api.paused
	predict.disabled=busy or ui.game.dock.visible or ui.game.at_limit()
	var stamp:=[t,ref,m.review.branch,m.review.side,m.feed.forecast_revision,m.feed.frame.frame_sequence,busy]
	if not force and (_stamp==stamp or (not ui.game.api.paused and Time.get_ticks_msec()-_last<100)):
		return
	_stamp=stamp
	_last=Time.get_ticks_msec()
	arrive.disabled=busy or _last_arrival()<=m.feed.clock
	var label:String={"draft":"草稿","ideal":"理想","base":"预测"}[m.review.branch] if future else "实况"
	source.text="%s  ·  T+%.3f s  ·  相对 %s  ·  正值表示接近，— 表示无该时刻的数据"%[
		label,t,ref if ref!="" else "惯性原点"]
	if reference.selected==0 and m.pilot=="":
		reference.set_item_text(0,"惯性原点（未接管）")
	else:
		reference.set_item_text(0,"相对驾驶船")
	for id in rows:
		var item:TreeItem=rows[id]
		for column in range(1,7):
			item.set_text(column,"—")
		var end:float=ui.game._arrivals.get(id,{}).get("end_s",0.)
		if end>m.feed.clock:
			item.set_text(6,"%.5f"%(end/86400.))
		var state:=Observation.row(m,id,ref)
		if state.size()!=6:
			continue
		var r:=state.slice(0,3)
		var v:=state.slice(3,6)
		var distance:=Observation.length(r)
		item.set_text(1,ui.distance_text(distance))
		item.set_text(2,"%.3f"%Observation.length(v))
		if distance>0.:
			item.set_text(3,"%+.3f"%(-Observation.dot(r,v)/distance))
		var mass=Observation.mass_at(m,id)
		if mass!=null:
			var tags:Dictionary=m.feed.bodies[id].tags
			var fuel:=maxf(0.,mass-tags.dry_kg)
			item.set_text(4,"%.2f"%fuel)
			if tags.dry_kg>0. and tags.isp_s>0.:
				item.set_text(5,"%.2f"%(9.80665*tags.isp_s*log(1.+fuel/tags.dry_kg)))
