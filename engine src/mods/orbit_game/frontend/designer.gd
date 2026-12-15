extends Control
## In-menu numerical design and inspection. The only mesh sources are the
## three immutable, self-contained GLBs shipped in the game package.
const Ui = preload("res://styles/widgets.gd")
const DIGESTS := {
	"flight":"eb23ad5e53ad09d0b9c4b0c9bdccb782ee5ab1f36393b993c70fcbadcd64227d",
	"ferry":"38053ea3654866a312a49d43ee927f84bb6f9bf74e6e11ef617ebe8a6e733e83",
	"ferry-twin":"f9a9d7f78308ef8c30dc7ed3192eb6b5f36aab1d378c6475391e685c6c5fd944",
}
const TITLES := ["干质量","推进剂","比冲","额定推力","碰撞半径"]
const UNITS := ["kg","kg","s","N","m"]
const MINIMUM := [1.,0.,1.,1.,.01]
const MAXIMUM := [1e9,1e9,1e6,1e10,1e4]
const GRAVITY := 9.80665
const FEATURES := {
	"flight":"标准船体   /   场景可配 A1 接口",
	"ferry":"渡舟单舱   /   载荷沿纵轴分布",
	"ferry-twin":"渡舟双舱   /   先用前舱，再用后舱",
}

var hangar
var picker := OptionButton.new()
var reference := OptionButton.new()
var fields: Array[LineEdit] = []
var model_root: Node3D
var _templates: Array[Dictionary] = []
var _input_refs: Array[Label] = []
var _metrics: Array[Label] = []
var _comparison: Array[Label] = []
var _title: Label
var _feature: Label
var _status: Label
var _dimensions: Label
var _warning: Label
var _total: Label
var _ratio: Label
var _meter := ProgressBar.new()
var _preview := Control.new()
var _view := SubViewport.new()
var _camera := Camera3D.new()
var _pivot := Node3D.new()
var _radius := 1.
var _yaw := -.82
var _pitch := .36
var _zoom := 1.
var _model_id := ""
var _accept_button: Button
var _save_button: Button
var _card := PanelContainer.new()
var _before: Dictionary
var _dragging := false


func setup(parent_menu) -> void:
	hangar = parent_menu
	hide()
	theme = Ui.build_theme()
	mouse_filter = Control.MOUSE_FILTER_STOP
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var shade := ColorRect.new()
	shade.color = Color("#030b16ed")
	add_child(shade)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var center := CenterContainer.new()
	add_child(center)
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.add_child(_card)
	_card.add_theme_stylebox_override("panel",Ui.box(Color("#0e1b2c"),Color("#46617b"),20,24))
	var layout := _column(_card,15)
	var heading := Ui.row(layout,16)
	Ui.label(heading,"船型设计器",Ui.INK,25)
	Ui.label(heading,"SHIP DESIGN   /   01",Ui.CYAN,13).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	Ui.button(heading,"返回任务   Esc",cancel).size_flags_horizontal = Control.SIZE_SHRINK_END
	layout.add_child(HSeparator.new())
	var main := Ui.row(layout,24)
	main.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_build_preview(_column(main,12))
	_build_editor(main)
	layout.add_child(HSeparator.new())
	var actions := Ui.row(layout,10)
	_status = Ui.label(actions,"",Ui.MUTED,13)
	_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status.clip_text = true
	Ui.button(actions,"读取船型",_load_design).size_flags_horizontal = Control.SIZE_SHRINK_END
	_save_button = Ui.button(actions,"保存本地船型",_save_design)
	_save_button.size_flags_horizontal = Control.SIZE_SHRINK_END
	_accept_button = Ui.button(actions,"用于本次任务   →",apply_design,true)
	_accept_button.size_flags_horizontal = Control.SIZE_SHRINK_END
	_accept_button.custom_minimum_size = Vector2(170.,43.)
	resized.connect(_layout)
	_layout()


func _column(parent: Control,gap: int) -> VBoxContainer:
	var column := VBoxContainer.new()
	column.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	column.add_theme_constant_override("separation",gap)
	parent.add_child(column)
	return column


func _layout() -> void:
	_card.custom_minimum_size = Vector2(clampf(size.x-54.,830.,1210.),clampf(size.y-58.,495.,785.))


