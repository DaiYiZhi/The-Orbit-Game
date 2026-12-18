extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Read authoritative current-frame limits only, never forecast or replay values.
var ui
var heading: Label
var status: Label
var rows := {}
var last := []


func setup(parent) -> void:
	ui = parent
	ui.section_title(self,"本船性能","performance")
	heading = ui.label(self,"",ui.CYAN,16)
	heading.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status = ui.label(self,"",ui.DIM,13)
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	for entry in [["size","长 × 宽 × 高"],["mass","总质量"],["fuel","剩余推进剂"],
			["tanks","分舱余量"],["accel","满推加速度"],["time","可持续满推"],["dv","剩余 Δv"],
			["com","质心 XYZ"],["inertia","俯仰惯量"],["alpha","俯仰角加速度"],
			["turn","俯仰 90° 停稳"],["rates","标称转速"]]:
		var line = ui.row(self)
		ui.label(line,entry[1],ui.DIM,13)
		var value: Label = ui.expand(ui.label(line,"",ui.CYAN if entry[0]=="turn" else ui.TEXT,14))
		value.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		value.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		rows[entry[0]] = value


func show_value(key: String, text: String) -> void:
	var item: Label = rows[key]
	item.get_parent().visible = not text.is_empty()
	if item.text!=text:
		item.text = text


func update() -> void:
	var m = ui.model
	var live: bool = ui.feed.ready and ui.feed.replay.is_empty() and m.review.event_frame.is_empty() and not is_finite(m.review.time())
	var p: Dictionary = ui.feed.frame.get("pilot_performance",{})
	var valid: bool = live and not m.pilot.is_empty() and p.get("body_id")==m.pilot
	var key := [m.instance,m.pilot,live,valid,p.get("fuel_mass_kg"),p.get("can_maneuver")]
	if key==last:
		return
	last = key
	if not valid:
		heading.text = Catalog.t("仅显示实飞数据") if not live else Catalog.t("请从名册接管一艘船") if m.pilot.is_empty() else Catalog.t("等待本船数据")
		status.text = ""
		for field in rows:
			show_value(field,"")
		return
	var spec: Dictionary = ui.feed.info.get("ship_types",{}).get(p.ship_type,{})
	heading.text = "%s    %s"%[p.body_id,spec.get("name",p.ship_type)]
	status.text = Catalog.t("当前装载 · 实时质量与剩余性能") if p.can_maneuver else Catalog.t("当前无法机动 · 显示本船独立性能")
	var d = spec.get("dimensions_m")
	show_value("size","%s × %s × %s m"%[d.length,d.width,d.height] if d else "")
	show_value("mass","%.2f kg"%p.mass_kg)
	show_value("fuel","%.2f kg"%p.fuel_mass_kg)
	var loads := PackedStringArray()
	for tank in p.get("tank_mass_kg",{}):
		var name_text = {"fore":Catalog.t("前舱"),"aft":Catalog.t("后舱"),"main":Catalog.t("主舱")}.get(tank,tank)
		loads.append("%s %.2f kg"%[name_text,p.tank_mass_kg[tank]])
	show_value("tanks","\n".join(loads))
	show_value("accel","%.3f m/s²"%p.max_acceleration_m_s2 if p.max_acceleration_m_s2!=null else Catalog.t("无主机"))
	show_value("time","%.2f s"%p.full_thrust_duration_s if p.full_thrust_duration_s!=null else "")
	show_value("dv","%.2f m/s"%p.remaining_delta_v_m_s if p.remaining_delta_v_m_s!=null else "")
	var c = p.get("com_body_m")
	show_value("com","%+.2f  %+.2f  %+.2f m"%c if c else "")
	show_value("inertia","%.1f kg·m²"%p.inertia_kg_m2 if p.inertia_kg_m2!=null else "")
	show_value("alpha","%.2f °/s²"%rad_to_deg(p.angular_acceleration_rad_s2) if p.angular_acceleration_rad_s2!=null else "")
	show_value("turn","%.2f s"%p.pitch_90_s if p.get("pitch_90_s")!=null else "")
	var rates = p.get("max_rate_deg_s")
	show_value("rates","%s / %s / %s °/s"%rates if rates else Catalog.t("无姿控") if p.turn_deg_s==null else "%.2f °/s"%p.turn_deg_s)
