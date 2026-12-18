extends PanelContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")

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
var last_controls := []
var next_distances := 0
var row_colors := {}
var selection_count:Label
var formations:=OptionButton.new()
var name_box:=ConfirmationDialog.new()
var group_name:=LineEdit.new()
var confirm_change:=ConfirmationDialog.new()
var _range_anchor:=""
var _group_key:=""
var _remove_group:=false
var frame_button:Button
var compare_button:Button
var transfer_button:Button
var save_button:Button
var delete_button:Button
var recall_button:Button
var predict_selection:Button
var clear_lines:Button


func setup(parent) -> void:
	ui = parent
	set_anchors_preset(Control.PRESET_LEFT_WIDE)
	offset_left = 10
	offset_right = 409
	offset_top = 70
	offset_bottom = -70
	var box := VBoxContainer.new()
	add_child(box)
	var top = ui.row(box)
	ui.expand(ui.label(top,"对象   /   TAB",ui.TEXT,17))
	clear_lines=ui.button(top,"清空船线",ui.clear_ship_lines)
	clear_lines.tooltip_text="清除所有飞船的轨迹勾选和临时显示，保留星体、操作选择和机动计划。"
	ui.button(top,"×",hide)
	search.placeholder_text = "搜索名称或编号"
	search.clear_button_enabled = true
	search.text_changed.connect(func(_s): refresh())
	box.add_child(search)
	var order = ui.row(box)
	for sort_distance in [true,false]:
		var b = ui.button(order,"按距离" if sort_distance else "接口",func(): pass)
		b.toggle_mode = true
		b.toggled.connect(func(value):
			if sort_distance:
				near_first = value
			else:
				ports_only = value
			ui.paint(b,value)
			refresh())
	ui.button(order,"惯性系",func(): ui.action("reference",""))
	ui.button(order,"上个视角",ui.field.previous_view)
	var future:HBoxContainer=ui.row(box)
	selection_count=ui.expand(ui.label(future,"已选 0 艘",ui.CYAN,14))
	frame_button=ui.button(future,"取景 F",func():
		hide()
		ui.field.frame_selection(ui.model.fleet_selection.members.keys()))
	predict_selection=ui.button(future,"预测所选",func():
		if not ui.game.api.paused or ui.game.dock.visible or not ui.game._pending.is_empty():
			ui.notify(Catalog.t("请在自由飞行中先暂停，等待当前请求结束。"))
			return
		hide()
		ui.game.forecast(ui.game.ForecastScope.SELECTED),true)
	predict_selection.tooltip_text="只预测当前「选」列的飞船，不改变普通预测名单。"
	_build_groups(box)
	var actions=ui.row(box,4)
	compare_button=ui.expand(ui.button(actions,"对比所选",func():ui.comparison.pin()))
	transfer_button=ui.expand(ui.button(actions,"编队远航",ui.open_formation,true))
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
	tree.columns = 4
	tree.set_column_expand(0,false)
	tree.set_column_custom_minimum_width(0,32)
	tree.set_column_expand_ratio(1,3)
	tree.set_column_expand_ratio(2,2)
	tree.set_column_titles_visible(true)
	tree.set_column_title(0,"线")
	tree.set_column_title(1,"对象")
	tree.set_column_title(2,"相对距离")
	tree.set_column_title(3,"选")
	tree.set_column_expand(3,false)
	tree.set_column_custom_minimum_width(3,36)
	tree.select_mode = Tree.SELECT_ROW
	tree.allow_rmb_select = true
	tree.gui_input.connect(_tree_input)
	tree.item_activated.connect(func():
		if tree.get_selected():
			ui.action("focus",tree.get_selected().get_metadata(1)))
	tree.item_edited.connect(func():
		var item := tree.get_edited()
		if item and not changing:
			var id:String=item.get_metadata(1)
			if tree.get_edited_column()==3:
				_range_anchor=id
				ui.select_ships([id],"toggle")
			elif tree.get_edited_column()==0:
				# A dash is a temporary overlay. One click hides it without
				# adding the ship to the next ordinary prediction.
				ui.set_track(id,item.is_checked(0) and not ui.model.review.temporary_line(ui.model,id)))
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


