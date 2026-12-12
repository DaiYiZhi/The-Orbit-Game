extends RefCounted
## Durable files are templates. A live revision has a separate identity and clock.
var editor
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


func reset() -> void:
	name = ""
	request_id = ""
	revision_of = {}
	delay = 0.
	abort_basis = {}
	abort_prompt.hide()


func active() -> Dictionary:
	var craft: Dictionary = editor.feed.craft_status.get(editor.pilot,{})
	return craft if craft.get("status","") in ["running","scheduled"] else {}


func identity() -> Dictionary:
	var craft := active()
	if craft.is_empty():
		return {}
	return {"body_id":editor.pilot,"plan_id":craft.plan.id,"revision":int(craft.plan.revision)}


func render(parent: Control) -> void:
	var line: HBoxContainer = editor._row(parent)
	var title := LineEdit.new()
	title.placeholder_text = "计划名称"
	title.max_length = 120
	title.text = name
	title.text_changed.connect(func(text): name = text)
	line.add_child(editor._fill(title))
	editor._button(line,"保存副本",save_copy)
	editor._button(line,"读取列表",func(): send("maneuver.list"))
	plans = OptionButton.new()
	plans.fit_to_longest_item = false
	plans.clip_text = true
	plans.add_item("已保存的计划")
	plans.item_selected.connect(func(i):
		if i > 0:
			send("maneuver.load",{"plan_id":plans.get_item_metadata(i)})
			plans.select(0))
	line.add_child(editor._fill(plans))
	var craft := active()
	if craft.is_empty():
		return
	var actions: HBoxContainer = editor._row(parent)
	editor._write(actions,("已排程  r%d" if craft.status=="scheduled" else "执行中  r%d") % int(craft.plan.revision),editor.BLUE)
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
	if editor.feed.frame.get("pilot") != editor.pilot:
		editor._note("请先接管该航天器")
		return
	fields.body_id = editor.pilot
	requested_edit = editor.revision
	request_id = editor.feed.command(action,fields)
	editor._note("正在访问计划库…" if request_id else "连接不可用")


func make_plan(copy := false) -> Dictionary:
	var updating := not copy and not revision_of.is_empty()
	var key := "flight-%d-%d" % [int(Time.get_unix_time_from_system()*1000000),randi()]
	return {"schema":"cde2.maneuver-plan.v1","id":revision_of.plan_id if updating else key,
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
	if requested_edit != editor.revision or editor.quick or not editor.visible or editor.feed.frame.get("pilot") != editor.pilot:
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


func load_draft(plan: Dictionary) -> void:
	if plan.body_id != editor.pilot or plan.scene_frame != editor.feed.info.maneuver_capabilities.scene_frame:
		editor._note("操控船或坐标系不匹配，已保留草稿")
		return
	for node in plan.segments:
		var direction: Dictionary = node.direction
		if (direction.mode not in ["frame","vector"] or
				(direction.mode == "frame" and (direction.frame != "RTN" or direction.reference_body_id not in editor.feed.order))
				or node.kind not in ["burn","impulse"] or (node.kind == "burn" and node.thrust_curve.size()!=2)):
			editor._note("计划含当前编辑器不支持的方向、参考体或推力曲线，已保留草稿")
			return
	editor._invalidate()
	reset()
	editor.nodes = plan.segments.duplicate(true)
	name = plan.name
	editor.focus_index = 0
	editor._show_draft()
	editor._note("已载入草稿 · 需重新预览并确认")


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
	abort_basis = identity()
	if abort_basis.is_empty():
		return
	abort_basis.merge(editor.feed.request_basis())
	abort_prompt.dialog_text = "%s · %s  r%d\n中止剩余节点和待生效修订，已消耗燃料与执行历史保留。" % [
			editor.pilot,abort_basis.plan_id,abort_basis.revision]
	abort_prompt.popup_centered()


func confirm_abort() -> void:
	var current := identity()
	current.merge(editor.feed.request_basis())
	if (abort_basis.is_empty() or abort_basis != current or not editor.feed.timing.get("paused",false)
			or editor.feed.frame.get("pilot") != editor.pilot or not editor.commit_id.is_empty()):
		editor._note("执行状态已变化，请重新核对")
		return
	editor._invalidate()
	current.confirmed = true
	editor.commit_id = editor.feed.command("maneuver.abort",current)
	abort_basis = {}
	editor._note("等待中止回执" if not editor.commit_id.is_empty() else "连接不可用")
