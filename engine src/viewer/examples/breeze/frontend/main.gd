extends Node
## Optional control panel for the sandbox. No automatic actions on mount.
const Ui = preload("res://styles/widgets.gd")
var api
var card: VBoxContainer
var edit: LineEdit
var status: Label


func mount(host) -> void:
	api = host
	card = Ui.card(api.panels,"恒定外力",Ui.CYAN,"breeze")
	api.locale.attach("breeze",card.get_parent())
	edit = Ui.edit(card,"4","惯性系 X 方向的力，单位 N")
	var controls := Ui.row(card)
	Ui.button(controls,"施加",apply_force,true)
	Ui.button(controls,"停止",func(): api.mod_command("breeze","stop",api.selected,[]))
	status = Ui.label(card,"请选择物体。",Ui.MUTED,13)
	api.snapshot.connect(refresh)
	refresh()


func apply_force() -> void:
	var values := Ui.values([edit])
	if not values.is_empty() and not api.body(api.selected).is_empty():
		api.mod_command("breeze","set",api.selected,values)


func refresh() -> void:
	var reading: Array = api.status("breeze")
	status.text = "%.3f N   /   %s"%[float(reading[1]),api.selected] if reading.size() >= 2 else tr("请选择物体。")


func unmount() -> void:
	var container := card.get_parent()
	api.panels.remove_child(container)
	container.queue_free()
