extends Control
## Real rendered frames on the same connection as free flight. The server
## alone executes the reviewed plan, authorizes capture and evaluates contact.

var ui
var feed
var level := {}
var plan := {}
var state := "idle"
var result := {}
var dialog := ConfirmationDialog.new()
var details := RichTextLabel.new()
var request := ""
var token := ""
var badge: PanelContainer
var progress: ProgressBar
var caption: Label
var card: CenterContainer
var content: VBoxContainer
var repeat_button: Button
var started := 0
var previous := 0
var load_ms := 0
var preview_ms := 0
var start_camera := Basis.IDENTITY
var live_at := 0
var last_clock := 0.
var samples := PackedFloat64Array()
var overview := PackedFloat64Array()
var approach := PackedFloat64Array()
var phase := -1
var last_display := 0
var selected_at := 0


func setup(parent) -> void:
	ui = parent
	feed = ui.feed
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	badge = ui.surface(self,9,Color("#101a20f4"))
	badge.set_anchors_preset(Control.PRESET_CENTER_TOP)
	badge.offset_left = -258
	badge.offset_right = 258
	badge.offset_top = 4
	var lines := VBoxContainer.new()
	badge.add_child(lines)
	caption = ui.label(lines,"",ui.CYAN,14)
	caption.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	caption.clip_text = true
	progress = ProgressBar.new()
	progress.show_percentage = false
	progress.step = 0.
	progress.custom_minimum_size.y = 4
	progress.add_theme_stylebox_override("fill",ui.style(ui.AMBER,ui.AMBER,0))
	progress.add_theme_stylebox_override("background",ui.style(ui.EDGE,ui.EDGE,0))
	lines.add_child(progress)
	var shade := ColorRect.new()
	shade.color = Color("#04090dbb")
	add_child(shade)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	card = CenterContainer.new()
	shade.add_child(card)
	card.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	content = VBoxContainer.new()
	content.custom_minimum_size.x = 630.
	content.add_theme_constant_override("separation",10)
	ui.surface(card,23).add_child(content)
	add_child(dialog)
	dialog.title = "交会基准   /   确认机动与锁定授权"
	dialog.ok_button_text = "确认机动并允许锁定"
	dialog.cancel_button_text = "取消"
	details.custom_minimum_size = Vector2(510,232)
	details.selection_enabled = true
	dialog.add_child(details)
	dialog.confirmed.connect(confirm)
	dialog.canceled.connect(ui.return_menu)
	feed.message.connect(receive)
	RenderingServer.frame_post_draw.connect(record_frame)
	reset()


func reset() -> void:
	state = "idle"
	level = {}
	plan = {}
	result = {}
	request = ""
	token = ""
	phase = -1
	previous = 0
	last_display = 0
	samples.clear()
	overview.clear()
	approach.clear()
	dialog.hide()
	hide()


func begin(scene: Dictionary) -> void:
	level = scene
	plan = level.benchmark
	show()
	card.get_parent().hide()
	badge.show()
	progress.max_value = plan.stop_s
	progress.value = 0
	caption.text = "%d 艘    /    准备轨道与双船状态…      Esc 退出"%level.count
	state = "waiting"
	started = Time.get_ticks_msec()
	selected_at = started


func burn_lines() -> PackedStringArray:
	var lines := PackedStringArray()
	for burn in plan.burns:
		var line := "T+%s s    %s"%[String.num(burn.at_s),burn.label]
		if burn.id==plan.arm_after:
			line += "，完成后允许 %s 锁定"%plan.port_id
		lines.append(line)
	return lines


