extends VBoxContainer
## A choice is local to the planner. It does not change a session role.
signal chosen(id: String)
signal canceled
const Solar = preload("res://flight/solar.gd")
const PAGE_SIZE := 8
var search := LineEdit.new()
var title := Label.new()
var count := Label.new()
var back := Button.new()
var forward := Button.new()
var rows: Array[Button] = []
var candidates := []
var filtered := []
var page := 0


static func name_for(feed, id: String) -> String:
	var name_: String = feed.bodies.get(id,{}).get("id",id)
	return id if name_==id else id+"  ·  "+name_


static func primary_for(feed, id: String) -> String:
	return str(feed.bodies.get(id,{}).get("tags",{}).get("primary",""))


static func primary_name(id: String) -> String:
	return Solar.NAMES.get(id,id)


func _init() -> void:
	var top := HBoxContainer.new()
	add_child(top)
	top.add_child(title)
	title.size_flags_horizontal = SIZE_EXPAND_FILL
	title.clip_text = true
	var cancel := Button.new()
	cancel.text = "返回选窗"
	cancel.pressed.connect(func(): canceled.emit())
	top.add_child(cancel)
	search.placeholder_text = "搜索船号、名称或主星，回车选择唯一结果"
	search.clear_button_enabled = true
	search.text_changed.connect(_filter)
	search.text_submitted.connect(_accept)
	add_child(search)
	for i in PAGE_SIZE:
		var button := Button.new()
		button.alignment = HORIZONTAL_ALIGNMENT_LEFT
		button.clip_text = true
		button.pressed.connect(func(): chosen.emit(filtered[page*PAGE_SIZE+i].id))
		rows.append(button)
		add_child(button)
	var pages := HBoxContainer.new()
	add_child(pages)
	back.text = "上一页"
	forward.text = "下一页"
	back.pressed.connect(func(): _page(page-1))
	forward.pressed.connect(func(): _page(page+1))
	pages.add_child(back)
	pages.add_child(count)
	count.size_flags_horizontal = SIZE_EXPAND_FILL
	count.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	pages.add_child(forward)


func open(feed, pilot: String, choose_target: bool) -> void:
	var primary := primary_for(feed,pilot)
	title.text = "本船 %s    →    选择目标    /    %s轨道"%[pilot,primary_name(primary)] if choose_target else "选择本船    /    只用于规划"
	candidates.clear()
	for id in feed.info.get("maneuver_capabilities",{}).get("target_ids",[]):
		if not feed.bodies.has(id):
			continue
		var body := primary_for(feed,id)
		if choose_target and (id==pilot or body!=primary):
			continue
		var label := name_for(feed,id)+"       /       "+primary_name(body)
		candidates.append({"id":id,"title":label,"key":(label+" "+body).to_lower()})
	search.clear()
	_filter("")
	show()
	search.grab_focus()


func _filter(text: String) -> void:
	var query := text.strip_edges().to_lower()
	filtered = candidates if query.is_empty() else candidates.filter(func(row): return query in row.key)
	_page(0)


func _accept(text: String) -> void:
	var query := text.strip_edges().to_lower()
	for row in filtered:
		if filtered.size()==1 or row.id.to_lower()==query:
			chosen.emit(row.id)
			return


func _page(index: int) -> void:
	page = clampi(index,0,maxi(0,(filtered.size()-1)/PAGE_SIZE))
	var start := page*PAGE_SIZE
	var stop := mini(filtered.size(),start+PAGE_SIZE)
	for i in PAGE_SIZE:
		rows[i].visible = start+i<stop
		if rows[i].visible:
			rows[i].text = filtered[start+i].title
			rows[i].tooltip_text = rows[i].text
	back.disabled = page==0
	forward.disabled = stop>=filtered.size()
	count.text = "%d–%d / %d 艘"%[start+1,stop,filtered.size()]
	if filtered.is_empty():
		count.text = "没有可选航天器，请返回选窗" if candidates.is_empty() else "没有匹配的航天器"
