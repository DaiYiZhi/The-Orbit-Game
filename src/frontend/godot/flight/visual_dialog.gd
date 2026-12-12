extends ConfirmationDialog
## The stream owns these display hints. Preserve geometry and orientation.
var ui
var anchor: String
var body: String
var marker := ColorPickerButton.new()
var trajectory := ColorPickerButton.new()
var diameter := SpinBox.new()


func setup(window, id: String) -> void:
	ui = window
	anchor = ui.model.instance
	body = id
	title = "共享实况 · "+ui.model.label(id)
	ok_button_text = "应用"
	cancel_button_text = "取消"
	var box := VBoxContainer.new()
	add_child(box)
	var controls := [marker,trajectory,diameter]
	for i in controls.size():
		var line = ui.row(box)
		ui.expand(ui.label(line,["对象标记","预测轨迹","标记直径 / px"][i]))
		controls[i].custom_minimum_size.x = 120
		line.add_child(controls[i])
	marker.edit_alpha = false
	marker.color = ui.model.visual_color(id,"geometry_color",ui.CYAN)
	trajectory.edit_alpha = false
	trajectory.color = ui.model.visual_color(id,"orbit_color",ui.CYAN)
	diameter.min_value = 4
	diameter.max_value = 96
	diameter.value = ui.feed.bodies[id].get("visual",{}).get("icon_size_px",5)
	ui.label(box,"只更改显示，不改变物理半径或姿态。",ui.DIM,13)
	confirmed.connect(apply_changes)
	confirmed.connect(queue_free)
	canceled.connect(queue_free)
	ui.feed.lost.connect(queue_free)


func packet() -> Dictionary:
	var metadata: Dictionary = ui.feed.bodies[body]
	var visual: Dictionary = metadata.get("visual",{}).duplicate(true)
	visual.geometry_color = "#"+marker.color.to_html(false)
	visual.orbit_color = "#"+trajectory.color.to_html(false)
	visual.icon_size_px = diameter.value
	return {"idx":int(metadata.idx),"source_index":int(metadata.idx),"body_id":body,"visual":visual}


func apply_changes() -> void:
	if anchor!=ui.model.instance or not ui.feed.ready or not ui.feed.bodies.has(body):
		ui.notify("实况已变化，请重新选择对象")
		return
	if ui.feed.command("set_visual",packet()).is_empty():
		ui.notify("连接不可用")
