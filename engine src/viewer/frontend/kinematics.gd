extends RefCounted
## Validate the entire layout before publishing anything to the scene.
const MAGIC := "TOG_KIN1"
const MAX_BODIES := 4096
const MAX_BYTES := 8 * 1024 * 1024


## An application block is one query receipt, never a live frame. Keep the
## typed payload opaque until the receiving application verifies its layout.
static func query_block(packet:PackedByteArray,session:String,revision:int) -> Dictionary:
	if packet.size()<=16 or packet.size()>MAX_BYTES or packet.slice(0,8).get_string_from_ascii()!="TOG_QRY1":
		return {}
	var length:=packet.decode_u32(8)
	var offset:=packet.decode_u32(12)
	if offset!=((16+length+7)&~7) or offset>=packet.size():
		return {}
	var head=JSON.parse_string(packet.slice(16,16+length).get_string_from_utf8())
	if not head is Dictionary or head.get("type")!="command_ack" or head.get("command")!="app.query" or head.get("ok")!=true:
		return {}
	if head.get("metadata_revision")!=revision or head.get("stream_instance_id")!=session or not head.get("result") is Dictionary:
		return {}
	head.result._block=packet.slice(offset)
	return head


static func finite_number(x) -> bool:
	return (x is float or x is int) and is_finite(float(x))


static func numeric_row(values, width: int) -> bool:
	if not values is Array or values.size() != width:
		return false
	for value in values:
		if not finite_number(value):
			return false
	return true


static func decode(packet: PackedByteArray, session: String, revision: int, count: int, previous: int) -> Dictionary:
	if packet.size()<24 or packet.size()>MAX_BYTES or packet.slice(0,8).get_string_from_ascii()!=MAGIC:
		return {}
	var length := packet.decode_u32(16)
	var offset := packet.decode_u32(20)
	if packet.decode_u32(8)!=revision or packet.decode_u32(12)!=count or count>MAX_BODIES:
		return {}
	if offset!=((24+length+7)&~7) or offset+48*count!=packet.size():
		return {}
	var h = JSON.parse_string(packet.slice(24,24+length).get_string_from_utf8())
	if not h is Dictionary or h.get("type")!="state" or h.get("stream_instance_id")!=session:
		return {}
	if h.get("metadata_revision")!=revision or not finite_number(h.get("t")) or h.t<0:
		return {}
	if not finite_number(h.get("frame_sequence")) or h.frame_sequence<=previous or h.frame_sequence!=int(h.frame_sequence):
		return {}
	if h.has("trajectory_break") and not h.trajectory_break is bool:
		return {}
	if not numeric_row(h.get("mass_kg"),count):
		return {}
	if h.has("inertia_kg_m2"):
		if not h.inertia_kg_m2 is Dictionary or h.inertia_kg_m2.size()>count:
			return {}
		for tensor in h.inertia_kg_m2.values():
			if not numeric_row(tensor,6):
				return {}
	for k in ["orientation_xyzw","angular_velocity_rad_s","angular_momentum_kg_m2_s","centers_m"]:
		if h.has(k):
			if not h[k] is Array or h[k].size()!=count:
				return {}
			for v in h[k]:
				if not numeric_row(v,4 if k=="orientation_xyzw" else 3):
					return {}
	var rows := packet.slice(offset).to_float64_array()
	if rows.size()!=count*6:
		return {}
	for value in rows:
		if not is_finite(value):
			return {}
	return {"header":h,"rows":rows}