func _build_preview(column: VBoxContainer) -> void:
	var title_line := Ui.row(column)
	_title = Ui.label(title_line,"",Ui.INK,19)
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title.clip_text = true
	Ui.label(title_line,"3D   /   正交视图",Ui.BLUE,13)
	_feature = Ui.label(column,"",Ui.MUTED,14)
	_preview.custom_minimum_size = Vector2(290.,178.)
	_preview.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_preview.clip_contents = true
	_preview.mouse_filter = Control.MOUSE_FILTER_STOP
	_preview.mouse_default_cursor_shape = Control.CURSOR_MOVE
	column.add_child(_preview)
	_preview.draw.connect(_draw_grid)
	_preview.resized.connect(_present)
	_preview.gui_input.connect(_orbit)
	_preview.mouse_exited.connect(func(): _dragging=false)
	var container := SubViewportContainer.new()
	container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	container.stretch = true
	_preview.add_child(container)
	container.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_view.own_world_3d = true
	_view.transparent_bg = true
	_view.msaa_3d = Viewport.MSAA_2X
	_view.render_target_update_mode = SubViewport.UPDATE_DISABLED
	_view.handle_input_locally = false
	container.add_child(_view)
	_view.add_child(_pivot)
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.near = .02
	_camera.far = 500.
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color("#091524")
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color("#bfdbf9")
	environment.ambient_light_energy = .51
	_camera.environment = environment
	_view.add_child(_camera)
	_camera.current = true
	_light(Vector3(-47.,-42.,0.),Color("#fff1da"),1.95)
	_light(Vector3(23.,-143.,0.),Color("#8fdbff"),1.45)
	_light(Vector3(-14.,98.,0.),Color("#c3e0ff"),.72)
	_warning = Ui.label(_preview,"",Ui.AMBER,14)
	_warning.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_warning.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_warning.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_warning.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	var controls := Ui.row(column)
	Ui.button(controls,"立体",_reset_view)
	Ui.button(controls,"侧面",_view_from.bind(PI*.5,0.))
	Ui.button(controls,"俯视",_view_from.bind(0.,PI*.5-.0001))
	Ui.button(controls,"船首",_view_from.bind(0.,0.))
	_dimensions = Ui.label(column,"",Ui.MUTED,13)
	_dimensions.clip_text = true
	Ui.label(column,"拖动旋转   ·   滚轮缩放   ·   双击复位",Ui.BLUE,13)


func _light(angles: Vector3,tint: Color,energy: float) -> void:
	var light := DirectionalLight3D.new()
	light.rotation_degrees = angles
	light.light_color = tint
	light.light_energy = energy
	_view.add_child(light)


func _build_editor(parent: Control) -> void:
	var scroll := ScrollContainer.new()
	scroll.custom_minimum_size.x = 410.
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_stretch_ratio = .87
	parent.add_child(scroll)
	var column := _column(scroll,11)
	var presets := Ui.row(column,12)
	for option in [picker,reference]:
		var group := _column(presets,5)
		Ui.label(group,"设计模板" if option==picker else "对照船型",Ui.MUTED,13)
		option.fit_to_longest_item = false
		option.clip_text = true
		option.custom_minimum_size.y = 39
		group.add_child(option)
	picker.item_selected.connect(_choose)
	reference.item_selected.connect(func(_index): _changed(""))
	var table := GridContainer.new()
	table.columns = 3
	table.add_theme_constant_override("v_separation",6)
	table.add_theme_constant_override("h_separation",16)
	column.add_child(table)
	Ui.label(table,"参数",Ui.MUTED,13)
	Ui.label(table,"当前设计",Ui.CYAN,13)
	Ui.label(table,"对照值",Ui.BLUE,13).horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	for i in TITLES.size():
		var label_text := "%s   %s"%[TITLES[i],UNITS[i]]
		Ui.label(table,label_text,Ui.INK,14).custom_minimum_size.x = 110.
		var field := Ui.edit(table,"",label_text)
		field.alignment = HORIZONTAL_ALIGNMENT_RIGHT
		field.max_length = 24
		field.text_changed.connect(_changed)
		fields.append(field)
		var sample := Ui.label(table,"",Ui.BLUE,14)
		sample.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		sample.custom_minimum_size.x = 102.
		_input_refs.append(sample)
	var buttons := Ui.row(column)
	Ui.button(buttons,"恢复设计模板",_reset_design)
	Ui.button(buttons,"复制对照值",_copy_reference)
	var mass := Ui.row(column)
	_total = Ui.label(mass,"",Ui.INK,14)
	_total.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_ratio = Ui.label(mass,"",Ui.CYAN,14)
	_meter.show_percentage = false
	_meter.custom_minimum_size.y = 7
	_meter.add_theme_stylebox_override("background",Ui.box(Color("#41678b"),Color.TRANSPARENT,4,0))
	_meter.add_theme_stylebox_override("fill",Ui.box(Ui.CYAN,Color.TRANSPARENT,4,0))
	column.add_child(_meter)
	var results := GridContainer.new()
	results.columns = 3
	results.add_theme_constant_override("h_separation",12)
	results.add_theme_constant_override("v_separation",5)
	column.add_child(results)
	for title in ["理想 Δv   m/s","满推时长   s","初始加速度   m/s²","流量   kg/s"]:
		Ui.label(results,title,Ui.MUTED,14).custom_minimum_size.x = 125.
		var estimate := Ui.label(results,"",Ui.CYAN,16)
		estimate.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		estimate.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_metrics.append(estimate)
		var other := Ui.label(results,"",Ui.BLUE,14)
		other.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		other.custom_minimum_size.x = 102.
		_comparison.append(other)
	var note := Ui.label(column,"按真空恒定比冲和额定推力估算。半径只影响物理碰撞，预览模型保持原尺寸。",Ui.MUTED,12)
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART


