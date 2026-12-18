extends VBoxContainer
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Shared controls for the transfer and relative-flight planners.
const Ui=preload("res://styles/widgets.gd")
var game
var objective:=OptionButton.new()
var budget:LineEdit
var reserve:LineEdit
var remaining:Label
const KEYS:=["min_dv","earliest","shortest","balanced"]


func setup(owner_mod) -> void:
	game=owner_mod
	var bar:=Ui.row(self)
	Ui.label(bar,"优先目标",Ui.MUTED,13)
	bar.add_child(objective)
	objective.size_flags_horizontal=Control.SIZE_EXPAND_FILL
	objective.add_item("最低 Δv")
	objective.add_item("最早到达")
	objective.add_item("最短在途")
	objective.add_item("均衡")
	objective.get_popup().set_item_tooltip(1,"包含等待时间，从当前时刻到抵达。")
	objective.get_popup().set_item_tooltip(2,"只比较出发到到达的航程。")
	objective.tooltip_text="在可用窗口及预算内排序，仍须通过轨迹和燃料复核。"
	var pair:=Ui.fields(self,"Δv 上限 m/s   /   保留燃料 kg",["",0],["留空按实际余量","结束时至少保留"])
	budget=pair[0]
	reserve=pair[1]
	remaining=Ui.label(self,"",Ui.CYAN,13)
	remaining.autowrap_mode=TextServer.AUTOWRAP_WORD_SMART
	for field in [budget,reserve]:
		field.text_changed.connect(_changed)
	objective.item_selected.connect(_changed)


func _changed(_value=null) -> void:
	refresh()
	game.invalidate()


func refresh() -> void:
	if game.pilot=="" or not game.api.ready_state:
		return
	var ship:Dictionary=game.api.body(game.pilot)
	if ship.is_empty() or game.api.header.get("mass_kg",[]).size()<=int(ship.idx):
		return
	var total:=float(game.api.header.mass_kg[ship.idx])
	var dry:=float(ship.tags.dry_kg)
	var kept:=reserve.text.to_float()
	if total<=0. or dry<=0. or not is_finite(kept) or kept<0. or kept>total-dry:
		remaining.text=Catalog.t("保留量须在 0 至 %.3f kg 之间。")%maxf(0.,total-dry)
		return
	var ve:=float(ship.tags.isp_s)*9.80665
	var limit:float=ve*log(total/(dry+kept))
	if budget.text.is_valid_float():
		limit=minf(limit,budget.text.to_float())
	remaining.text=Catalog.t("余油 %.2f kg   ·   当前 Δv %.2f m/s\n本次可用 %.2f m/s")%[total-dry,ve*log(total/dry),maxf(0.,limit)]


func arguments(per_ship:=false) -> Dictionary:
	var args:={"objective":KEYS[objective.selected]}
	for field in [budget,reserve]:
		var value:String=field.text.strip_edges()
		if value=="":
			continue
		if not value.is_valid_float() or not is_finite(value.to_float()) or value.to_float()<0.:
			game.problem(Catalog.t("Δv 上限和保留燃料必须是非负数。"))
			return {}
		args["budget_m_s" if field==budget else "reserve_kg"]=value.to_float()
	var ship:Dictionary=game.api.body(game.pilot)
	if not per_ship and not ship.is_empty() and args.has("reserve_kg"):
		var fuel:=float(game.api.header.mass_kg[ship.idx])-float(ship.tags.dry_kg)
		if args.reserve_kg>fuel:
			game.problem(Catalog.t("保留燃料超过本船剩余的 %.3f kg。")%fuel)
			return {}
	return args


func restore(data:Dictionary) -> void:
	objective.select(maxi(0,KEYS.find(data.get("objective","min_dv"))))
	budget.text=str(data.get("budget_m_s",""))
	reserve.text=str(data.get("reserve_kg",0))
	refresh()


func report(review:Dictionary) -> String:
	var out:="\n"+(Catalog.t("固定时间") if objective.disabled else objective.get_item_text(objective.selected))+Catalog.t("   /   估算预算内 %d / %d")%[int(review.affordable),int(review.candidates)]
	out+=Catalog.t("\n最低估算 %.3f m/s   ·   上限 %.3f m/s")%[review.minimum_estimate_m_s,review.available_dv_m_s]
	if not objective.disabled and review.earliest_estimate_s>0.:
		var t:=float(review.earliest_estimate_s)
		out+=Catalog.t("\n预算内最早估算 T+")+(Catalog.t("%.5f 天")%(t/86400.) if t>=86400. else "%.3f s"%t)
	out+=Catalog.t("\n预计用油 %.3f kg   ·   余油 %.3f kg")%[review.fuel_kg,review.remaining_kg]
	return out
