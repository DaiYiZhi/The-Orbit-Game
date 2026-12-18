extends Control
## Presentation owner. No physics, built-in scene, or gameplay command on startup.
signal catalog_changed
signal snapshot
signal timing_changed
signal step_failed
signal selection_changed(id: String)
signal reply(packet: Dictionary)
signal event_received(event: Dictionary)
signal connection_changed(status: String)

const Kinematics = preload("res://kinematics.gd")
const View = preload("res://view/viewport.gd")
const PROTOCOL := "orbit.sandbox.v1"
const panel_width := 316.0
var viewport_3d = View.new()
var panels := VBoxContainer.new()
var bodies: Array = []
var rows := PackedFloat64Array()
var header := {}
var selected := ""
var time_s := 0.
var ready_state := false
var paused := true
var time_scale := 1.
var until_s := 0.
var commands: Array = []
var query_blocks := false
var control_stream := false
var seek_reports:=false
var seek_progress:=0.
var mods: Array = []
var failures := 0

var _transport := WebSocketPeer.new()
var _sidebar := ScrollContainer.new()
var _instances := {}
var _roster := {}
var _pending: Array[Dictionary] = []
var _current := {}
var _statuses := {}
var _frame := 0
var _revision := 0
var _event_cursor := 0
var _sequence := 0
var _session := ""
var _key := ""
var _deadline := 0
var _wait_frame := 0
var _authenticated := false
var _first := true
var _finishing := false
var _testing := false
var _screenshot := ""
var _frontends := PackedStringArray()
var _application := ""
var _panels_visible := true
var _test_script := "res://test_session.gd"
var locale = preload("res://localization.gd").new()


func _ready() -> void:
	# Preserve the historical Godot user:// location for saved drafts.
	get_window().title = "OrbitViewer"
	get_window().min_size = Vector2i(920,580)
	add_child(viewport_3d)
	viewport_3d.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	viewport_3d.setup(self)
	_sidebar.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_sidebar.visible = false
	add_child(_sidebar)
	_sidebar.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	_sidebar.offset_top = 20.
	_sidebar.offset_bottom = -20.
	_sidebar.offset_left = -panel_width-20.
	_sidebar.offset_right = -20.
	_sidebar.add_child(panels)
	panels.custom_minimum_size.x = 286.
	panels.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	panels.add_theme_constant_override("separation",12)
	for arg in OS.get_cmdline_user_args():
		if arg=="--self-test":
			_testing=true
		if arg.begins_with("--screenshot="):
			_screenshot=arg.trim_prefix("--screenshot=")
	var port := OS.get_environment("ORBIT_PORT").to_int()
	_key = OS.get_environment("ORBIT_KEY")
	_frontends = OS.get_environment("ORBIT_FRONTEND").split(",",false)
	locale.setup(self,_frontends)
	OS.unset_environment("ORBIT_KEY")
	if port<1 or port>65535 or _key.length()!=64:
		_fail(tr("请从 Orbit 启动器打开此窗口。"))
		return
	_transport.inbound_buffer_size=Kinematics.MAX_BYTES+4096
	_transport.outbound_buffer_size=524288
	_deadline=Time.get_ticks_msec()+12000
	if _transport.connect_to_url("ws://127.0.0.1:%d/flight"%port)!=OK:
		_fail(tr("无法连接本机物理服务。"))


func _fail(reason: String) -> void:
	if _finishing:
		return
	ready_state=false
	paused=true
	_finishing=true
	set_process(false)
	connection_changed.emit("disconnected")
	push_error(reason)
	if _testing or DisplayServer.get_name()=="headless":
		get_tree().quit(1)
		return
	var error := AcceptDialog.new()
	error.title = "Orbit"
	error.dialog_text = reason
	add_child(error)
	error.confirmed.connect(func(): get_tree().quit(1))
	error.canceled.connect(func(): get_tree().quit(1))
	error.popup_centered()


