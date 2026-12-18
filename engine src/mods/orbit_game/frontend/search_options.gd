extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Shared by transfer and rendezvous. The UI owns no solver defaults keyed by scene.
const Ui=preload("res://styles/widgets.gd")
var game
var panel:=VBoxContainer.new()
var geometric:=VBoxContainer.new()
var forward:=CheckBox.new()
var backward:=CheckBox.new()
var dual:=CheckBox.new()
var continuous:=CheckBox.new()
var first:LineEdit
var last:LineEdit
var altitude:LineEdit
var density:LineEdit
var results:LineEdit
var workers:LineEdit
const CONTACT_LABELS := {"surfaces":"只避天体","all":"全部避碰","off":"关闭"}
var contact_modes:Array=[]
var max_workers:=0
var contacts:=OptionButton.new()
var budget:LineEdit
var opener:Button
var worker_caption: Label
var is_meeting:=false
var powered:=false


func setup(owner_mod,meeting:bool) -> void:
	game=owner_mod
	is_meeting=meeting
	var row:=Ui.row(self)
	Ui.label(row,"规划时避碰",Ui.MUTED,13)
	row.add_child(contacts)
	contacts.item_selected.connect(changed)
	opener=Ui.button(self,"",func():panel.visible=not panel.visible)
	add_child(panel)
	panel.hide()
	panel.add_theme_constant_override("separation",6)
	panel.add_child(geometric)
	var fields:=Ui.fields(geometric,"额外完整圈数   /   最少、最多",[0,""],["0 表示允许直接转移","留空按每一段的时间和几何条件自动推算"])
	first=fields[0]
	last=fields[1]
	last.placeholder_text="自动"
	var directions:=Ui.row(geometric)
	forward.text="顺行"
	backward.text="逆行"
	directions.add_child(forward)
	directions.add_child(backward)
	dual.text="搜索多圈的两个分支"
	dual.tooltip_text="关闭时保留飞行时间曲线右支。零圈和相切解只有一个分支。"
	geometric.add_child(dual)
	altitude=Ui.fields(geometric,"最低近地点高度   /   km",[0],["相对转移中心天体表面。0 仍避开天体表面。"])[0]
	var worker_index:=geometric.get_child_count()
	workers=Ui.fields(geometric,"",[0],["同时执行的试算数"])[0]
	worker_caption=geometric.get_child(worker_index) as Label
	localize()
	workers.text_changed.connect(changed)
	var note:=Ui.label(geometric,"圈数按每段初始转移弧计算。顺行以出发轨道的角动量为准。",Ui.MUTED,13)
	note.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	var counts:=Ui.fields(panel,"搜索密度倍数   /   返回方案数",[1,3],["增加出发和飞行时间采样，正整数","保留已复核的前 N 个不同方案"])
	density=counts[0]
	results=counts[1]
	budget=Ui.fields(panel,"计算预算   /   现实秒，0 不限时",[0],["到时保留已通过复核的结果"])[0]
	continuous.text="找到足够方案后继续择优"
	continuous.tooltip_text="继续复核候选，直到搜索完毕、用尽预算或手动停止。"
	panel.add_child(continuous)
	for field in [first,last,altitude,density,results,budget]:
		field.text_changed.connect(changed)
	for field in [forward,backward,dual,continuous]:
		field.toggled.connect(changed)
	restore({})


func set_powered(value:bool) -> void:
	powered=value
	geometric.visible=not powered
	caption()


func localize() -> void:
	contacts.tooltip_text=Catalog.t("只避天体会检查本船与天体的接触。全部避碰还会避开其他船。关闭会跳过规划接触检查。实飞碰撞检测遵循本局设置。")
	if not is_meeting:
		contacts.tooltip_text+=Catalog.t("\n远航时，只有「全部避碰」会同时计算其他飞船的轨道。")
	var parallel:=Catalog.t("并行试算数") if is_meeting else Catalog.t("并行航线数")
	worker_caption.text=parallel+Catalog.t("   /   0 自动，1 单线程")


func caption() -> void:
	var turns:=Catalog.t("火炬直达") if powered else Catalog.t("%s–%s 圈")%[first.text,last.text if last.text!="" else Catalog.t("自动")]
	opener.text=Catalog.t("搜索设置   ·   %s   /   %s 案   ▾")%[turns,results.text]


func changed(_value=null) -> void:
	caption()
	game.invalidate()


