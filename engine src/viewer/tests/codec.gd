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


func _initialize() -> void:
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
	print("VIEWER_CODEC_OK")
	quit(0)