func _draw_grid() -> void:
	var extent := _preview.size
	_preview.draw_rect(Rect2(Vector2.ZERO,extent),Ui.WELL)
	var middle := extent*.5
	var step := clampf(extent.x/14.,21.,47.)
	var grid := Color("#183047")
	for i in range(-ceili(middle.x/step),ceili(middle.x/step)+1):
		var x := middle.x+i*step
		_preview.draw_line(Vector2(x,0.),Vector2(x,extent.y),grid,1.)
	for i in range(-ceili(middle.y/step),ceili(middle.y/step)+1):
		var y := middle.y+i*step
		_preview.draw_line(Vector2(0.,y),Vector2(extent.x,y),grid,1.)
	var ring := .39*minf(extent.x,extent.y)
	_preview.draw_arc(middle,ring,0.,TAU,144,Color("#345370"),1.,true)
	for i in 48:
		var axis := Vector2.from_angle(i*TAU/48.)
		var outer := ring+(9. if i%12==0 else 4.)
		_preview.draw_line(middle+ring*axis,middle+outer*axis,Color("#547695"),1.,true)
	for i in 4:
		var dx := -1. if i%2 else 1.
		var dy := -1. if i>=2 else 1.
		var corner := Vector2(12. if dx>0 else extent.x-12.,12. if dy>0 else extent.y-12.)
		_preview.draw_line(corner,corner+Vector2(19*dx,0.),Ui.CYAN,1.5,true)
		_preview.draw_line(corner,corner+Vector2(0.,19*dy),Ui.CYAN,1.5,true)
	if not _model_id.is_empty():
		_preview.draw_string(Ui.typeface(),Vector2(25.,32.),_model_id.to_upper(),
				HORIZONTAL_ALIGNMENT_LEFT,-1,13,Ui.BLUE)
		_preview.draw_string(Ui.typeface(),extent-Vector2(81.,21.),"%.2f ×"%_zoom,
				HORIZONTAL_ALIGNMENT_RIGHT,58.,13,Ui.MUTED)


func _orbit(event: InputEvent) -> void:
	if model_root==null:
		return
	if event is InputEventMouseButton:
		if event.button_index==MOUSE_BUTTON_LEFT:
			_dragging=event.pressed
			if event.pressed and event.double_click:
				_reset_view()
		elif event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP,MOUSE_BUTTON_WHEEL_DOWN]:
			var factor := 1.14 if event.button_index==MOUSE_BUTTON_WHEEL_UP else 1./1.14
			_zoom=clampf(_zoom*factor,.5,4.)
			_present()
		_preview.accept_event()
	elif _dragging and event is InputEventMouseMotion:
		_yaw -= event.relative.x*.009
		_pitch = clampf(_pitch+event.relative.y*.009,-1.565,1.565)
		_present()
		_preview.accept_event()


func _present() -> void:
	if not is_visible_in_tree() or not _camera.is_inside_tree() or _preview.size.y<=0.:
		return
	var extent := _preview.size
	var axis := Vector3(sin(_yaw)*cos(_pitch),sin(_pitch),-cos(_yaw)*cos(_pitch))
	_camera.position=axis*_radius*3.5
	_camera.look_at(Vector3.ZERO,Vector3.UP)
	_camera.size = 2.32*_radius*maxf(1.,extent.y/maxf(extent.x,1.))/_zoom
	_preview.queue_redraw()
	_view.render_target_update_mode=SubViewport.UPDATE_ONCE


func _reset_view() -> void:
	_view_from(-.82,.36)


func _view_from(yaw: float,pitch: float) -> void:
	_yaw=yaw
	_pitch=pitch
	_zoom=1.
	_present()


