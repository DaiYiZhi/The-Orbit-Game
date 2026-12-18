extends RefCounted
## Exercise map and sidebar through the installed Game, Viewer and server.
const Sketch = preload("res://mods/orbit_game/frontend/classic/node_sketch.gd")


func ready(test, controls) -> bool:
	for _i in 240:
		await test.host.get_tree().process_frame
		if controls.query.failed:
			break
		if not controls.sketch.samples.is_empty() and controls.query.request=="":
			return true
	return test._check(false,"Unreviewed maneuver sketch unavailable")


func close_pair(test) -> bool:
	var game = test.game
	var field = game.ui.field
	var controls = game.editor.handles
	game.ui.open_plan()
	if not await ready(test,controls):
		return false
	if not test._check(not controls.query.isolated and controls.units_per_pixel(1,true)<.001,
			"A close approach needs both ships and sub-mm/s fine control"):
		return false
	if not controls.begin_drag(1):
		return false
	controls.set_value(.18)
	var origin: Vector3 = controls.sketch.center(field.near)
	var tangent: PackedVector3Array = controls.sketch.tangent(field.near,origin)
	controls.finish_drag(true)
	game.ui.open_plan()
	return test._check(tangent.size()>=2 and tangent[0].distance_to(tangent[-1])>0. and
		game.preview.is_empty() and test.host.time_s==0.,"No instantaneous relative-motion estimate")


func run(test) -> bool:
	var game = test.game
	var field = game.ui.field
	var editor = game.editor
	var controls = editor.handles
	var before: Array = game.draft.duplicate(true)
	var mass: float = test._mass()
	if not editor.visible:
		game.ui.open_plan()
	if not await ready(test,controls):
		return false
	controls.locate_node()
	await test.host.get_tree().process_frame
	controls.gizmo.layout(field,controls)
	if not test._check(controls.gizmo.hits.size()==7 and controls.query.isolated
			and controls.labels[1]=="T" and game.preview.is_empty(),"Missing six RTN handles or node clock"):
		return false
	var old_apo: float = controls.sketch.elements.apo
	var hit: Dictionary = controls.gizmo.hits[4]
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.position = hit.point
	press.pressed = true
	field._gui_input(press)
	var motion := InputEventMouseMotion.new()
	motion.button_mask = MOUSE_BUTTON_MASK_LEFT
	motion.relative = hit.direction*30.
	field._gui_input(motion)
	if not test._check(field.grabbed=="node" and controls.active_axis==1 and controls.sketch.elements.apo>old_apo
			and controls.sketch.samples.is_empty() and game.preview.is_empty() and not editor.confirm.visible,
			"Dragging did not update the orbit before the first server round trip"):
		return false
	var rough: float = controls.value(1)
	motion.shift_pressed = true
	field._gui_input(motion)
	if not test._check(absf(controls.value(1)-rough)<absf(rough)*.06,"Fine adjustment lost its scale"):
		return false
	press.button_index = MOUSE_BUTTON_RIGHT
	field._gui_input(press)
	if not test._check(game.draft==before and field.grabbed=="" and controls.active_axis<0,
			"Right-click failed to restore the original inertial draft"):
		return false
	if not await ready(test,controls) or not controls.begin_drag(3):
		return false
	controls.set_value(5.)
	var moved: bool = controls.sketch.state.get("time",0.)==6.
	controls.finish_drag(true)
	if not test._check(moved and game.draft==before,"Node time did not follow the cursor or undo"):
		return false
	controls.orbital.button_pressed = false
	if not controls.begin_drag(0):
		return false
	controls.set_value(2.)
	controls.finish_drag()
	if not await ready(test,controls):
		return false
	if not test._check(game.draft[0].vector==[2.,0.,0.] and game.preview.is_empty() and
			test.host.time_s==0. and test._mass()==mass,"A map edit changed live state or issued a token"):
		return false
	controls.automatic.button_pressed = true
	if not controls.begin_drag(0):
		return false
	controls.set_value(.2)
	controls.finish_drag()
	for _i in 240:
		await test.host.get_tree().process_frame
		if controls.reviewed and editor.confirm.visible:
			break
	if not test._check(game.preview.has("token") and test.host.time_s==0. and test._mass()==mass,
			"Release must review without executing"):
		return false
	if not controls.begin_drag(0):
		return false
	controls.set_value(.3)
	if not test._check(game.preview.is_empty() and not editor.confirm.visible,
			"First movement did not disarm the previous review"):
		return false
	var escape_key := InputEventKey.new()
	escape_key.pressed = true
	escape_key.keycode = KEY_ESCAPE
	test.host.get_tree().root.push_input(escape_key,true)
	controls.automatic.button_pressed = false
	if not test._check(controls.active_axis<0 and controls.value(0)==.2 and game.preview.is_empty(),
			"Escape did not restore the pre-drag value"):
		return false
	editor._add()
	if not await ready(test,controls):
		return false
	if not test._check(controls.sketch.state.time==2. and controls.sketch.samples.size()>1,
			"Second impulse had no independent pre-kick state"):
		return false
	editor._remove()
	game.draft = before
	editor.render_nodes(0)
	controls.orbital.button_pressed = true
	var circle := Sketch.conic(Vector3(1000,0,0),Vector3(0,10,0),100000.)
	var escape := Sketch.conic(Vector3(1000,0,0),Vector3(0,20,0),100000.)
	return test._check(absf(circle.apo-1000.)<.001 and absf(circle.peri-1000.)<.001 and
		is_inf(escape.apo) and Sketch.conic(Vector3.ZERO,Vector3.ZERO,0.).is_empty(),"Invalid conic estimates")
