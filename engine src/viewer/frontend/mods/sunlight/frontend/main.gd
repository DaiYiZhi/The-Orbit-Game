extends "res://styles/panel.gd"

var vector := []
var pressure := []


func mount(host) -> void:
	setup(host,"sunlight","光压与外力",Ui.AMBER)
	vector = Ui.fields(controls,"恒定外力   X / Y / Z   ·   N",[80,0,0],["Fx","Fy","Fz"])
	action(controls,"施加惯性系外力",_force,true)
	pressure = Ui.fields(controls,"受光面积 m²   /   1 AU 光压 Pa",[20,"1e-18"],["面积","光压"])
	Ui.label(controls,"默认光压适用于小尺度演示。",Ui.MUTED,12)
	var line := Ui.row(controls)
	action(line,"启用光压",_enable)
	action(line,"关闭",func(): submit("disable",[]))
	_sync()


func _force() -> void:
	var values := Ui.values(vector)
	if values.is_empty():
		message("请输入三个有效的力分量。",true)
		return
	submit("force",values)


func _enable() -> void:
	var values := Ui.values(pressure)
	if values.is_empty() or values[0] <= 0. or values[1] <= 0.:
		message("面积与光压必须为正值。",true)
		return
	if api.body("sun").is_empty() or api.selected == "sun":
		message("光压需要名为 sun 的独立光源。",true)
		return
	var slot := int(api.body(api.selected).idx)*6
	var origin := int(api.body("sun").idx)*6
	var r2 := 0.
	for i in 3:
		var difference: float = api.rows[slot+i] - api.rows[origin+i]
		r2 += difference*difference
	if r2 <= 0.:
		message("物体与光源不能重合。",true)
		return
	submit("enable",values)