func _model(kind: String) -> Node3D:
	if not DIGESTS.has(kind):
		return null
	var path := "res://mods/orbit_game/frontend/ships/%s/model.glb"%kind
	var file := FileAccess.open(path,FileAccess.READ)
	if file==null or file.get_length()>1024*1024:
		return null
	var data := file.get_buffer(file.get_length())
	file.close()
	# Check the same immutable bytes sent to GLTFDocument. A local design
	# contains only a numeric tuple and never supplies a filename or GLB.
	var digest := HashingContext.new()
	if digest.start(HashingContext.HASH_SHA256)!=OK or digest.update(data)!=OK:
		return null
	if digest.finish().hex_encode()!=DIGESTS[kind]:
		return null
	var gltf := GLTFDocument.new()
	var state := GLTFState.new()
	if gltf.append_from_buffer(data,"",state)!=OK:
		return null
	# Each pinned file contains one mesh at identity. Do not instantiate
	# scene scripts, cameras, or lights from external content.
	if state.get_meshes().size()!=1:
		return null
	var mesh: ArrayMesh = state.get_meshes()[0].mesh.get_mesh()
	if mesh==null or mesh.get_surface_count()==0:
		return null
	var preview := MeshInstance3D.new()
	preview.mesh=mesh
	return preview


func _display(kind: String) -> void:
	if model_root!=null and _model_id==kind:
		_present()
		return
	if model_root!=null:
		model_root.free()
		model_root=null
	_model_id=kind
	model_root=_model(kind)
	_warning.text=""
	_dimensions.text=""
	if model_root!=null:
		_pivot.add_child(model_root)
		var bounds := (model_root as MeshInstance3D).get_aabb()
		if bounds.has_volume():
			_radius=.5*bounds.size.length()
			model_root.position-=bounds.get_center()
			_dimensions.text="外形    长 %.2f m     宽 %.2f m     高 %.2f m"%[
					bounds.size.z,bounds.size.x,bounds.size.y]
		else:
			model_root.free()
			model_root=null
	if model_root==null:
		_warning.text="当前模型未通过校验，仍可编辑参数"
	_reset_view()


func _template_values(index: int) -> Array:
	var item := _templates[index]
	var values := []
	for key in hangar.DESIGN:
		values.append(float(item[key]))
	return values


func _assign(values: Array) -> void:
	for i in fields.size():
		fields[i].text=str(values[i])
	_changed("")


func _choose(index: int) -> void:
	if index<0 or index>=_templates.size():
		return
	var item := _templates[index]
	var kind := str(item.id)
	_title.text=str(item.name)
	_feature.text=FEATURES[kind]
	_display(kind)
	_assign(_template_values(index))


func _copy_reference() -> void:
	_assign(_template_values(reference.selected))


func _reset_design() -> void:
	_assign(_template_values(picker.selected))


func _formatted(value: float) -> String:
	if absf(value)>=1e7:
		return "%.3f M"%(value/1e6)
	if value>0 and value<.001:
		return "%.3f µ"%(value*1e6)
	return "%.3f"%value


func _values() -> Array:
	var values := []
	for i in fields.size():
		var raw := fields[i].text.strip_edges()
		if not raw.is_valid_float():
			return []
		var x := raw.to_float()
		if not is_finite(x) or x<MINIMUM[i] or x>MAXIMUM[i]:
			return []
		values.append(x)
	return values


func _performance(values: Array) -> Array:
	var dry := float(values[0])
	var propellant := float(values[1])
	var exhaust := GRAVITY*float(values[2])
	var thrust := float(values[3])
	return [exhaust*log(1.+propellant/dry),propellant*exhaust/thrust,
			thrust/(dry+propellant),thrust/exhaust]


func _message(text: String,ink: Color) -> void:
	_status.text=text
	_status.tooltip_text=text
	_status.add_theme_color_override("font_color",ink)


