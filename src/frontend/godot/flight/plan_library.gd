extends RefCounted
## Durable files are templates. A live revision has a separate identity and clock.
const Document = preload("res://flight/plan_document.gd")
var editor
var document := Document.new()
var request_id := ""
var requested_edit := -1
var name := ""
var revision_of := {}
var delay := 0.
var plans: OptionButton
var abort_prompt := ConfirmationDialog.new()
var abort_basis := {}


func setup(panel) -> void:
	editor = panel
	abort_prompt.title = "确认中止机动"
	abort_prompt.ok_button_text = "中止剩余机动"
	abort_prompt.cancel_button_text = "保留计划"
	abort_prompt.confirmed.connect(confirm_abort)
	panel.add_child(abort_prompt)
	panel.add_child(document)


func reset() -> void:
	name = ""
	request_id = ""
	revision_of = {}
	delay = 0.
	abort_basis = {}
	abort_prompt.hide()
	document.hide()


func active() -> Dictionary:
	var craft: Dictionary = editor.feed.craft_status.get(editor.pilot,{})
	return craft if craft.get("status","") in ["running","scheduled"] or craft.get("pending_revision")!=null else {}


func identity() -> Dictionary:
	var craft := active()
	if craft.is_empty():
		return {}
	return {"body_id":editor.pilot,"plan_id":craft.plan.id,"revision":int(craft.plan.revision)}


func signature() -> Array:
	var craft := active()
	return [identity(),craft.get("pending_revision"),craft.get("status")]


func abort_request() -> Dictionary:
	var basis := identity()
	if not basis.is_empty():
		basis.merge(editor.feed.request_basis())
		if active().get("pending_revision")!=null:
			basis.pending_revision=int(active().pending_revision)
		var revision = active().get("entity_revision")
		if revision!=null:
			basis.expected_revision = int(revision)
	return basis


func render(parent: Control) -> void:
	var line: HBoxContainer = editor._row(parent)
	var title := LineEdit.new()
	title.placeholder_text = "计划名称"
	title.max_length = 200
	title.text = name
	title.text_changed.connect(func(text): name = text)
	line.add_child(editor._fill(title))
	editor._button(line,"高级 JSON",edit_document)
	editor._button(line,"保存副本",save_copy)
	editor._button(line,"读取列表",func(): send("maneuver.list"))
	plans = OptionButton.new()
	plans.fit_to_longest_item = false
	plans.clip_text = true
	plans.add_item("计划库")
	plans.item_selected.connect(func(i):
		if i > 0:
			send("maneuver.load",{"plan_id":plans.get_item_metadata(i)})
			plans.select(0))
	line.add_child(editor._fill(plans))
	var craft := active()
	if craft.is_empty():
		return
	var actions: HBoxContainer = editor._row(parent)
	var state:String={"scheduled":"已排程","running":"执行中","completed":"已完成"}.get(craft.status,"已结束")
	editor._write(actions,"%s  r%d"%[state,int(craft.plan.revision)],editor.BLUE)
	if craft.get("pending_revision") != null:
		editor._write(actions,"等待 r%d 生效"%int(craft.pending_revision))
	elif revision_of.is_empty():
		editor._button(actions,"用草稿修订后续机动",begin_update)
	else:
		editor._write(actions,"延后生效 s")
		editor._numeric_input(actions,"delay",delay,edit_boundary)
		editor._button(actions,"退出修订",end_update)
	editor._button(actions,"中止…",ask_abort)


func send(action: String, fields := {}) -> void:
	if editor.controlled_pilot() != editor.pilot:
		editor._note("请先接管该航天器")
		return
	fields.body_id = editor.pilot
	requested_edit = editor.revision
	request_id = editor.feed.command(action,fields)
	editor._note("正在访问计划库…" if request_id else "连接不可用")


func make_plan(copy := false) -> Dictionary:
	var updating := not copy and not revision_of.is_empty()
	var key := "flight-%d-%d" % [int(Time.get_unix_time_from_system()*1000000),randi()]
	return {"schema":"the_orbit_game.maneuver-plan.v1","id":revision_of.plan_id if updating else key,
			"body_id":editor.pilot,"scene_frame":editor.feed.info.maneuver_capabilities.scene_frame,
			"revision":revision_of.revision+1 if updating else 1,
			"name":name.strip_edges() if not name.strip_edges().is_empty() else "Godot · "+editor.pilot,
			"segments":editor.nodes.duplicate(true)}