func receive(p: Dictionary) -> void:
	if not state in ["preview","starting"] or p.get("request_id")!=request:
		return
	if p.get("queued",false) or p.get("progress",false):
		return
	if not p.get("ok",false):
		fail(str(p.get("error","基准请求失败")))
		return
	if state=="starting":
		state = "running"
		start_camera = ui.field.camera
		live_at = Time.get_ticks_msec()
		started = live_at
		last_clock = feed.clock
		previous = 0
		return
	preview_ms = Time.get_ticks_msec()-started
	var review: Dictionary = p.get("review",{})
	token = str(p.get("preview_token",""))
	if token.is_empty() or not review.get("contact") or not feed.matches_preview(p.get("preview",{})):
		fail("预览未通过接触检查，或初始状态已变化。"+str(review.get("failures",[])))
		return
	state = "confirm"
	caption.text = "%d 艘    /    轨道与接口预览完成"%level.count
	details.text = ("%s    →    %s      /      初始船心距 %s m\n\n"%[
			ui.model.label(level.pilot),ui.model.label(level.target),String.num(level.pair.separation_m)]
		+"\n".join(burn_lines())+"\n"
		+"Jolt 预计 T+%.4f s 接触     ·     已核对 %d 个对象\n"%[review.contact.time_s,review.reviewed_bodies]
		+"总 Δv  %.4f m/s     ·     燃料  %.3f kg\n\n"%[review.delta_v_m_s,review.fuel_kg]
		+"确认后以 1× 运行并执行 %d 次点火，T+%s s 暂停。\n"%[plan.burns.size(),String.num(plan.stop_s)]
		+"运行时按 Esc 可结束本局，未完成的测试不会计为成功。")
	details.scroll_to_line(0)
	dialog.popup_centered(Vector2i(562,310))


func confirm() -> void:
	if state!="confirm" or token.is_empty():
		return
	state = "starting"
	started = Time.get_ticks_msec()
	request = feed.command("flight.benchmark_start",{"preview_token":token,"confirmed":true,"allow_lock":true})
	token = ""
	caption.text = "正在提交已确认的机动…"


func record_frame() -> void:
	if state!="running":
		return
	var now := Time.get_ticks_usec()
	if previous==0:
		previous = now
		return
	var ms := (now-previous)*.001
	previous = now
	samples.append(ms)
	if phase>=0 and plan.camera[phase].mode=="orbit":
		overview.append(ms)
	else:
		approach.append(ms)


func advance() -> void:
	if state in ["idle","failed","finished","confirm"]:
		return
	var now := Time.get_ticks_msec()
	if state=="running":
		if feed.clock>last_clock:
			last_clock = feed.clock
			started = now
		elif now-started>30000:
			fail("仿真时钟已停滞 30 秒")
			return
	elif now-started>120000:
		fail("等待基准响应超时")
		return
	if state=="waiting" and feed.frame.get("pilot")==level.pilot and feed.frame.get("target")==level.target and ui.model.paused():
		state = "preview"
		load_ms = now-selected_at
		started = now
		request = feed.command("flight.benchmark_preview",feed.request_basis())
		caption.text = "%d 艘    /    正在预览交会轨迹并核对接触…      Esc 退出"%level.count
	if state!="running":
		return
	var t: float = feed.clock
	var camera: Array = plan.camera
	var next := maxi(0,phase)
	while next+1<camera.size() and camera[next+1].at_s<=t:
		next += 1
	var shot: Dictionary = camera[next]
	if next!=phase:
		phase = next
		if ui.model.reference!=shot.body:
			ui.action("reference",shot.body)
		if shot.mode=="near":
			ui.field.track_pair = true
			ui.field.home(plan.pair_zoom,false)
			ui.display_dirty = true
		else:
			# A scripted cut has no intermediate camera or navigation history.
			# Present it once, after the interpolated motion advances.
			ui.field.focus = shot.body
			ui.field.span = ui.field.near.local_extent(shot.body)
			ui.field.goal = ui.field.span
		ui.update_values()
	if shot.mode=="orbit":
		ui.field.camera = start_camera*Basis(Vector3.UP,feed.display_clock*plan.turn_rad_s)
		ui.display_dirty = true
	progress.value = t
	if now-last_display>=200:
		last_display = now
		var title: String = shot.label
		if feed.frame.get("proximity",{}).get("locked",false):
			title = "已锁定"
		elif feed.frame.get("proximity",{}).get("allowed",false):
			title = "已允许锁定"
		var fps := samples.size()*1000./maxi(1,now-live_at)
		caption.text = "%d 艘   /   %s     %.1f / %s s     %.1f FPS     物理 %.1f ms     Esc 退出"%[
			level.count,title,t,String.num(plan.stop_s),fps,feed.frame.step_ms]
	if feed.frame.has("benchmark_result"):
		finish(feed.frame.benchmark_result)


func stats(values: PackedFloat64Array) -> Dictionary:
	if values.is_empty():
		return {"count":0}
	var sorted := values.duplicate()
	sorted.sort()
	var total := 0.
	var slow := 0
	for ms in sorted:
		total += ms
		if ms>33.333333:
			slow += 1
	var n := sorted.size()
	return {"count":n,"fps":n*1000./total,"p50":sorted[ceili(.5*n)-1],
		"p95":sorted[ceili(.95*n)-1],"p99":sorted[ceili(.99*n)-1],"max":sorted[-1],"over_33ms":slow}


