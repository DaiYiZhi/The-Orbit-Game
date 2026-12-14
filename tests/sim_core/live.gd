extends SceneTree
## Exercise the production flight decoder, its frame credit and the native control owner.
var feed = preload("res://flight/stream.gd").new()
var frames := 0
var first_tick := -1
var replies := {}
var deadline := 0


func _initialize():
	feed.url = OS.get_cmdline_user_args()[0]
	feed.snapshot.connect(observe)
	feed.message.connect(receive)
	deadline = Time.get_ticks_msec() + 35000
	run.call_deferred()


func observe():
	if feed.frame.has("tick") and feed.frame.has("frame_sequence"):
		if first_tick == -1:
			first_tick = int(feed.frame.tick)
		frames += 1


func receive(packet):
	if packet.type in ["sim_core_ack", "maneuver_result", "runtime_timing"] and packet.get("request_id"):
		replies[packet.request_id] = packet


func until(condition: Callable, stage: String):
	while not condition.call():
		if Time.get_ticks_msec() >= deadline:
			push_error("Timed out at %s after %d frames. %s" % [stage, frames, feed.error])
			quit(1)
			return
		feed.poll()
		await process_frame


func call_owner(action: String, fields: Dictionary):
	var id: String = feed.command(action, fields)
	await until(func(): return replies.has(id), action)
	var result: Dictionary = replies[id]
	assert(result.ok, str(result))
	return result


func run():
	await until(func(): return feed.ready and frames >= 30, "live roster")
	assert(int(feed.info.total_sim_entities) == 10000 and feed.order.size() == 512)
	assert(feed.rows.size() == 512 * 6 and int(feed.frame.tick) > first_tick)
	var target: String = feed.info.maneuver_capabilities.target_ids[0]
	await call_owner("future_settings", {"future_horizon":600, "future_samples":64,
			"future_priority_body_ids":[target], "reference_body_id":feed.order[0]})
	await until(func(): return feed.tracks.has(target), "craft prediction")
	assert(feed.tracks[target].stride == 7 and feed.tracks[target].a.size() >= 14)
	await call_owner("runtime_timing", {"paused":true})
	assert(feed.timing.paused)
	var plan := {"schema":"the_orbit_game.maneuver-plan.v1", "id":"live", "name":"Demo",
			"revision":1, "body_id":target, "segments":[{"id":"burn", "kind":"impulse",
			"start_s":0, "isp_s":300, "delta_v_m_s":0.25, "direction":{"mode":"vector","vector":[1,0,0]}}]}
	var preview = await call_owner("maneuver.preview", {"body_id":target, "plan":plan,
			"samples":5, "horizon_s":2})
	assert(preview.preview.nodes[0].node_id == "burn")
	var committed = await call_owner("maneuver.commit", {"body_id":target,
			"preview_token":preview.preview_token})
	assert(committed.revision > preview.revision)
	feed.close()
	print("LIVE_OK ", frames)
	quit(0)
