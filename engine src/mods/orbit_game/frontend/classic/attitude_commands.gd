extends RefCounted
## One in-flight command and the most recent unsent intent per vessel.
## In live flight the Viewer grants frame credit just before snapshot.emit().
var request:=""
var resume_after_stop:=false
var _sent:Dictionary={}
var _waiting:Dictionary={}


func busy() -> bool:
	return request!="" or not _waiting.is_empty()


func queue(api,id:String,q:Array=[],tracking:Dictionary={}) -> void:
	_waiting[id]={"id":id,"q":q,"tracking":tracking,"revision":api.header.metadata_revision}


func dispatch(api,after_frame:=false) -> bool:
	if request!="" or _waiting.is_empty() or (not api.paused and not after_frame):
		return true
	if not api.idle():
		return true
	var id:String=_waiting.keys()[0]
	var cmd:Dictionary=_waiting[id]
	_waiting.erase(id)
	if cmd.revision!=api.header.metadata_revision:
		return true
	var verb:="stop" if cmd.q.is_empty() else "hold"
	# A new live frame can already be pending while the Viewer is drawing
	# the previous one. A timing command is accepted with outstanding credit.
	# Serialize stop behind it, so no further tick can race the release.
	if verb=="stop" and not api.paused and api.until_s<=0.:
		if api.send("runtime_timing",{"paused":true})=="":
			return false
		resume_after_stop=true
	request=api.mod_command("attitude",verb,id,cmd.q)
	if request=="":
		resume_after_stop=false
		return false
	cmd.frame=api.header.frame_sequence
	_sent=cmd
	return true


func receive(packet:Dictionary) -> Dictionary:
	if request=="" or request!=packet.request_id:
		return {}
	request=""
	var cmd:=_sent
	_sent={}
	# A slow frame can put the next publication ahead of our write. Retry
	# only an explicitly rejected request on a newer frame, never a lost ACK.
	if not packet.ok and packet.get("error")=="command_rejected" and packet.frame_sequence>cmd.frame and not cmd.has("retry"):
		if not _waiting.has(cmd.id):
			cmd.retry=true
			_waiting[cmd.id]=cmd
		return {}
	return cmd
