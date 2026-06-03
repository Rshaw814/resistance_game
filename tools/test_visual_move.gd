extends SceneTree

# Loads the real Main scene, switches to region, drives ticks, and samples a
# guard's VISUAL body position to see whether it actually moves.

func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	root.add_child(load("res://scenes/Main.tscn").instantiate())
	await process_frame
	await process_frame

	GW.world_archetype = "region"
	GW.generate()
	await process_frame
	await process_frame

	var mgr = root.get_node("Main/PatrolManager3D")
	if mgr == null:
		print("no PatrolManager3D"); quit(); return

	# Grab a living guard + its visual.
	var pid := -1
	for p in GW.patrols:
		if p.is_alive(): pid = p.id; break
	var vis = mgr.get_visual(pid)
	if vis == null:
		print("no visual for guard %d" % pid); quit(); return

	var p0 = _agent_pos(GW, pid)
	var v0 = (vis as Node3D).global_position
	print("guard %d  start: logical=%s  visual=%s  _agent_ref=%s" % [
		pid, str(p0), str(v0), str(vis._agent_ref != null)])

	# Drive 40 ticks, letting frames run so _process lerps the body.
	for t in range(40):
		GW.advance_tick()
		for _f in range(4):
			await process_frame
		if t % 10 == 9:
			var pl = _agent_pos(GW, pid)
			var vv = (vis as Node3D).global_position
			print("  t+%2d  logical=%s  visual=(%.1f,%.1f,%.1f)  target=%s" % [
				t + 1, str(pl), vv.x, vv.y, vv.z, str(vis._target)])
	quit()


func _agent_pos(GW, pid: int) -> Vector2i:
	for p in GW.patrols:
		if p.id == pid:
			return Vector2i(p.x, p.y)
	return Vector2i(-1, -1)
