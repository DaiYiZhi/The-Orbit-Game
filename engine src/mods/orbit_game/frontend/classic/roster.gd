extends PanelContainer

var ui
var search := LineEdit.new()
var tree := Tree.new()
var near_first := false
var ports_only := false
var detail: Label
var changing := false
var entries := {}
var context := PopupMenu.new()
var choices := PopupMenu.new()
var callbacks := []
var action_bar := VBoxContainer.new()
var active_id := ""
var page := 0
var filtered: Array = []
const PAGE_SIZE := 128
const CHOICE_SIZE := 48
var pages: HBoxContainer
var page_label: Label
var prev_button: Button
var next_button: Button
var filters := []
var last_update := []


func setup(parent) -> void:
	ui = parent
	set_anchors_preset(Control.PRESET_LEFT_WIDE)
	offset_left = 10
	offset_right = 368
	offset_top = 70
	offset_bottom = -70
	var box := VBoxContainer.new()
	add_child(box)
	var top = ui.row(box)
	ui.expand(ui.label(top,"对象   /   TAB",ui.TEXT,17))
	ui.button(top,"×",hide)
	search.placeholder_text = "搜索名称或编号"
	search.clear_button_enabled = true
	search.text_changed.connect(func(_s): refresh())
	box.add_child(search)
	var order = ui.row(box)
	for key in ["按距离","接口"]:
		var b = ui.button(order,key,func(): pass)
		b.toggle_mode = true
		b.toggled.connect(func(value):
			if key=="按距离":
				near_first = value
			else:
				ports_only = value
			ui.paint(b,value)
			refresh())
	ui.button(order,"惯性系",func(): ui.action("reference",""))
	ui.button(order,"上个视角",ui.field.previous_view)
	var future:HBoxContainer=ui.row(box)
	ui.expand(ui.label(future,"勾选「线」可多选物体",ui.DIM,13))
	ui.button(future,"一起预测",func():
		if not ui.game.api.paused or ui.game.dock.visible or not ui.game._pending.is_empty():
			ui.notify("请在自由飞行中先暂停，等待当前请求结束。")
			return
		ui.game.forecast_all=false
		ui.game.forecast_sky_only=false
		hide()
		ui.game.forecast(),true)
	box.add_child(tree)
	pages = ui.row(box)
	prev_button = ui.button(pages,"上一页",func():
		if page>0:
			page -= 1
			refresh(true))
	page_label = ui.label(pages,"",ui.DIM,13)
	ui.expand(page_label)
	page_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	next_button = ui.button(pages,"下一页",func():
		if (page+1)*PAGE_SIZE<filtered.size():
			page += 1
			refresh(true))
	tree.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tree.hide_root = true
	tree.columns = 3
	tree.set_column_expand(0,false)
	tree.set_column_custom_minimum_width(0,32)
	tree.set_column_expand_ratio(1,3)
	tree.set_column_expand_ratio(2,2)
	tree.set_column_titles_visible(true)
	tree.set_column_title(0,"线")
	tree.set_column_title(1,"对象")
	tree.set_column_title(2,"相对距离")
	tree.select_mode = Tree.SELECT_ROW
	tree.allow_rmb_select = true
	tree.item_selected.connect(func():
		if not changing and tree.get_selected():
			ui.action("select",tree.get_selected().get_metadata(1)))
	tree.item_activated.connect(func():
		if tree.get_selected():
			ui.action("focus",tree.get_selected().get_metadata(1)))
	tree.item_edited.connect(func():
		var item := tree.get_edited()
		if item and not changing:
			ui.action("track",item.get_metadata(1)))
	tree.item_mouse_selected.connect(func(at,btn):
		if btn==MOUSE_BUTTON_RIGHT and tree.get_selected():
			show_actions(tree.get_selected().get_metadata(1),tree.global_position+at))
	box.add_child(action_bar)
	detail = ui.label(box,"",ui.DIM,14)
	detail.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ui.add_child(context)
	ui.add_child(choices)
	context.id_pressed.connect(func(i):
		if i<callbacks.size():
			callbacks[i].call())


func refresh(turn_page := false) -> void:
	if not visible or not ui.feed.ready:
		return
	var model = ui.model
	var feed = ui.feed
	var keys := []
	var distances := {}
	var anchor: String = model.pilot if model.pilot!="" else model.reference
	var query := search.text.strip_edges().to_lower()
	var ordering := {}
	var state := [model.instance,query,near_first,ports_only,feed.lagrange.visible_pair]
	if filters!=state:
		filters = state
		page = 0
		turn_page = true
	for id in feed.lagrange.visible_ids()+feed.order:
		if not query.is_empty() and not query in (id+" "+model.label(id)).to_lower():
			continue
		if ports_only and not feed.bodies.get(id,{}).get("tags",{}).get("port"):
			continue
		keys.append(id)
		if near_first:
			distances[id] = feed.relative(id,anchor).length()
		else:
			ordering[id] = "0"+id if feed.lagrange.points.has(id) else str(model.is_ship(id))+str(model.primary(id))+id
	if near_first:
		keys.sort_custom(func(a,b): return distances[a]<distances[b])
	else:
		keys.sort_custom(func(a,b): return ordering[a]<ordering[b])
	filtered = keys
	var page_size: int = PAGE_SIZE if model.fleet else maxi(1,filtered.size())
	var last_page := maxi(0,(filtered.size()-1)/page_size)
	page = clampi(page,0,last_page)
	var start := page*page_size
	var stop := mini(start+page_size,filtered.size())
	prev_button.disabled = page<=0
	next_button.disabled = page>=last_page
	page_label.text = "%d–%d / %d"%[mini(start+1,filtered.size()),stop,filtered.size()]
	pages.visible = filtered.size()>page_size
	var y := 0. if turn_page else tree.get_scroll().y
	var scroll: VScrollBar
	for child in tree.get_children(true):
		if child is VScrollBar:
			scroll = child
	changing = true
	tree.clear()
	entries.clear()
	var root := tree.create_item()
	for id in keys.slice(start,stop):
		var item := tree.create_item(root)
		if feed.lagrange.points.has(id):
			item.set_text(0,"◇")
			item.set_custom_color(1,Color("#95f2d4"))
		else:
			item.set_cell_mode(0,TreeItem.CELL_MODE_CHECK)
			item.set_editable(0,true)
			item.set_checked(0,model.review.watched.has(id))
		item.set_metadata(1,id)
		item.set_text(1,model.label(id))
		item.set_tooltip_text(1,id)
		if id==model.selected:
			item.select(1)
		entries[id] = item
	if scroll:
		scroll.set_deferred("value",y)
	changing = false
	last_update = []
	update_details()