func _tree_input(e:InputEvent) -> void:
	if e is InputEventKey and e.pressed and e.keycode in [KEY_UP,KEY_DOWN,KEY_PAGEUP,KEY_PAGEDOWN,KEY_HOME,KEY_END]:
		_keyboard_choice.call_deferred()
		return
	if changing or not e is InputEventMouseButton or not e.pressed or e.button_index!=MOUSE_BUTTON_LEFT:
		return
	var item:=tree.get_item_at_position(e.position)
	if item==null or tree.get_column_at_position(e.position) not in [1,2]:
		return
	var id:String=item.get_metadata(1)
	if e.shift_pressed and filtered.has(_range_anchor):
		var a:=filtered.find(_range_anchor)
		var b:=filtered.find(id)
		ui.select_ships(filtered.slice(mini(a,b),maxi(a,b)+1),"add" if e.ctrl_pressed else "replace")
	elif e.ctrl_pressed and ui.model.ships.has(id):
		_range_anchor=id
		ui.select_ships([id],"toggle")
	else:
		_range_anchor=id
		ui.action("select",id)


func _keyboard_choice() -> void:
	if visible and tree.get_selected():
		_range_anchor=tree.get_selected().get_metadata(1)
		ui.action("select",_range_anchor)


func _build_groups(box:VBoxContainer) -> void:
	var row=ui.row(box,4)
	ui.button(row,"全选筛选结果",func():ui.select_ships(filtered))
	ui.button(row,"清空选择",func():ui.select_ships([]))
	save_button=ui.button(row,"保存编队",func():
		group_name.clear()
		name_box.popup_centered(Vector2i(320,110))
		group_name.grab_focus())
	row=ui.row(box,4)
	formations.fit_to_longest_item=false
	formations.clip_text=true
	row.add_child(ui.expand(formations))
	recall_button=ui.button(row,"选中",_recall)
	delete_button=ui.button(row,"删除",func():_change_group(_key(),true))
	ui.label(box,"选舰自动勾线　横线为临时显示",ui.DIM,13)
	name_box.title="保存当前选择"
	group_name.placeholder_text="输入编队名称"
	group_name.max_length=40
	name_box.add_child(group_name)
	name_box.register_text_enter(group_name)
	name_box.confirmed.connect(func():_change_group(group_name.text.strip_edges(),false))
	confirm_change.confirmed.connect(_save_group)
	ui.add_child(name_box)
	ui.add_child(confirm_change)


func _key() -> String:
	return formations.get_item_metadata(formations.selected) if formations.selected>=0 else ""


func reset_groups(preferred:="") -> void:
	_range_anchor=""
	formations.clear()
	var groups:Dictionary=ui.model.fleet_selection.groups
	var keys:=groups.keys()
	keys.sort()
	for key in keys:
		formations.add_item(Catalog.t("%s · %d 艘")%[key,groups[key].size()])
		formations.set_item_metadata(formations.item_count-1,key)
		if preferred==key:
			formations.select(formations.item_count-1)
	formations.disabled=keys.is_empty()
	if keys.is_empty():
		formations.text="暂无编队"
	recall_button.disabled=keys.is_empty()
	delete_button.disabled=keys.is_empty()


func _recall() -> void:
	var key:=_key()
	var missing:int=ui.model.fleet_selection.recall(key)
	if missing<0:
		return
	ui.selection_changed()
	ui.notify(Catalog.t("已选择「%s」")%key+(Catalog.t("，跳过 %d 艘已不存在的飞船")%missing if missing else ""))


func _change_group(key:String,remove:bool) -> void:
	_group_key=key
	_remove_group=remove
	if ui.model.fleet_selection.groups.has(key):
		confirm_change.dialog_text=(Catalog.t("删除编队「%s」？") if remove else Catalog.t("用当前选择覆盖编队「%s」？"))%key
		confirm_change.popup_centered()
	else:
		_save_group()


func _save_group() -> void:
	var message:String=ui.model.fleet_selection.save(_group_key,_remove_group)
	if message!="":
		ui.notify(message)
		return
	reset_groups(_group_key)
	ui.notify((Catalog.t("已删除编队「%s」") if _remove_group else Catalog.t("已保存编队「%s」"))%_group_key)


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
	row_colors.clear()
	var root := tree.create_item()
	for id in keys.slice(start,stop):
		var item := tree.create_item(root)
		if feed.lagrange.points.has(id):
			item.set_text(0,"◇")
			item.set_custom_color(1,Color("#95f2d4"))
		else:
			item.set_cell_mode(0,TreeItem.CELL_MODE_CHECK)
			item.set_editable(0,true)
			item.set_tooltip_text(0,Catalog.t("勾选加入普通预测。横线表示临时显示。取消后立即隐藏，保留操作选择。"))
		item.set_metadata(1,id)
		if model.ships.has(id):
			item.set_cell_mode(3,TreeItem.CELL_MODE_CHECK)
			item.set_editable(3,true)
			item.set_checked(3,model.fleet_selection.members.has(id))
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
	var ref := [Catalog.t("恢复惯性系"),"reference",""] if id==model.reference else [Catalog.t("设为参考系"),"reference",id]
	var result := [[Catalog.t("聚焦"),"focus",id],ref,[Catalog.t("取消比较"),"target",""] if id==model.partner else [Catalog.t("比较"),"target",id]]
	if model.feed.lagrange.points.has(id):
		return result.slice(0,2)
	if model.controllable.has(id):
		result.append([Catalog.t("解除接管"),"pilot",""] if model.pilot==id else [Catalog.t("接管航天器"),"pilot",id])
	if model.ships.has(id) and ui.addon.available:
		result.append([Catalog.t("战斗目标"),"engage",id])
	if model.local() and model.controllable.has(id):
		var label := Catalog.t("快捷机动·本船") if model.pilot=="" or model.pilot==id else Catalog.t("快捷机动·目标")
		result.append([label,"plan",id])
	if not model.local():
		result.append([Catalog.t("外观"),"visual",id])
	result.append([Catalog.t("隐藏轨迹") if model.review.line_enabled(model,id) else Catalog.t("显示轨迹"),"track",id])
	return result