func save_copy() -> void:
	if editor.valid_nodes():
		send("maneuver.save",{"plan":make_plan(true)})


func receive(packet: Dictionary) -> void:
	request_id = ""
	if not packet.get("ok",false):
		editor._note(str(packet.get("error","访问计划库失败")))
		return
	if packet.has("saved"):
		editor._note("已保存副本 · "+str(packet.saved.name))
		return
	if requested_edit != editor.revision or editor.quick or not editor.visible or editor.controlled_pilot() != editor.pilot:
		editor._note("草稿或操控船已变化，请重新读取")
		return
	if packet.has("plans"):
		if not is_instance_valid(plans):
			return
		plans.clear()
		plans.add_item("选择计划载入草稿")
		for entry in packet.plans:
			plans.add_item("%s · %s" % [entry.name,entry.id])
			plans.set_item_metadata(plans.item_count-1,entry.id)
		editor._note("读取到 %d 份计划 · 选择后替换当前草稿" % packet.plans.size())
	elif packet.has("plan"):
		load_draft(packet.plan)


func edit_document() -> void:
	document.edit(make_plan(),editor.revision,apply_document)


func advanced() -> bool:
	return editor.nodes.any(Document.needs_json)


func load_draft(plan: Dictionary) -> void:
	var error := apply_document(plan,editor.revision,true)
	if not error.is_empty():
		editor._note(error)


func apply_document(plan: Dictionary, revision: int, from_library := false) -> String:
	if revision!=editor.revision or not editor.visible or editor.controlled_pilot()!=editor.pilot:
		return "上下文或草稿已变化，请重新打开"
	plan = plan.duplicate(true)
	var error := Document.validate(plan,editor.pilot,editor.feed.info.maneuver_capabilities.scene_frame,editor.feed.order)
	if not error.is_empty():
		return error
	editor._invalidate()
	if from_library:
		reset()
	editor.nodes = plan.segments
	name = plan.get("name","")
	editor.focus_index = 0
	editor._show_draft()
	editor._note("已载入草稿 · 需重新预览并确认")
	return ""


func begin_update() -> void:
	if active().get("pending_revision") != null or not editor.feed.timing.get("paused",false):
		editor._note("请先暂停，等待已提交的修订生效")
		return
	editor._invalidate()
	revision_of = identity()
	delay = 10.
	editor._show_draft()
	editor._note("节点偏移从生效时刻起算，届时替换全部剩余机动")


func end_update() -> void:
	editor._invalidate()
	revision_of = {}
	delay = 0.
	editor._show_draft()


func edit_boundary() -> void:
	editor._invalidate()
	delay = editor._num("delay")
	if not advanced():
		for i in editor.nodes.size():
			editor._update_summary(i)
	editor.handles_changed.emit()


func ready() -> bool:
	if revision_of.is_empty():
		if active().is_empty():
			return true
		editor._note("当前已有机动，请选择修订或中止")
		return false
	if revision_of != identity() or active().get("pending_revision") != null:
		editor._note("执行计划已改变，请重新选择修订")
		return false
	if not is_finite(delay) or delay <= 0. or editor.feed.clock+delay <= editor.feed.clock:
		editor._note("修订需要未来生效时刻")
		return false
	return true


func ask_abort() -> void:
	if not editor.feed.timing.get("paused",false) or not editor.commit_id.is_empty():
		editor._note("请暂停后再中止机动")
		return
	abort_basis = abort_request()
	if abort_basis.is_empty():
		return
	abort_prompt.dialog_text = "%s · %s  r%d\n中止剩余节点和待生效修订，已消耗燃料与执行历史保留。" % [
			editor.pilot,abort_basis.plan_id,abort_basis.revision]
	abort_prompt.popup_centered()


func confirm_abort() -> void:
	var current := abort_request()
	if (abort_basis.is_empty() or abort_basis != current or not editor.feed.timing.get("paused",false)
			or editor.controlled_pilot() != editor.pilot or not editor.commit_id.is_empty()):
		editor._note("执行状态已变化，请重新核对")
		return
	editor._invalidate()
	current.confirmed = true
	editor.commit_id = editor.feed.command("maneuver.abort",current)
	abort_basis = {}
	editor._note("等待中止回执" if not editor.commit_id.is_empty() else "连接不可用")