func verbs(id: String) -> Array:
	var model = ui.model
	var ref := ["恢复惯性系","reference",""] if id==model.reference else ["设为参考系","reference",id]
	var result := [["聚焦","focus",id],ref,["取消比较","target",""] if id==model.partner else ["比较","target",id]]
	if model.feed.lagrange.points.has(id):
		return result.slice(0,2)
	if model.controllable.has(id):
		result.append(["解除接管","pilot",""] if model.pilot==id else ["接管航天器","pilot",id])
	if model.local() and model.controllable.has(id):
		var label := "快捷机动·本船" if model.pilot=="" or model.pilot==id else "快捷机动·目标"
		result.append([label,"plan",id])
	if not model.local():
		result.append(["外观","visual",id])
	result.append(["隐藏轨迹" if model.review.watched.has(id) else "显示轨迹","track",id])
	return result


func update_details() -> void:
	if not visible or not ui.feed.ready:
		return
	var model = ui.model
	var id: String = model.selected
	var anchor: String = model.pilot if model.pilot!="" else model.reference
	var stamp := [ui.feed.frame.get("frame_sequence"),ui.feed.clock,id,anchor,model.partner,model.reference,
		model.review.watched.keys(),model.review.time() if is_finite(model.review.time()) else -INF,
		model.review.branch,model.review.side,ui.feed.forecast_revision,model.review.path_revision,model.engagement]
	if model.fleet and stamp==last_update:
		return
	last_update = stamp
	changing = true
	for key in entries:
		var node: TreeItem = entries[key]
		if not model.known(key):
			continue
		if not ui.feed.lagrange.points.has(key) and node.is_checked(0)!=model.review.watched.has(key):
			node.set_checked(0,model.review.watched.has(key))
		if id==key and not node.is_selected(1):
			node.select(1)
		var text: String
		if is_finite(model.review.time()):
			var row: Dictionary = model.review.relative(model,key,anchor,model.review.branch)
			text = ui.distance_text(row.p.length()) if row else "—"
		else:
			var distance: float = ui.feed.relative(key,anchor).length()
			text = ui.distance_text(distance) if is_finite(distance) else "—"
		if node.get_text(2)!=text:
			node.set_text(2,text)
	changing = false
	var state := "%s/%s/%s/%s/%s/%s"%[model.instance,id,model.pilot,model.partner,model.review.watched.has(id),model.reference]
	if state==active_id:
		detail.text = ui.readout(id,anchor)
		return
	active_id = state
	ui.clear(action_bar)
	detail.text = ""
	if id=="" or not model.known(id):
		return
	var bar
	var col := 0
	for verb in verbs(id):
		if col%3==0:
			bar = ui.row(action_bar,4)
		ui.expand(ui.button(bar,verb[0],ui.action.bind(verb[1],verb[2])))
		col += 1
	detail.text = ui.readout(id,anchor)


func popup_actions(ids: Array, at: Vector2, right: bool, first := 0) -> void:
	if ids.size()==1:
		show_actions(ids[0],at)
		return
	if ids.is_empty():
		context.clear()
		callbacks.clear()
		for entry in [["解除聚焦","focus"],["恢复惯性系","reference"],["清除比较","target"]]:
			context.add_item(entry[0])
			callbacks.append(ui.action.bind(entry[1],""))
		context.position = Vector2i(at)
		context.popup()
		return
	choices.clear()
	var stop := mini(ids.size(),first+CHOICE_SIZE)
	for id in ids.slice(first,stop):
		choices.add_item(ui.model.label(id))
	if first>0:
		choices.add_item("上一页",CHOICE_SIZE+1)
	if stop<ids.size():
		choices.add_item("下一页　%d / %d"%[stop,ids.size()],CHOICE_SIZE+2)
	for connection in choices.id_pressed.get_connections():
		choices.id_pressed.disconnect(connection.callable)
	choices.id_pressed.connect(func(i):
		if i>CHOICE_SIZE:
			popup_actions.call_deferred(ids,at,right,first-CHOICE_SIZE if i==CHOICE_SIZE+1 else stop)
		elif right:
			show_actions(ids[first+i],at)
		else:
			ui.action("select",ids[first+i]))
	choices.position = Vector2i(at)
	choices.max_size = Vector2i(460,460)
	choices.popup()


func show_actions(id: String, at: Vector2) -> void:
	context.clear()
	callbacks.clear()
	for verb in [["查看 "+ui.model.label(id),"select",id]]+verbs(id):
		context.add_item(verb[0])
		callbacks.append(ui.action.bind(verb[1],verb[2]))
	context.position = Vector2i(at)
	context.popup()