func _exit_tree() -> void:
	if _transport.get_ready_state()==WebSocketPeer.STATE_OPEN:
		_transport.close(1000)


func body(id: String) -> Dictionary:
	return _roster.get(id,{})


func has_app(id: String) -> bool:
	return not id.is_empty() and id == _application


func set_panels_visible(enabled: bool) -> void:
	_panels_visible = enabled
	_panels_changed()


func status(id: String) -> Array:
	return _statuses.get(id,[])


func select(id: String) -> void:
	if selected==id or (not id.is_empty() and not _roster.has(id)):
		return
	selected=id
	_statuses.clear()
	selection_changed.emit(id)
	_subscribe()


func _subscribe() -> void:
	if not ready_state:
		return
	var topics := []
	for id in _instances:
		if not selected.is_empty() and commands.has(id+".status") and topics.size()<16:
			topics.append({"topic":"mod.status","mod_id":id,
				"body":{"id":selected,"generation":int(body(selected).generation)}})
	for i in range(_pending.size()-1,-1,-1):
		if _pending[i].command=="subscribe":
			_pending.remove_at(i)
	if not topics.is_empty() or header.has("subscription"):
		send("subscribe",{"version":1,"topics":topics})


func _valid_id(id: String) -> bool:
	var valid := RegEx.new()
	valid.compile("^[a-z][a-z0-9_.-]{0,95}$")
	return valid.search(id)!=null and not id.contains("..") and not id.ends_with(".")


func enable_frontend(id: String) -> bool:
	if not _valid_id(id) or not _frontends.has(id) or _instances.has(id) or not ready_state:
		return false
	var folder := "res://mods/%s/frontend/"%id
	var manifest = JSON.parse_string(FileAccess.get_file_as_string(folder+"mod.json"))
	if not manifest is Dictionary or manifest.get("id")!=id or manifest.get("api")!=1 or manifest.get("entry")!="main.gd":
		return false
	if not manifest.get("requires") is Array:
		return false
	if manifest.has("application") and not has_app(manifest.application):
		return false
	if has_app(id) and manifest.has("test_entry"):
		var entry := str(manifest.test_entry)
		if not entry.ends_with(".gd") or not _valid_id(entry):
			return false
		_test_script = folder+entry
	for capability in manifest.requires:
		if not mods.has(capability):
			return false
	var script = load(folder+"main.gd")
	if not script is GDScript or not script.can_instantiate():
		return false
	var instance = script.new()
	if not instance is Node or not instance.has_method("mount") or not instance.has_method("unmount"):
		if instance is Node:
			instance.free()
		return false
	locale.attach(id,instance)
	add_child(instance)
	_instances[id]={"node":instance,"requires":manifest.requires}
	instance.mount(self)
	_panels_changed()
	_subscribe()
	return true


func disable_frontend(id: String) -> bool:
	if not _instances.has(id):
		return false
	var instance: Node = _instances[id].node
	_instances.erase(id)
	instance.unmount()
	instance.free()
	locale.detach(id)
	_panels_changed()
	_subscribe()
	return true


func _panels_changed() -> void:
	_sidebar.visible=_panels_visible and panels.get_child_count()>0
	viewport_3d.set_insets(0.,panel_width+40. if _sidebar.visible else 0.,0.,0.)


func frontend_ids() -> Array:
	return _instances.keys()


func frontend_choices() -> Array:
	# Only packages explicitly selected at launch may be re-enabled in the UI.
	return Array(_frontends)


func idle() -> bool:
	return _current.is_empty() and _pending.is_empty() and _wait_frame==0 and ready_state


func send(command: String, fields: Dictionary={}) -> String:
	if not ready_state or _finishing or _pending.size()>=128:
		return ""
	_sequence+=1
	var request := fields.duplicate(true)
	if not _application.is_empty():
		request.metadata_revision = _revision
	request.merge({"type":"command","command":command,"request_id":"front-%d"%_sequence,
		"stream_instance_id":_session},true)
	if control_stream and (command=="runtime_timing" or request.has("control_sequence")):
		request.control_sequence=_sequence
		request.request_id="control-%d"%_sequence
	elif command=="app.query":
		request.query_sequence=_sequence
		request.request_id="query-%d"%_sequence
	_pending.append(request)
	return request.request_id


