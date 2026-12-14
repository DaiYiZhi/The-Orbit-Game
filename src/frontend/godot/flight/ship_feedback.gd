extends RefCounted
## Optional, read-only consumer for one ship. No polling, UI or simulation logic.
signal received(snapshot: Dictionary, changes: Array)
signal rejected(reason: String)

const SCHEMA := "the_orbit_game.ship-feedback.v1"
const COMMAND := "flight.feedback"
var _stream: WeakRef
var _pending := ""
var _body := ""
var _session := ""
var _baseline := {}
var _resync := false


func _init(stream) -> void:
	_stream = weakref(stream)
	stream.message.connect(_receive)
	stream.catalog.connect(clear)
	stream.lost.connect(clear)


func clear() -> void:
	_pending = ""
	_body = ""
	_session = ""
	_baseline = {}
	_resync = false


func request(body_id: String) -> String:
	var stream = _stream.get_ref()
	if not stream or not stream.ready or not _pending.is_empty() or body_id.is_empty():
		return ""
	if stream.scene.is_empty() or not stream.replay.is_empty():
		return ""
	var caps: Dictionary = stream.info.get("ship_feedback",{})
	if caps.get("schema")!=SCHEMA or caps.get("command")!=COMMAND:
		return ""
	var session: String = stream.info.stream_instance_id
	if _session!=session or _body!=body_id:
		clear()
	_session = session
	_body = body_id
	var fields := {"body_id":body_id}
	if not _baseline.is_empty() and not _resync:
		# Godot decodes JSON numbers as floats. Send a JSON integer cursor.
		fields.after = int(_baseline.sequence)
		fields.catalog_revision = _baseline.catalog_revision
	_pending = stream.command(COMMAND,fields)
	return _pending


func _receive(packet: Dictionary) -> void:
	if _pending.is_empty() or packet.get("request_id")!=_pending or packet.get("type")!="command_ack":
		return
	if packet.get("stream_instance_id")!=_session or packet.get("command")!=COMMAND:
		return
	_pending = ""
	if packet.get("ok")!=true:
		rejected.emit(str(packet.get("error","部件状态不可用")))
		return
	var data = packet.get("feedback")
	if not data is Dictionary or not _apply(data):
		_resync = true
		rejected.emit("部件数据不连续，下次查询将请求完整快照")
		return
	_resync = false
	received.emit(_baseline.duplicate(true),data.get("changes",[]).duplicate(true))


func _counter(value) -> bool:
	return (value is int or value is float) and is_finite(value) and value>=0 and value<=9007199254740991 and value==floor(value)


func _valid_frame(basis) -> bool:
	if not basis is Dictionary or basis.get("stream_instance_id")!=_session:
		return false
	if not (basis.get("t") is int or basis.get("t") is float) or not is_finite(basis.t) or basis.t<0:
		return false
	for field in ["frame_sequence","motion_revision","origin_revision","context_revision"]:
		if not _counter(basis.get(field)):
			return false
	return true


func _valid(row) -> bool:
	if not row is Dictionary or not row.get("part_id") is String or row.part_id.is_empty():
		return false
	if not row.get("status") in ["unknown","intact","damaged","offline"] or not row.has("integrity"):
		return false
	var fraction = row.integrity
	return fraction==null or (row.status!="unknown" and (fraction is int or fraction is float) and fraction>=0 and fraction<=1)


func _apply(data: Dictionary) -> bool:
	if (data.get("schema")!=SCHEMA or not _valid_frame(data) or data.get("body_id")!=_body
			or not data.get("catalog_revision") is String or not data.get("ship_type") is String
			or not _counter(data.get("sequence"))):
		return false
	if not _baseline.is_empty() and (data.frame_sequence<_baseline.frame_sequence or data.sequence<_baseline.sequence):
		return false
	var parts := {}
	match data.get("mode"):
		"snapshot":
			if not data.get("parts") is Array or data.parts.is_empty() or data.has("changes"):
				return false
			for part in data.parts:
				if not _valid(part) or not part.get("name") is String or parts.has(part.part_id):
					return false
				parts[part.part_id] = part.duplicate()
		"delta":
			if (_baseline.is_empty() or _resync or data.catalog_revision!=_baseline.catalog_revision
					or data.ship_type!=_baseline.ship_type or data.get("after")!=_baseline.sequence
					or not data.get("changes") is Array):
				return false
			parts = _baseline.parts.duplicate()
			var seq: int = int(_baseline.sequence)
			var last_frame: int = int(_baseline.frame_sequence)
			for event in data.changes:
				seq += 1
				if not event is Dictionary or event.get("sequence")!=seq or not _valid(event.get("condition")):
					return false
				var basis = event.get("frame")
				if not _valid_frame(basis) or basis.frame_sequence<last_frame or basis.frame_sequence>data.frame_sequence:
					return false
				last_frame = int(basis.frame_sequence)
				var row: Dictionary = event.condition
				if not parts.has(row.part_id):
					return false
				parts[row.part_id] = parts[row.part_id].merged({"status":row.status,"integrity":row.integrity},true)
			if seq!=data.sequence:
				return false
		_:
			return false
	_baseline = data.duplicate()
	_baseline.erase("changes")
	_baseline.parts = parts
	return true
