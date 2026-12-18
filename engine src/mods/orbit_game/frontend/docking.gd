extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## This exercise is advanced by the game extension at confirmed pauses.
const Ui = preload("res://styles/widgets.gd")
var game
var data := {}
var state: Label
var hit: Label
var readout: Label
var arm: Button
var release: Button
var advance: Button
var reset: Button
var progress: ProgressBar
var heading:Label
var description:Label


func setup(owner_mod) -> void:
	game=owner_mod
	add_theme_constant_override("separation",9)
	heading=Ui.label(self,"接口控制",Ui.AMBER,16)
	state=Ui.label(self,"",Ui.INK,16)
	readout=Ui.label(self,"",Ui.MUTED,14)
	progress=ProgressBar.new()
	progress.show_percentage=false
	progress.custom_minimum_size.y=6.
	progress.add_theme_stylebox_override("background",Ui.box(Ui.WELL,Ui.WELL,3,0))
	progress.add_theme_stylebox_override("fill",Ui.box(Ui.CYAN,Ui.CYAN,3,0))
	add_child(progress)
	hit=Ui.note(self)
	arm=Ui.button(self,"允许接触时锁定",_arm,true)
	release=Ui.button(self,"确认分离",_release,true)
	advance=Ui.button(self,"步进通过接触时刻",_advance)
	reset=Ui.button(self,"重置双船练习",func(): game.load_level(game.level.level))
	description=Ui.label(self,"",Ui.MUTED,13)
	description.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	hide()


func _arm() -> void:
	game._send("dock.arm",{"enabled":not bool(data.armed)})


func _release() -> void:
	game._send("dock.release",{"confirmed":true})


func _advance() -> void:
	game.step_seconds(maxf(.1,game.level.contact_pair.advance_s-float(game.api.time_s)))


func receive(packet: Dictionary, fresh := false) -> void:
	data=packet
	if fresh:
		var spec:Dictionary=game.level.contact_pair
		heading.text=Catalog.t("接口控制   /   ")+str(game.api.body(game.level.pilot).tags.port_id)
		description.text=Catalog.t("关闭锁定时按恢复系数 %s 回弹，开启后由 Jolt 接触触发刚性连接。")%spec.restitution
		release.text=Catalog.t("确认分离   ·   %.2f m/s")%spec.separation_m_s
		progress.max_value=maxf(.001,float(packet.gap_m))
		hit.text=""
		hit.hide()
	for e in data.hits:
		var impact := Catalog.t("Jolt 接触   ·   T + %.3f s\n接口闭合速率   %.3f m/s")%[float(e.time_s),float(e.closing_m_s)]
		if not e.locked:
			impact+=Catalog.t("\n法向冲量   %.3f N·s")%float(e.impulse_ns)
		hit.text=impact
		hit.visible=true
	refresh(false)


func refresh(busy: bool) -> void:
	if data.is_empty() or not visible:
		return
	state.text=Catalog.t("已锁定   /   刚性组合") if data.locked else (Catalog.t("等待接触   /   可锁定") if data.armed else Catalog.t("独立飞行   /   可回弹"))
	state.add_theme_color_override("font_color",Ui.CYAN if data.locked else Ui.INK)
	readout.text=Catalog.t("接口净距  %.4f m\n组合总质量  %.1f kg")%[maxf(0.,float(data.gap_m)),float(data.mass_kg)]
	progress.value=clampf(progress.max_value-float(data.gap_m),0.,progress.max_value)
	arm.visible=not data.locked and hit.text.is_empty()
	arm.text=Catalog.t("取消锁定许可") if data.armed else Catalog.t("允许接触时锁定")
	release.visible=data.locked
	advance.visible=not data.locked and hit.text.is_empty()
	for control in [release,arm,advance,reset]:
		control.disabled=busy