func mod_command(id: String, verb: String, target: String, args: Array) -> String:
	if not _roster.has(target) or not commands.has(id+"."+verb):
		return ""
	return send("mod.command",{"mod_id":id,"verb":verb,
		"body":{"id":target,"generation":int(body(target).generation)},"args":args})


func setpoint(id:String,verb:String,target:String,args:Array) -> String:
	if not control_stream or not _roster.has(target) or not commands.has(id+"."+verb):
		return ""
	return send("mod.command",{"mod_id":id,"verb":verb,"control_sequence":0,
		"body":{"id":target,"generation":int(body(target).generation)},"args":args})


func _write(packet: Dictionary) -> bool:
	return _transport.send_text(JSON.stringify(packet,"",false,true))==OK


func _process(_dt: float) -> void:
	_transport.poll()
	var state := _transport.get_ready_state()
	if _deadline>0 and Time.get_ticks_msec()>_deadline:
		_fail(tr("等待物理服务响应超时。"))
		return
	if state==WebSocketPeer.STATE_CLOSED:
		_fail(tr("本机物理会话已断开。"))
		return
	if state!=WebSocketPeer.STATE_OPEN:
		return
	if not _authenticated:
		_authenticated=_write({"auth":_key,"protocol":PROTOCOL})
		_key=""
		if not _authenticated:
			_fail(tr("无法建立物理会话。"))
			return
	while _transport.get_available_packet_count()>0:
		var packet := _transport.get_packet()
		if _transport.was_string_packet():
			var data = JSON.parse_string(packet.get_string_from_utf8())
			if not data is Dictionary or not _message(data):
				_fail(tr("物理服务发来了无效消息。"))
				return
		elif query_blocks and _current.get("accept_block",false) and packet.size()>=16 and packet.slice(0,8).get_string_from_ascii()=="TOG_QRY1":
			var reply_block:=Kinematics.query_block(packet,_session,_revision)
			if reply_block.is_empty() or not _message(reply_block):
				_fail(tr("应用查询数据与请求不匹配。"))
				return
		elif not _accept(packet):
			_fail(tr("物理状态与物体目录不匹配。"))
			return
	if _current.is_empty() and _wait_frame==0 and ready_state and not _pending.is_empty():
		_current=_pending.pop_front()
		_deadline=Time.get_ticks_msec()+(90000 if _current.command=="app.command" else 30000)
		if not _write(_current):
			_fail(tr("物理命令发送失败。"))


