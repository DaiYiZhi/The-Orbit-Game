extends AcceptDialog
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
const Geo=preload("res://mods/orbit_game/frontend/classic/geometry.gd")
## Edits are local to this dialog until Apply. A body may inherit the
## common settings or have its own length and sampling density.
var ui
var paths
var draft:Dictionary
var target:=OptionButton.new()
var unit:=OptionButton.new()
var resolution:=OptionButton.new()
var length_field:=LineEdit.new()
var segments:=LineEdit.new()
var inherit:=CheckBox.new()
var frame:=CheckBox.new()
var hint:Label
var usage:Label
var reset:Button
var selected_id:=""
var filling:=false


func open(owner_ui) -> void:
	ui=owner_ui
	paths=ui.game.sky_paths
	draft=paths.settings.duplicate(true)
	title=Catalog.t("星体轨迹")
	ok_button_text=Catalog.t("应用并保存")
	dialog_hide_on_ok=false
	var scroll:=ScrollContainer.new()
	scroll.horizontal_scroll_mode=ScrollContainer.SCROLL_MODE_DISABLED
	add_child(scroll)
	var box:=VBoxContainer.new()
	scroll.add_child(ui.expand(box))
	box.add_theme_constant_override("separation",10)
	var top=ui.row(box)
	ui.label(top,"应用到",ui.DIM,14)
	target.fit_to_longest_item=false
	target.clip_text=true
	top.add_child(ui.expand(target))
	target.add_item("所有星体的默认设置")
	target.set_item_metadata(0,"")
	for id in ui.model.world_ids:
		target.add_item(ui.model.label(id)+"   ·   "+id)
		target.set_item_metadata(target.item_count-1,id)
		if ui.model.selected==id:
			target.select(target.item_count-1)
	reset=ui.button(top,"恢复默认",_reset)
	inherit.text="沿用所有星体的默认设置"
	box.add_child(inherit)
	ui.divider(box)
	ui.label(box,"向未来显示多长",ui.TEXT,15)
	var duration=ui.row(box)
	duration.add_child(ui.expand(length_field))
	length_field.placeholder_text="可填小数"
	length_field.select_all_on_focus=true
	for text in ["公转周期","天","小时","到本关终点"]:
		unit.add_item(text)
	duration.add_child(unit)
	ui.label(box,"星历采样密度",ui.TEXT,15)
	var density=ui.row(box)
	density.add_child(ui.expand(segments))
	segments.placeholder_text="正整数"
	segments.select_all_on_focus=true
	resolution.add_item("每圈段数")
	resolution.add_item("全段总数")
	density.add_child(resolution)
	var presets=ui.row(box)
	for n in [96,192,384,768,1536]:
		ui.expand(ui.button(presets,str(n),_preset.bind(n)))
	hint=ui.label(box,"",ui.CYAN,14)
	hint.custom_minimum_size=Vector2(420,74)
	hint.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	frame.text="应用后以该天体的主星为参考并取景"
	box.add_child(frame)
	usage=ui.label(box,"",ui.DIM,13)
	usage.custom_minimum_size=Vector2(420,40)
	usage.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	target.item_selected.connect(_choose)
	for field in [length_field,segments]:
		field.text_changed.connect(_changed)
	for picker in [unit,resolution]:
		picker.item_selected.connect(_changed)
	inherit.toggled.connect(_inherited)
	confirmed.connect(_apply)
	canceled.connect(queue_free)
	_select(target.selected)
	popup_centered_clamped(Vector2i(550,610),.90)


func _preset(value:int) -> void:
	segments.text=str(value)
	_changed()


func _choose(index:int) -> void:
	if not _record():
		for i in target.item_count:
			if target.get_item_metadata(i)==selected_id:
				target.select(i)
				break
		return
	_select(index)


func _select(index:int) -> void:
	selected_id=target.get_item_metadata(index)
	var individual:=selected_id!=""
	inherit.visible=individual
	inherit.set_pressed_no_signal(individual and not draft.has(selected_id))
	frame.visible=individual and ui.model.parent_body(selected_id)!=""
	frame.set_pressed_no_signal(false)
	reset.text="跟随默认" if individual else "恢复默认"
	_fill(draft.get(selected_id,draft.get("",paths.DEFAULT)))


func _fill(values:Dictionary) -> void:
	filling=true
	unit.select(int(values.unit))
	length_field.text=str(values.length)
	segments.text=str(int(values.density))
	resolution.select(1 if values.get("total",false) else 0)
	filling=false
	_describe()


func _reset() -> void:
	draft.erase(selected_id)
	_select(target.selected)


func _inherited(enabled:bool) -> void:
	if enabled:
		draft.erase(selected_id)
		_fill(draft.get("",paths.DEFAULT))
	else:
		_describe()


func _changed(_value=null) -> void:
	if filling:
		return
	if selected_id!="":
		inherit.set_pressed_no_signal(false)
	_describe()


