extends RefCounted
## One in-flight command and the most recent unsent intent per vessel.
var request:=""
var resume_pending:=false
var _resuming:=false
var _sent:Dictionary={}
var _waiting:Dictionary={}


func busy() -> bool:
	return request!="" or not _waiting.is_empty() or _resuming


func queue(api,id:String,q:Array=[],tracking:Dictionary={}) -> void:
	_waiting[id]={"id":id,"q":q,"tracking":tracking,"revision":api.header.metadata_revision}


func dispatch(api,after_frame:=false) -> bool:
	if request!="" or _resuming or _waiting.is_empty() or not api.idle() or api.until_s>0.:
		return true
	var id:String=_waiting.keys()[0]
	var cmd:Dictionary=_waiting[id]
	if cmd.revision!=api.header.metadata_revision:
		_waiting.erase(id)
		resume_pending=false
		return true
	# The next publication can outrun even a command sent from snapshot.
	# Only timing commands are accepted with an unacknowledged frame.
	# Wait for a confirmed pause, then drain the latest intent per vessel.
	if not api.paused:
		# Let the simulation advance between bursts of live input.
		if not after_frame or resume_pending:
			return true
		request=api.send("runtime_timing",{"paused":true})
		resume_pending=request!=""
		if not resume_pending:
			_waiting.clear()
		return resume_pending
	_waiting.erase(id)
	var verb:="stop" if cmd.q.is_empty() else "hold"
	request=api.mod_command("attitude",verb,id,cmd.q)
	if request=="":
		resume_pending=false
		return false
	_sent=cmd
	return true


func resume(api) -> String:
	var key:String=api.send("runtime_timing",{"paused":false})
	_resuming=key!=""
	resume_pending=_resuming
	return key


func timing_changed(paused:bool) -> void:
	if _resuming and not paused:
		_resuming=false
		resume_pending=false


func cancel_resume() -> bool:
	var already_sent:=_resuming
	_resuming=false
	resume_pending=false
	return already_sent


func receive(packet:Dictionary) -> Dictionary:
	if request=="" or request!=packet.request_id:
		return {}
	request=""
	if not packet.ok:
		resume_pending=false
	if _sent.is_empty():
		if not packet.ok:
			_waiting.clear()
			return {"pause_failed":true}
		return {}
	var cmd:=_sent
	_sent={}
	return cmd
