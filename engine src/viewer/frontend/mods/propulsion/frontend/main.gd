extends "res://styles/panel.gd"

var values := []
var preview: Button
var confirm: Button
var token := 0.
var stamp := {}
var requested := {}


func mount(host) -> void:
	setup(host,"propulsion","变质量推进",Ui.CYAN)
	values = Ui.fields(controls,"惯性系推力   X / Y / Z   ·   N",[0,120,0],["Fx","Fy","Fz"])
	values.append_array(Ui.fields(controls,"比冲 s   /   干质量 kg   /   时长 s",[300,800,4],["比冲","干质量","持续时间"]))
	for field in values:
		field.text_changed.connect(func(_value): _invalidate())
	var line := Ui.row(controls)
	preview = action(line,"预算预览",_preview,true)
	confirm = action(line,"确认点火",_confirm,true)
	action(line,"停止",_stop)
	_sync()


func _basis() -> Dictionary:
	return {"id":api.selected,"generation":api.body(api.selected).get("generation",-1),
		"epoch":api.time_s,"revision":api.header.get("context_revision",-1)}


func _invalidate() -> void:
	token = 0.
	stamp.clear()
	requested.clear()
	message("")
	refresh()


func refresh() -> void:
	if not is_instance_valid(preview):
		return
	if token > 0. and (not api.paused or stamp != _basis()):
		token = 0.
		message(tr("状态已变化，请重新预览。"),true)
	confirm.visible = token > 0.
	preview.visible = not confirm.visible
	preview.text = tr("预算预览") if api.paused else tr("先暂停再预览")
	var fixed := float(api.body(api.selected).get("m",0.)) > 0.
	if fixed:
		preview.text = tr("引力源质量固定")
	preview.disabled = fixed or not api.paused or not pending.is_empty() or not api.ready_state or api.body(api.selected).is_empty()


func _preview() -> void:
	var params := Ui.values(values)
	if params.is_empty() or params[3] <= 0 or params[4] <= 0 or params[5] <= 0:
		message("请输入有效参数，比冲、干质量和时长必须为正。",true)
		return
	requested = _basis()
	submit("preview",params)


func _confirm() -> void:
	if token <= 0. or stamp != _basis() or not api.paused:
		_invalidate()
		return
	var current := token
	_invalidate()
	submit("confirm",[current,1.])


func _stop() -> void:
	_invalidate()
	submit("stop",[])


func accepted(verb: String, result: Array) -> void:
	if verb == "preview":
		if result.size() < 2 or requested != _basis() or not api.paused:
			message("本次预览已失效。",true)
			return
		stamp = requested.duplicate()
		token = float(result[0])
		message(tr("预计结束质量 %.4f kg。确认后在下次推进时点火。")%float(result[1]))
	elif verb == "confirm":
		message("已确认。按运行或步进开始执行。")
	else:
		message("停止指令已提交。")