func _values() -> Dictionary:
	var raw:=length_field.text.strip_edges()
	var size:=segments.text.strip_edges()
	var amount:=1. if unit.selected==3 else raw.to_float()
	if unit.selected!=3 and (not raw.is_valid_float() or not is_finite(amount) or amount<=0.):
		return {}
	if not size.is_valid_int() or size.to_int()<=0 or size.to_int()>9007199254740991:
		return {}
	return {"unit":unit.selected,"length":amount,"density":size.to_int(),"total":resolution.selected==1}


func _record() -> bool:
	var values:=_values()
	if values.is_empty():
		return false
	if selected_id!="" and inherit.button_pressed:
		draft.erase(selected_id)
	else:
		draft[selected_id]=values
	return true


func _describe() -> void:
	length_field.editable=unit.selected!=3
	var values:=_values()
	get_ok_button().disabled=true
	usage.text=Catalog.t("仅调整星历显示，飞船预测周期保持不变。每圈段数会随圈数增加，全段总数可控制长轨迹的开销。")
	if values.is_empty():
		hint.text=Catalog.t("长度请填正数，采样段数请填正整数。")
		return
	var cut:=0
	var total:=0.
	var rows:Array=[]
	for id in ui.model.world_ids:
		if selected_id!="" and selected_id!=id:
			continue
		var actual:Dictionary=draft.get(id,values) if selected_id=="" else values
		var curve:Dictionary=paths.plan(id,actual)
		if curve.is_empty():
			hint.text=Catalog.t("采样间隔过小，请延长跨度或降低段数。")
			return
		if curve.cut:
			cut+=1
		total+=curve.intervals
		rows.append(curve)
	if rows.is_empty():
		hint.text=Catalog.t("当前星历没有可用天体。")
		return
	get_ok_button().disabled=false
	var left:float=ui.game.max_horizon()/86400.
	if selected_id=="":
		var overrides:=0
		for id in ui.model.world_ids:
			if draft.has(id):
				overrides+=1
		hint.text=Catalog.t("剩余 %.3f 天   ·   共 %.0f 段\n%d 个星体保留单独设置，%d 条轨迹将截至终点。")%[left,total,overrides,cut]
	else:
		var item:Dictionary=rows[0]
		var parent:String=ui.model.parent_body(selected_id)
		var caption:String=Catalog.t("主星 ")+ui.model.label(parent)+Catalog.t("   ·   每圈约 %.4f 天")%(item.period/86400.) if item.bound else Catalog.t("无法估算公转周期，按剩余时间或指定时长绘制")
		hint.text=caption+Catalog.t("\n预计 %.5f 天   ·   %d 段")%[item.horizon_s/86400.,item.intervals]
		if item.cut:
			hint.text+=Catalog.t("   ·   已截至本关终点")
		if item.bound and item.cycles>0. and item.intervals/item.cycles<64.:
			hint.text+=Catalog.t("\n每圈少于 64 段，轨迹可能出现明显折角。")
		elif ui.model.sky_tracks.has(selected_id):
			var current:PackedFloat64Array=ui.model.sky_tracks[selected_id].a
			hint.text+=Catalog.t("\n当前已加载 %.5f 天   ·   %d 段")%[maxf(0.,current[-7]-ui.feed.clock)/86400.,current.size()/7-1]
	if total>100000.:
		usage.text=Catalog.t("预计 %.0f 段，加载和绘制可能较慢。可选择「全段总数」或缩短显示长度。")%total
	elif ui.model.is_ship(ui.model.reference):
		usage.text=Catalog.t("当前参考系为飞船。星体轨迹只能画到该船的预测终点，换用星体参考系可查看更长轨迹。")


func _apply() -> void:
	if not _record() or not paths.available() or not ui.game.api.paused:
		hint.text="请暂停后再应用。"
		return
	for id in ui.model.world_ids:
		if paths.plan(id,draft.get(id,draft.get("",paths.DEFAULT))).is_empty():
			hint.text=ui.model.label(id)+Catalog.t(" 的采样间隔过小，请检查显示长度和密度。")
			return
	if not paths.save(draft):
		hint.text="本机设置保存失败，原设置保持不变。"
		return
	if frame.visible and frame.button_pressed:
		var parent:String=ui.model.parent_body(selected_id)
		if ui.model.plot.rotating:
			ui.toggle_rotation()
		ui.action("reference",parent)
		ui.field.track_pair=false
		ui.field.near.frame_pair=false
		ui.field.frame_orbit(selected_id)
		var axes:=Geo.rtn(ui.feed.relative(selected_id,parent),ui.feed.relative(selected_id,parent,true))
		if axes.determinant()>.5:
			ui.field.camera=axes
	ui.field.set_context(true)
	ui.model.refresh_track()
	ui.field.refresh()
	ui.notify(Catalog.t("正在按新设置读取星历轨迹。"))
	queue_free()