func fail(reason: String) -> void:
	state = "failed"
	result = {"scene_id":level.id,"ok":false,"error":reason}
	show_result()


func finish(data: Dictionary) -> void:
	state = "finished" if data.ok else "failed"
	result = {"schema":"cde2.flight-benchmark.v1","scene_id":level.id,"ok":data.ok,"error":data.error,
		"server":data,"gpu":RenderingServer.get_video_adapter_name(),"cpu":OS.get_processor_name(),
		"godot":Engine.get_version_info().string,"window":str(get_window().size),
		"vsync":DisplayServer.window_get_vsync_mode(),"max_fps":Engine.max_fps,
		"load_ms":load_ms,"preview_ms":preview_ms,"render_ms":stats(samples),
		"orbit_ms":stats(overview),"near_ms":stats(approach),"intervals_ms":samples}
	show_result()


func show_result() -> void:
	badge.hide()
	card.get_parent().show()
	ui.clear(content)
	var data: Dictionary = result.get("server",{})
	ui.label(content,"%d 艘   /   "%level.count+("交会与锁定完成" if result.ok else "基准未完成"),ui.CYAN if result.ok else ui.AMBER,24)
	if not result.ok:
		ui.label(content,str(result.error),ui.AMBER)
	if not data.is_empty():
		var device = ui.label(content,"%s    ·    %s"%[result.gpu,result.window],ui.DIM,14)
		device.clip_text = true
		if result.ok:
			ui.label(content,"Jolt 锁定 T+%.5f s     预览时差 %.4f ms     燃料 %.3f kg"%[data.event.time_s,data.contact_error_ms,data.fuel_kg])
		ui.divider(content)
		var grid := GridContainer.new()
		grid.columns = 5
		grid.add_theme_constant_override("h_separation",24)
		content.add_child(grid)
		for header in ["帧间隔","平均 FPS","P50","P95","P99"]:
			ui.label(grid,header,ui.DIM)
		for key in ["render_ms","orbit_ms","near_ms"]:
			var stat: Dictionary = result[key]
			if stat.count:
				ui.label(grid,{"render_ms":"全程","orbit_ms":"轨道巡览","near_ms":"近距交会"}[key],ui.CYAN)
				ui.label(grid,"%.1f"%stat.fps)
				for k in ["p50","p95","p99"]:
					ui.label(grid,"%.2f ms"%stat[k])
		ui.divider(content)
		ui.label(content,"实速 %.3f×    物理 %d 步    P95 %.2f ms    超过 50 ms 共 %d 步"%[data.realtime,data.step_ms.count,data.step_ms.p95,data.over_50ms])
		ui.label(content,"预览 %.2f s    IAS15 均值 %.2f ms    Jolt 查询均值 %.2f ms"%[preview_ms*.001,data.windows_ms.ias15.mean,data.windows_ms.jolt.mean])
		var path := save_report()
		var line = ui.row(content)
		var file = ui.expand(ui.label(line,"报告已保存   "+path.get_file() if path!="" else "未写入文件，可复制完整 JSON",ui.DIM,13))
		file.clip_text = true
		file.tooltip_text = path
		if path!="":
			ui.button(line,"复制路径",func(): DisplayServer.clipboard_set(path))
	var buttons = ui.row(content,12)
	ui.button(buttons,"复制 JSON",func(): DisplayServer.clipboard_set(JSON.stringify(result,"",true,true)))
	ui.expand(ui.label(buttons,""))
	ui.button(buttons,"回到菜单",ui.return_menu)
	repeat_button = ui.button(buttons,"再测一次",func(): ui.enter(level.id,true),true)


func save_report() -> String:
	var folder := OS.get_environment("CDE2_FLIGHT_REPORTS")
	if folder.is_empty() or DirAccess.make_dir_recursive_absolute(folder)!=OK:
		return ""
	var name := "%s-%s-%s.json"%[str(level.id).validate_filename(),
		Time.get_datetime_string_from_system().replace(":",""),feed.info.stream_instance_id]
	var path := folder.path_join(name)
	var file := FileAccess.open(path,FileAccess.WRITE)
	if file==null:
		return ""
	file.store_string(JSON.stringify(result,"  ",true,true))
	file.flush()
	var ok := file.get_error()==OK
	file.close()
	return path if ok else ""