func update_details() -> void:
	if not visible or not ui.feed.ready:
		return
	var model = ui.model
	var id: String = model.selected
	var anchor: String = model.pilot if model.pilot!="" else model.reference
	var fleet=model.fleet_selection
	var controls := [id,anchor,model.partner,model.reference,fleet.revision,
		ui.game.api.paused,ui.game._pending,
		model.review.line_revision,model.review.time() if is_finite(model.review.time()) else -INF,
		model.review.branch,model.review.side,ui.feed.forecast_revision,model.review.path_revision,model.engagement]
	var stamp := [ui.feed.frame.get("frame_sequence"),ui.feed.clock,controls]
	if model.fleet and stamp==last_update:
		return
	var now:=Time.get_ticks_msec()
	if model.fleet and not ui.game.api.paused and not last_update.is_empty() and last_controls==controls and now<next_distances:
		return
	last_controls=controls
	next_distances=now+120
	last_update = stamp
	selection_count.text=Catalog.t("已选 %d 艘")%fleet.members.size()
	predict_selection.disabled=fleet.members.is_empty() or not ui.game.api.paused or ui.game._pending!="" or ui.game.dock.visible
	frame_button.disabled=fleet.members.is_empty()
	compare_button.disabled=fleet.members.is_empty()
	transfer_button.disabled=fleet.members.is_empty() or ui.game.dock.visible or not ui.game.api.paused or ui.game._pending!=""
	save_button.disabled=fleet.members.is_empty()
	changing = true
	for key in entries:
		var node: TreeItem = entries[key]
		if not model.known(key):
			continue
		if not ui.feed.lagrange.points.has(key):
			var checked:bool=model.review.checked(key) if model.ships.has(key) else model.review.line_enabled(model,key)
			var temporary:bool=model.review.temporary_line(model,key)
			if node.is_checked(0)!=checked:
				node.set_checked(0,checked)
			if node.is_indeterminate(0)!=temporary:
				node.set_indeterminate(0,temporary)
		if model.ships.has(key):
			var selected:bool=fleet.members.has(key)
			var combat:Dictionary=ui.addon.details(key)
			var title:String=model.label(key)
			if not combat.is_empty():
				title+=("  ·  %.0f%%"%combat.integrity if combat.integrity>0. else "  ·  失能")
			if node.get_text(1)!=title:
				node.set_text(1,title)
			if node.is_checked(3)!=selected:
				node.set_checked(3,selected)
			var color: Variant=Color("#62e8d9") if selected else null
			if not selected and not combat.is_empty():
				color=combat.color if combat.integrity>0. else Color("#798492")
			if row_colors.get(key)!=color:
				row_colors[key]=color
				if color==null:
					node.clear_custom_color(1)
				else:
					node.set_custom_color(1,color)
		if id==key and not node.is_selected(1):
			node.select(1)
		elif id!=key and node.is_selected(1):
			node.deselect(1)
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
	var state := "%s/%s/%s/%s/%s/%s"%[model.instance,id,model.pilot,model.partner,model.review.line_enabled(model,id),model.reference]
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
		choices.add_item(Catalog.t("下一页　%d / %d")%[stop,ids.size()],CHOICE_SIZE+2)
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
	for verb in [[Catalog.t("查看 ")+ui.model.label(id),"select",id]]+verbs(id):
		context.add_item(verb[0])
		callbacks.append(ui.action.bind(verb[1],verb[2]))
	context.position = Vector2i(at)
	context.popup()
