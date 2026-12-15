extends RefCounted
## One active deployment at a time. Only shared sessions may reconnect.
enum Source { MENU, TUTORIAL, LOCAL, SHARED }

const TIMEOUT_MS := 15000
var feed = preload("res://flight/stream.gd").new()
var source := Source.MENU
var scene_id := ""
var deadline := 0
var preparing_s := -1
var discovering := false
var generation := 0


func _init() -> void:
	feed.lost.connect(_on_loss)
	feed.message.connect(_preparation)


func _preparation(packet: Dictionary) -> void:
	if (source==Source.LOCAL and deadline and not feed.ready and packet.get("type")=="flight.preparing"
			and packet.get("scene")==scene_id):
		preparing_s = int(packet.get("elapsed_s",0))
		# Renew only while our authenticated local server is still reporting work.
		deadline = Time.get_ticks_msec()+TIMEOUT_MS


func streaming() -> bool:
	return source in [Source.LOCAL,Source.SHARED]


func _on_loss() -> void:
	if streaming() and not deadline:
		deadline = Time.get_ticks_msec()+TIMEOUT_MS


func close() -> void:
	generation += 1
	source = Source.MENU
	scene_id = ""
	preparing_s = -1
	deadline = 0
	feed.url = ""
	feed.close()
	feed.scene = ""


func open(id: String, scene: Dictionary, shared_port: int) -> String:
	match "shared" if id=="live" else scene.get("source",""):
		"shared":
			if shared_port<1 or shared_port>65535:
				return "请先在启动页开启共享实况，再点击连接。"
			source = Source.SHARED
			feed.url = "ws://127.0.0.1:%d/ws"%shared_port
		"rail":
			var port := OS.get_environment("THE_ORBIT_GAME_FLIGHT_PORT").to_int()
			if port<1 or port>65535 or OS.get_environment("THE_ORBIT_GAME_FLIGHT_KEY").is_empty():
				return "需要从启动页启动本机场景"
			source = Source.LOCAL
			feed.scene = id
			feed.url = "ws://127.0.0.1:%d/flight"%port
		"tutorial":
			source = Source.TUTORIAL
		_:
			return "未找到指定的关卡。"
	scene_id = id
	if streaming():
		feed.reconnect_at = 0
		deadline = Time.get_ticks_msec()+TIMEOUT_MS
	return ""


func first_snapshot() -> bool:
	if not deadline or not feed.ready:
		return false
	deadline = 0
	preparing_s = -1
	return true


func poll() -> bool:
	if not streaming():
		return true
	feed.poll()
	return not feed.url.is_empty() and (deadline==0 or Time.get_ticks_msec()<deadline)


func discover(parent: Node) -> int:
	var operator_port := OS.get_environment("THE_ORBIT_GAME_OPERATOR_PORT").to_int()
	if operator_port<1 or operator_port>65535:
		return 0
	discovering = true
	var request := HTTPRequest.new()
	request.timeout = 3
	request.max_redirects = 0
	parent.add_child(request)
	var port := 0
	if request.request("http://127.0.0.1:%d/flight/live"%operator_port)==OK:
		var reply: Array = await request.request_completed
		if reply[1]==200:
			var data = JSON.parse_string(reply[3].get_string_from_utf8())
			if data is Dictionary and data.get("port") is float and data.port==int(data.port):
				port = int(data.port)
	request.queue_free()
	discovering = false
	return port if port>0 and port<=65535 else 0
