extends Node
## Shared presentation for optional command cards. No command is issued on mount.
const Ui = preload("res://styles/widgets.gd")

var api
var mod_id := ""
var column: VBoxContainer
var controls: VBoxContainer
var notice: Label
var state: Label
var toggle: Button
var pending := ""
var waiting_for := ""
var target := ""
var target_generation := 0
var actions: Array[Button] = []


func setup(host, key: String, title: String, tint: Color) -> void:
	api = host
	mod_id = key
	column = Ui.card(api.panels,title,tint,key)
	api.locale.attach(key,column.get_parent())
	var line := Ui.row(column)
	state = Ui.label(line,"",Ui.MUTED,13)
	state.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	state.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	state.clip_text = true
	toggle = Ui.button(line,"设置",_toggle)
	toggle.size_flags_horizontal = Control.SIZE_SHRINK_END
	controls = VBoxContainer.new()
	controls.add_theme_constant_override("separation",7)
	controls.visible = false
	column.add_child(controls)
	notice = Ui.note(column)
	for common in [toggle,state,notice]:
		common.set_translation_domain(&"orbit._viewer")
	api.locale.changed.connect(_language_changed)
	api.selection_changed.connect(_selected)
	api.snapshot.connect(_sync)
	api.timing_changed.connect(_sync)
	api.reply.connect(_reply)
	_sync()


func _language_changed(_code: String) -> void:
	_sync()


func action(line: Control, title: String, handler: Callable, primary := false) -> Button:
	var button := Ui.button(line,title,handler,primary)
	actions.append(button)
	return button


func _toggle() -> void:
	controls.visible = not controls.visible
	toggle.text = "收起" if controls.visible else "设置"
	_sync()


func _selected(_id: String) -> void:
	message("")
	target = ""
	_sync()


func message(text: String, error := false) -> void:
	notice.text = tr(text)
	notice.visible = not text.is_empty()
	notice.add_theme_color_override("font_color",Ui.ERROR if error else Ui.CYAN)


func _sync() -> void:
	var valid: bool = api.ready_state and not api.body(api.selected).is_empty()
	var readings: Array = api.status(mod_id) if valid else []
	var active := not readings.is_empty() and float(readings[0]) > .5
	var caption := state.tr("已启用") if active else state.tr("待命")
	if not pending.is_empty():
		caption = state.tr("等待回执")
	state.text = caption + "   ·   " + str(api.selected) if valid else "请先选择物体"
	state.add_theme_color_override("font_color",Ui.CYAN if active else Ui.MUTED)
	for b in actions:
		b.disabled = not valid or not pending.is_empty()
	refresh()


func refresh() -> void:
	pass


func submit(verb: String, args: Array) -> void:
	if not pending.is_empty() or not api.ready_state:
		return
	var body: Dictionary = api.body(api.selected)
	if body.is_empty():
		message("请选择一个物体。",true)
		return
	target = api.selected
	target_generation = int(body.generation)
	waiting_for = verb
	pending = api.mod_command(mod_id,verb,target,args)
	message("请求未发送，请检查连接。" if pending.is_empty() else "",true)
	_sync()


func _reply(packet: Dictionary) -> void:
	if pending.is_empty() or str(packet.get("request_id","")) != pending:
		return
	pending = ""
	if target == api.selected and int(api.body(target).get("generation",-1)) == target_generation:
		if packet.get("ok",false):
			accepted(waiting_for,packet.get("result",[]))
		else:
			message("后端拒绝了请求，请检查参数和物体属性。",true)
	_sync()


func accepted(_verb: String, _values: Array) -> void:
	message("设置已提交，下一次推进时生效。")


func unmount() -> void:
	if is_instance_valid(column):
		var panel := column.get_parent()
		panel.get_parent().remove_child(panel)
		panel.queue_free()