func arguments() -> Dictionary:
	var data:={}
	if contacts.selected>=0:
		data.contact_mode=contact_modes[contacts.selected]
	var counts:={"density":density,"results":results}
	if not powered:
		if workers and max_workers>0:
			var value:=workers.text.strip_edges()
			if not value.is_valid_int() or value.to_int()<0 or value.to_int()>max_workers:
				game.problem(Catalog.t("并行数请填 0 至 %d 的整数，0 为自动。")%max_workers)
				return {}
			data.workers=value.to_int()
		counts.min_revs=first
		if last.text.strip_edges()!="":
			counts.max_revs=last
	for key in counts:
		var text:String=counts[key].text.strip_edges()
		var minimum:=0 if key in ["min_revs","max_revs"] else 1
		if not text.is_valid_int() or text.to_int()<minimum or text.to_int()>9007199254740991:
			game.problem(Catalog.t("圈数须为非负整数。密度和方案数须为正整数。"))
			return {}
		data[key]=text.to_int()
	if not powered:
		if data.has("max_revs") and data.max_revs<data.min_revs:
			game.problem(Catalog.t("最大圈数须不小于最小圈数。"))
			return {}
		if not forward.button_pressed and not backward.button_pressed:
			game.problem(Catalog.t("请至少选择一个转移方向。"))
			return {}
		if not altitude.text.is_valid_float() or altitude.text.to_float()<0. or not is_finite(altitude.text.to_float()*1000.):
			game.problem(Catalog.t("请填写非负的最低近地点高度。"))
			return {}
		data.min_altitude_m=altitude.text.to_float()*1000.
		data.prograde=forward.button_pressed
		data.retrograde=backward.button_pressed
		data.both_roots=dual.button_pressed
	if not budget.text.is_valid_float() or not is_finite(budget.text.to_float()) or budget.text.to_float()<0.:
		game.problem(Catalog.t("计算预算须为非负秒数，填 0 可取消时限。"))
		return {}
	data.compute_s=budget.text.to_float()
	data.continuous=continuous.button_pressed
	return data


func restore(data:Dictionary) -> void:
	var config:Dictionary=game.level.get("planning",{})
	contact_modes=config.get("contact_modes",[])
	contacts.clear()
	for mode in contact_modes:
		contacts.add_item(CONTACT_LABELS.get(mode,mode))
	contacts.select(contact_modes.find(data.get("contact_mode",config.get("contact_mode",""))))
	contacts.get_parent().visible=not contact_modes.is_empty()
	first.text=str(int(data.get("min_revs",0)))
	last.text=str(int(data.max_revs)) if data.has("max_revs") else ""
	density.text=str(int(data.get("density",1)))
	results.text=str(int(data.get("results",3)))
	if workers:
		max_workers=int(config.get("max_workers",0))
		workers.editable=max_workers>0
		workers.tooltip_text=Catalog.t("自动上限 %d 路。可手动填 1 至 %d，实际并行数取决于试算任务和可用逻辑核心数。")%[int(config.get("auto_workers",0)),max_workers]
		workers.text=str(int(data.get("workers",0)))
	budget.text=str(data.get("compute_s",20 if is_meeting else 70))
	altitude.text=str(float(data.get("min_altitude_m",0.))*.001)
	forward.set_pressed_no_signal(data.get("prograde",true))
	backward.set_pressed_no_signal(data.get("retrograde",false))
	dual.set_pressed_no_signal(data.get("both_roots",true))
	continuous.set_pressed_no_signal(data.get("continuous",false))
	caption()


func valid(data:Dictionary) -> bool:
	if data.has("contact_mode") and data.contact_mode not in contact_modes:
		return false
	for key in ["min_revs","max_revs","density","results","workers","min_altitude_m","compute_s","delay_s"]:
		if not data.has(key):
			continue
		var value=data[key]
		if not (value is int or value is float) or not is_finite(value) or value<0.:
			return false
		if key in ["min_revs","max_revs","density","results"] and (value!=floor(value) or value>9007199254740991):
			return false
		if key in ["density","results"] and value<1:
			return false
		if key=="workers" and (value!=floor(value) or value>max_workers):
			return false
	for key in ["prograde","retrograde","both_roots","continuous"]:
		if data.has(key) and not data[key] is bool:
			return false
	return data.get("max_revs",INF)>=data.get("min_revs",0) and (data.get("prograde",true) or data.get("retrograde",false))


static func describe(plan:Dictionary) -> String:
	var method:String=plan.get("method","")
	var names:={"local":Catalog.t("近距修正"),"hill":Catalog.t("CW 相对运动"),"phasing":Catalog.t("调相"),"lambert":"Lambert","torch":Catalog.t("火炬直达")}
	var parts:=PackedStringArray()
	for b in plan.get("branches",[]):
		var branch:String={"left":Catalog.t("左支"),"right":Catalog.t("右支"),"tangent":Catalog.t("相切")}.get(b.root,"")
		var sense:=Catalog.t("顺") if b.prograde else Catalog.t("逆")
		var side:=Catalog.t("长弧") if b.long_way else Catalog.t("短弧")
		parts.append(Catalog.t("%d 圈 %s行")%[int(b.revolutions),sense] if method=="phasing" else Catalog.t("%d 圈 %s行%s %s")%[int(b.revolutions),sense,side,branch])
	return str(names.get(method,method))+("   ·   "+" → ".join(parts) if not parts.is_empty() else "")