func _message(data: Dictionary) -> bool:
	if data.get("type")=="init":
		if data.get("protocol")!=PROTOCOL or not data.get("bodies") is Array or data.bodies.size()>Kinematics.MAX_BODIES:
			return false
		if not data.get("stream_instance_id") is String or data.stream_instance_id.is_empty():
			return false
		if not _session.is_empty() and _session!=data.stream_instance_id:
			return false
		if not data.get("mods") is Array or not data.get("commands") is Array:
			return false
		var next := {}
		for i in data.bodies.size():
			var entry = data.bodies[i]
			if not entry is Dictionary or not entry.get("body_id") is String or next.has(entry.body_id):
				return false
			if entry.get("idx")!=i or int(entry.get("generation",0))<=0 or not Kinematics.finite_number(entry.get("r")):
				return false
			next[entry.body_id]=entry
		var version:=int(data.get("metadata_revision",0))
		if version<=_revision:
			return false
		_session=data.stream_instance_id
		_application=str(data.get("application",""))
		query_blocks=data.get("query_blocks",0)==1
		control_stream=data.get("control_stream",0)==1
		seek_reports=data.get("seek_reports",0)==1
		seek_progress=0.
		_revision=version
		ready_state=false
		bodies=data.bodies
		_roster=next
		rows=PackedFloat64Array()
		mods=data.mods
		commands=data.commands
		for id in frontend_ids():
			for required in _instances[id].requires:
				if not mods.has(required):
					disable_frontend(id)
					break
		if not _application.is_empty():
			time_scale=1.
			until_s=0.
			_statuses.clear()
			_pending.clear()
		if not selected.is_empty() and (not _roster.has(selected) or not _application.is_empty()):
			select("")
		catalog_changed.emit()
		return true
	if _session.is_empty() or data.get("stream_instance_id")!=_session:
		return false
	match data.get("type"):
		"seek_progress":
			if not seek_reports or data.get("metadata_revision")!=_revision or not Kinematics.finite_number(data.get("t")):
				return false
			if not paused and until_s>0. and data.get("until_s")==until_s and data.t>=time_s and data.t<=until_s:
				seek_progress=data.t
		"flight.event":
			if not data.get("event") is Dictionary or data.event.get("sequence")!=_event_cursor+1:
				return false
			_event_cursor+=1
			event_received.emit(data.event)
		"runtime_timing":
			if not data.get("paused") is bool or not Kinematics.finite_number(data.get("time_scale",1.)) or float(data.get("time_scale",1.))<=0.:
				return false
			paused=data.paused
			time_scale=data.get("time_scale",1.)
			until_s=data.get("until_s",0.)
			seek_progress=time_s
			timing_changed.emit()
			if data.has("error"):
				step_failed.emit()
		"command_ack":
			if _current.is_empty() or data.get("request_id")!=_current.request_id or data.get("command")!=_current.command:
				return false
			if data.get("ok")!=true:
				failures+=1
			_wait_frame=int(data.frame_sequence) if int(data.frame_sequence)>_frame else 0
			_current.clear()
			if not _wait_frame:
				_deadline=0
			reply.emit(data)
		_:
			return false
	return true


func _accept(packet: PackedByteArray) -> bool:
	var result := Kinematics.decode(packet,_session,_revision,bodies.size(),_frame)
	if result.is_empty() or _session.is_empty():
		return false
	header=result.header
	rows=result.rows
	_frame=int(header.frame_sequence)
	time_s=float(header.t)
	seek_progress=time_s
	_statuses.clear()
	for item in header.get("subscription",{}).get("topics",[]):
		if item.ok and item.body.id==selected and item.body.generation==body(selected).get("generation"):
			_statuses[item.mod_id]=item.result
	ready_state=true
	if _frame>=_wait_frame:
		_wait_frame=0
	if _current.is_empty():
		_deadline=0
	if not _write({"type":"kinematic_received","stream_instance_id":_session,"frame_sequence":_frame}):
		return false
	snapshot.emit()
	if _first:
		_first=false
		connection_changed.emit("ready")
		for id in _frontends:
			if not enable_frontend(id):
				_fail(tr("无法挂载前端模块 ")+id+tr("，请核对后端能力和版本。"))
				return true
		if _testing:
			var test = load(_test_script).new()
			add_child(test)
			test.run(self)
		elif not _screenshot.is_empty():
			_capture_when_ready()
	return true


func _capture_when_ready() -> void:
	while not idle():
		await get_tree().process_frame
	await get_tree().create_timer(.4).timeout
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	if image==null or image.save_png(_screenshot)!=OK:
		_fail(tr("截图写入失败。"))


func finish_test(ok: bool, reason: String) -> void:
	if ok and not _screenshot.is_empty() and DisplayServer.get_name()!="headless":
		await _capture_when_ready()
	if _finishing:
		return
	_finishing=true
	print("ORBIT_TEST ",JSON.stringify({"ok":ok,"reason":reason,"frontends":frontend_ids(),
		"backends":mods,"time_s":time_s,"bodies":bodies.size(),"failures":failures}))
	get_tree().quit(0 if ok else 1)
