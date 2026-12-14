extends ConfirmationDialog
## Validate the structure needed by the editor. The producer authorizes the
## physics, coverage and revision of every plan before it can be confirmed.
var text := TextEdit.new()
var error := Label.new()
var apply_document: Callable
var edit_revision := -1


func _ready() -> void:
	title = "高级编辑 · 机动计划 JSON"
	ok_button_text = "替换草稿"
	cancel_button_text = "取消"
	dialog_hide_on_ok = false
	var box := VBoxContainer.new()
	add_child(box)
	var hint := Label.new()
	hint.text = "粘贴完整计划。保留节点 ID，计划 ID 与版本由保存或修订操作分配。\n仅替换草稿，运行时会在完整预览时核验。"
	box.add_child(hint)
	text.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(text)
	error.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	error.add_theme_color_override("font_color",Color("#ff946d"))
	box.add_child(error)
	confirmed.connect(_apply)


func edit(plan: Dictionary, revision: int, apply: Callable) -> void:
	edit_revision = revision
	apply_document = apply
	text.text = JSON.stringify(plan,"  ",true,true)
	error.text = ""
	popup_centered_clamped(Vector2i(740,620))


func _apply() -> void:
	var parser := JSON.new()
	if parser.parse(text.text)!=OK:
		error.text = "第 %d 行 · %s"%[parser.get_error_line()+1,parser.get_error_message()]
		return
	if not parser.data is Dictionary:
		error.text = "请输入完整的计划对象"
		return
	error.text = apply_document.call(parser.data,edit_revision)
	if error.text.is_empty():
		hide()


static func number(value) -> bool:
	return (value is float or value is int) and is_finite(value)


static func vector(value) -> bool:
	return value is Array and value.size()==3 and value.all(number)


static func curve(keys, duration: float, direction: bool) -> bool:
	if not keys is Array or keys.size()<2 or keys.size()>256:
		return false
	var previous := -1.
	for key in keys:
		if not key is Dictionary or not number(key.get("t_s")) or key.t_s<=previous:
			return false
		if direction:
			if not vector(key.get("vector")):
				return false
		elif not number(key.get("thrust_n")) or key.thrust_n<0.:
			return false
		previous = key.t_s
	return keys[0].t_s==0. and previous==duration


static func validate(plan: Dictionary, pilot: String, frame: String, bodies: Array) -> String:
	if plan.get("body_id")!=pilot or plan.get("scene_frame","simulation_inertial")!=frame:
		return "操控船或坐标系不匹配，已保留草稿"
	if (plan.get("schema") not in ["the_orbit_game.maneuver-plan.v1","cde2.maneuver-plan.v1"] or not plan.get("name","") is String
			or not plan.get("segments") is Array or plan.segments.is_empty() or plan.segments.size()>128):
		return "请提供 v1 计划和 1 至 128 个节点"
	var ids := {}
	var end := 0.
	for node in plan.segments:
		if (not node is Dictionary or not node.get("id") is String or node.id.is_empty() or ids.has(node.id)
				or node.get("kind") not in ["impulse","burn"] or not node.get("direction") is Dictionary):
			return "节点需要唯一 ID、类型和方向"
		ids[node.id] = true
		node.merge({"start_s":0.,"duration_s":0.,"delta_v_m_s":0.})
		if (not number(node.start_s) or node.start_s<end or not number(node.duration_s)
				or not number(node.delta_v_m_s) or node.delta_v_m_s<0.
				or not number(node.get("isp_s")) or node.isp_s<=0.):
			return node.id+" · 请检查时序、Δv 和比冲"
		end = node.start_s+node.duration_s
		var d: Dictionary = node.direction
		var basis: String = str(d.get("frame","inertial"))
		if (basis not in ["inertial","RTN","VNB"] or (basis!="inertial" and
				(d.get("reference_body_id") not in bodies or d.reference_body_id==pilot))):
			return node.id+" · 轨道参考系无效"
		if node.kind=="burn":
			if node.duration_s<=0. or not curve(node.get("thrust_curve"),node.duration_s,false):
				return node.id+" · 推力曲线须从零递增至关机时刻"
		elif node.duration_s!=0.:
			return node.id+" · 脉冲持续时间须为零"
		match d.get("mode"):
			"frame","vector":
				if (basis=="inertial")!=(d.mode=="vector") or not vector(d.get("vector")):
					return node.id+" · 方向分量或参考系无效"
			"curve":
				if not curve(d.get("keys"),node.duration_s,true):
					return node.id+" · 方向曲线无效"
			"target":
				if basis!="inertial" or not vector(d.get("point_m")):
					return node.id+" · 目标点无效"
			_:
				return node.id+" · 未知方向模式"
	return ""


static func needs_json(node: Dictionary) -> bool:
	return (node.direction.mode not in ["frame","vector"] or node.direction.get("frame")=="VNB"
			or (node.kind=="burn" and node.thrust_curve.size()!=2))