func _changed(_text: String) -> void:
	if picker.selected<0 or reference.selected<0:
		return
	var other := _template_values(reference.selected)
	for i in other.size():
		_input_refs[i].text=str(other[i])
	var estimates := _performance(other)
	for i in estimates.size():
		_comparison[i].text=_formatted(estimates[i])
	var values := _values()
	var valid := not values.is_empty()
	_accept_button.disabled = not valid
	_save_button.disabled = not valid
	for i in fields.size():
		var limit := "%s   %s – %s %s"%[TITLES[i],str(MINIMUM[i]),str(MAXIMUM[i]),UNITS[i]]
		fields[i].tooltip_text=limit
		var raw := fields[i].text.strip_edges()
		var x := raw.to_float()
		var good: bool = raw.is_valid_float() and is_finite(x) and x>=MINIMUM[i] and x<=MAXIMUM[i]
		fields[i].add_theme_color_override("font_color",Ui.INK if good else Ui.ERROR)
	if not valid:
		for metric in _metrics:
			metric.text="—"
		_total.text="请检查标红的参数"
		_ratio.text=""
		_meter.value=0.
		_message("光标移到输入框可查看允许范围。",Ui.ERROR)
		return
	var total := float(values[0])+float(values[1])
	var fraction := float(values[1])/total
	_total.text="起飞质量   %s kg"%str(total)
	_ratio.text="推进剂   %.1f %%"%(fraction*100.)
	_meter.value=fraction*100.
	var performance := _performance(values)
	for i in performance.size():
		_metrics[i].text=_formatted(performance[i])
	_message("将替换本次任务的驾驶船，其他船型不受影响。",Ui.MUTED)


func _selection() -> int:
	for i in _templates.size():
		if _templates[i].id==hangar.hulls.get_item_metadata(hangar.hulls.selected):
			return i
	return -1


func _staged() -> Array:
	var values := []
	for field in hangar.edits:
		values.append(field.text)
	return values


func _sync_hangar() -> bool:
	if hangar.busy or picker.selected<0 or _values().is_empty():
		return false
	var item := _templates[picker.selected]
	for i in range(1,hangar.hulls.item_count):
		if hangar.hulls.get_item_metadata(i)!=item.id:
			continue
		hangar.hulls.select(i)
		hangar._hull(i)
		# A named unmodified ship should keep the mission's physical
		# template, including mass stages and the optional docking radius.
		hangar.custom.button_pressed = _values()!=_template_values(picker.selected)
		for j in fields.size():
			hangar.edits[j].text=fields[j].text
		return true
	_message("船型目录已更新，请重新打开设计器。",Ui.ERROR)
	return false


func _restore_hangar() -> void:
	var old := int(_before.index)
	if old<0 or old>=hangar.hulls.item_count:
		return
	hangar.hulls.select(old)
	hangar._hull(old)
	hangar.custom.button_pressed = bool(_before.custom)
	for j in hangar.edits.size():
		hangar.edits[j].text=_before.values_text[j]
	hangar.error(_before.notice,_before.retry)
	hangar.feedback.add_theme_color_override("font_color",_before.ink)


func _save_design() -> void:
	if not _sync_hangar():
		return
	var ok: bool=hangar._save_ship()
	_message(hangar.feedback.text,Ui.CYAN if ok else Ui.ERROR)
	_restore_hangar()


func _load_design() -> void:
	if hangar.busy:
		return
	var ok: bool=hangar._load_ship()
	var notice: String=hangar.feedback.text
	if ok:
		var index := _selection()
		if index>=0:
			picker.select(index)
			_choose(index)
			_assign(_staged())
			if _values().is_empty():
				ok=false
				notice="已载入的参数超出范围，请修改后再应用。"
		else:
			ok=false
			notice="这艘船的模板已不在目录内。"
	_message(notice,Ui.CYAN if ok else Ui.ERROR)
	_restore_hangar()


func apply_design() -> void:
	if _sync_hangar():
		hangar.error("")
		cancel()


func open() -> void:
	if visible or hangar.busy or hangar.hulls.selected<0:
		return
	picker.clear()
	reference.clear()
	_templates.clear()
	for item in hangar.owner_mod.ships:
		if DIGESTS.has(item.id):
			_templates.append(item)
			picker.add_item(str(item.name))
			reference.add_item(str(item.name))
	if _templates.is_empty():
		hangar.error("未找到可用的船型模板。")
		return
	_before={"index":hangar.hulls.selected,"custom":hangar.custom.button_pressed,"values_text":_staged(),
			"notice":hangar.feedback.text,"retry":hangar.retry.visible,
			"ink":hangar.feedback.get_theme_color("font_color")}
	var selected := _selection()
	var index := maxi(0,selected)
	picker.select(index)
	reference.select((index+1)%_templates.size())
	show()
	_layout()
	_choose(index)
	if selected>=0 and _before.custom:
		_assign(_before.values_text)
	picker.grab_focus()
	_present.call_deferred()


func cancel() -> void:
	hide()
	_dragging=false
	_view.render_target_update_mode=SubViewport.UPDATE_DISABLED
	hangar.hulls.grab_focus()


func _input(event: InputEvent) -> void:
	if is_visible_in_tree() and event is InputEventKey and event.pressed and event.keycode==KEY_ESCAPE:
		get_viewport().set_input_as_handled()
		cancel()
