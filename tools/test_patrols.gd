extends SceneTree

func _init() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var archetype: String = args[0] if args.size() > 0 else "region"
	var GW = root.get_node("/root/GameWorld")
	GW.world_archetype = archetype
	GW.generate()

	var pats = GW.patrols
	print("=== %s  patrols=%d ===" % [archetype, pats.size()])
	# Route stats
	var empty_routes := 0; var short_routes := 0
	for p in pats:
		var rl: int = p.patrol_route.size()
		if rl == 0: empty_routes += 1
		elif rl < 3: short_routes += 1
	print("routes: empty=%d  short(<3)=%d" % [empty_routes, short_routes])

	# Snapshot positions, advance, count movers.
	var start := {}
	for p in pats: start[p.id] = Vector2i(p.x, p.y)
	for t in range(60):
		GW.advance_tick()
	var moved := 0
	for p in pats:
		if Vector2i(p.x, p.y) != start.get(p.id, Vector2i(p.x, p.y)):
			moved += 1
	print("patrols that moved after 60 ticks: %d / %d" % [moved, pats.size()])

	# Sample a few patrol details.
	for i in range(mini(5, pats.size())):
		var p = pats[i]
		print("  guard %d  pos=(%d,%d)  route_len=%d  action=%s  group=%s" % [
			p.id, p.x, p.y, p.patrol_route.size(),
			str(p.current_action), str(p.guard_group)])
	quit()
