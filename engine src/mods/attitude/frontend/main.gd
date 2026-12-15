extends "res://styles/panel.gd"

var angles := []
var gains := []


func mount(host) -> void:
	setup(host,"attitude","姿态保持",Ui.BLUE)
	angles = Ui.fields(controls,"目标转角   X / Y / Z   ·   °",[0,0,75],["X","Y","Z"])
	gains = Ui.fields(controls,"比例增益 Kp   /   角速度阻尼 Kd",[2,1],["Kp","Kd"])
	var line := Ui.row(controls)
	action(line,"保持姿态",_hold,true)
	action(line,"解除",func(): submit("stop",[]))
	_sync()


func _hold() -> void:
	var a := Ui.values(angles)
	var k := Ui.values(gains)
	if a.is_empty() or k.is_empty() or k[0] < 0. or k[1] < 0.:
		message("请检查转角和非负控制增益。",true)
		return
	# Compose the intrinsic rotations in XYZ order using scalar doubles.
	# A float32 Quaternion may fail the backend's unit norm check.
	var x := deg_to_rad(float(a[0]))*.5
	var y := deg_to_rad(float(a[1]))*.5
	var z := deg_to_rad(float(a[2]))*.5
	var q := [
		sin(x)*cos(y)*cos(z)+cos(x)*sin(y)*sin(z),
		cos(x)*sin(y)*cos(z)-sin(x)*cos(y)*sin(z),
		cos(x)*cos(y)*sin(z)+sin(x)*sin(y)*cos(z),
		cos(x)*cos(y)*cos(z)-sin(x)*sin(y)*sin(z),
		k[0],k[1]
	]
	submit("hold",q)
