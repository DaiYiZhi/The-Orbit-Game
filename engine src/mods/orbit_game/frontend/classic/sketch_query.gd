extends RefCounted
## At most one wire request, one running display job and one unsent edit.
## The live command slot stays available for pause, review and confirmation.
const SUBMIT_MS := 45
const POLL_MS := 16
var request := ""
var job := 0
var pending := {}
var version := 0
var sent := -1
var next_submit := 0
var next_poll := 0
var polling := false
var failed := false
var isolated := false


func reset() -> void:
	version += 1
	pending = {}
	job = 0
	failed = false
	isolated = false


func offer(args: Dictionary) -> void:
	reset()
	pending = args


func tick(game) -> void:
	if request!="" or (job==0 and pending.is_empty()) or not game.api.idle():
		return
	if game._pending!="" or game._clock_request!="" or game._cruise or game.searching or game.ui.model.steering.busy():
		return
	var now := Time.get_ticks_msec()
	polling = job!=0
	if now<(next_poll if polling else next_submit):
		return
	var verb := "sketch.poll" if polling else "sketch"
	var args := {"serial":job} if polling else pending
	sent = version
	request = game.api.send("app.query",{"verb":verb,"args":args,"accept_block":true})
	if not polling:
		next_submit = now+SUBMIT_MS
	next_poll = now+POLL_MS


func receive(packet: Dictionary) -> bool:
	request = ""
	if sent!=version:
		return false
	var result: Dictionary = packet.get("result",{}) if packet.get("result") is Dictionary else {}
	if packet.get("ok",false):
		if not polling and result.has("serial"):
			job = int(result.serial)
			return false
		if polling and result.has("ready") and not result.ready:
			return false
	job = 0
	pending = {}
	failed = not packet.get("ok",false) or result.get("points",[]).is_empty()
	isolated = result.get("isolated",false)
	return true
