extends SceneTree
const KIN = preload("res://kinematics.gd")


func frame() -> PackedByteArray:
	var header := JSON.stringify({"type":"state","stream_instance_id":"test","metadata_revision":2,
		"frame_sequence":10,"t":1.,"mass_kg":[5.,3.]}).to_utf8_buffer()
	var offset := (24+header.size()+7)&~7
	var packet := "TOG_KIN1".to_ascii_buffer()
	packet.resize(24)
	packet.encode_u32(8,2)
	packet.encode_u32(12,2)
	packet.encode_u32(16,header.size())
	packet.encode_u32(20,offset)
	packet.append_array(header)
	packet.resize(offset)
	packet.append_array(PackedFloat64Array([149597870700.,0.,0.,0.,0.,0.,149597870702.,0.,0.,0.,0.,0.]).to_byte_array())
	return packet


func continuity() -> bool:
	var view = preload("res://view/viewport.gd").new()
	root.add_child(view)
	view.needs_fit = false
	view.slots = {"probe":0}
	var h := {"motion_revision":1, "trajectory_break":false}
	var data := {"time_s":1., "header":h, "paused":false, "rows":PackedFloat64Array([0.,0.,0.,1.,0.,0.])}
	view.api = data
	view._sample()
	data.time_s = 1.05
	data.rows = PackedFloat64Array([.05,0.,0.,1.,0.,0.])
	view._sample()
	view.received_at = 123
	h.motion_revision = 2
	data.rows = data.rows.duplicate()
	view._sample()
	var ok: bool = view.blending and view.received_at == 123 and view.previous[0] == 0.
	data.time_s = 1.1
	h.trajectory_break = true
	data.rows = PackedFloat64Array([.1,0.,0.,101.,0.,0.])
	view._sample()
	ok = ok and not view.blending
	h.trajectory_break = false
	data.time_s = 1.15
	view._sample()
	ok = ok and view.blending
	data.rows = PackedFloat64Array([.1,0.,0.,0.,0.,0.])
	view._sample()
	ok = ok and not view.blending
	view.free()
	return ok


func _initialize() -> void:
	# The scene tree must be live for the viewport to adopt its child nodes.
	_run.call_deferred()


func _run() -> void:
	var head:=JSON.stringify({"type":"command_ack","command":"app.query","ok":true,
		"stream_instance_id":"test","metadata_revision":2,"result":{"count":1}}).to_utf8_buffer()
	var block:="TOG_QRY1".to_ascii_buffer()
	block.resize(16)
	block.encode_u32(8,head.size())
	var offset:=(head.size()+23)&~7
	block.encode_u32(12,offset)
	block.append_array(head)
	block.resize(offset)
	var bytes:=PackedFloat64Array([149597870700.,149597870702.]).to_byte_array()
	block.append_array(bytes)
	var result:=KIN.query_block(block,"test",2)
	if result.is_empty() or result.result._block!=bytes or not KIN.query_block(block,"other",2).is_empty() or not KIN.query_block(block,"test",3).is_empty():
		quit(1)
		return
	block.encode_u32(12,offset+8)
	if not KIN.query_block(block,"test",2).is_empty():
		quit(1)
		return
	var packet:=frame()
	var decoded:=KIN.decode(packet,"test",2,2,9)
	if decoded.is_empty() or decoded.rows[6]-decoded.rows[0]!=2.:
		quit(1)
		return
	var invalid := packet.duplicate()
	invalid.encode_double(invalid.size()-8,NAN)
	for bad in [KIN.decode(packet,"other",2,2,9),KIN.decode(packet,"test",1,2,9),
			KIN.decode(packet,"test",2,2,10),KIN.decode(packet,"test",2,1,9),
			KIN.decode(packet.slice(0,-1),"test",2,2,9),KIN.decode(invalid,"test",2,2,9)]:
		if not bad.is_empty():
			quit(1)
			return
	if not continuity():
		quit(1)
		return
	print("VIEWER_CODEC_OK")
	quit(0)
