extends SceneTree
const Console = preload("res://flight/console.gd")
var sent := []
var actions := []


func _initialize() -> void:
	call_deferred("_exercise")


func _exercise() -> void:
	var panel := Console.new()
	root.add_child(panel)
	panel.configure(func(packet): sent.append(packet.request),func(role,id): actions.append([role,id]))
	panel.context(["SC-37","earth"],"SC-37","SC-37","earth","earth")
	panel.toggle_pro()
	panel._request_readout()
	assert(sent.back().op=="observe")
	var raw := FileAccess.get_file_as_string("res://sample.json")
	panel.receive({"op":"observe","request_id":sent.back().request_id,"ok":true,"data":JSON.parse_string(raw),"raw_json":raw})
	assert("SC-37" in panel.readout.text and "MJ/kg" in panel.readout.text)
	panel._freeze()
	panel.point_direction(Vector3(1,0,0))
	assert(panel.axes.selected==0 and float(panel.az.text)==90)
	panel._point()
	assert(sent.back().args.line.begins_with("point SC-37 --frame inertial"))
	panel.preview("D-01",24,"right")
	panel._request_readout()
	assert(sent.back().args.side=="after" and sent.back().args.at_s==24)
	var t := 300000000.125
	var nodes := [{"body_id":"SC-24","node_id":"other","time_s":t},
		{"body_id":"SC-37","node_id":"N01","time_s":t,"duration_s":.25}]
	panel.preview("D-01",t,"right",nodes)
	panel._request_readout()
	var args: Dictionary = sent.back().args
	assert(args.node_id=="N01" and args.edge=="start" and args.side=="after" and not args.has("at_s"))
	panel.preview("D-01",t+.25,"left",nodes)
	panel._request_readout()
	args = sent.back().args
	assert(args.node_id=="N01" and args.edge=="end" and args.side=="before" and not args.has("at_s"))
	panel.receive({"op":"observe","request_id":sent.back().request_id,"ok":true,"data":JSON.parse_string(raw),
		"raw_json":raw,"preview_id":"D-01","node_id":"N01","edge":"end","side":"before"})
	assert(panel.last_query.ends_with("--preview D-01 --node N01 --edge end --side before"))
	assert(panel.locked.raw==raw)
	panel.toggle_terminal()
	panel.command.text = "obser"
	var tab := InputEventKey.new()
	tab.pressed = true
	tab.keycode = KEY_TAB
	panel._input(tab)
	assert(panel.command.text=="observe ")
	panel._submit("focus earth")
	panel.receive({"op":"focus","ok":true,"request_id":sent.back().request_id,"status":"complete","data":{"action":"focus","body_id":"earth"}})
	assert(actions==[["focus","earth"]])
	panel.receive({"op":"proposal","request_id":"Q-1","ok":true,"data":{"proposal_id":"test","source":"external","basis_frame_seq":1,
		"body_id":"SC-37","direction":[1,0,0]}})
	assert(panel.confirm.visible and sent.back().op=="text")
	panel._decide(false)
	assert(sent.back().op=="proposal.reject")
	panel.replaying = func(): return true
	panel._point()
	panel._submit("point SC-37 --frame inertial --vector 1,0,0")
	assert(sent.back().op=="proposal.reject")
	panel.reset()
	assert(not panel.active and not panel.confirm.visible and panel.locked.is_empty())
	print("FLIGHT_CONSOLE_OK")
	quit()
