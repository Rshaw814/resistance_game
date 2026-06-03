extends SceneTree

# Headless civilian movement test:
#   Godot --headless --path . -s tools/test_civilians.gd -- region
# Generates a world, advances ticks across a day, reports movement + states.

func _init() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var archetype: String = args[0] if args.size() > 0 else "region"
	var GameWorld = root.get_node("/root/GameWorld")

	GameWorld.world_archetype = archetype
	GameWorld.generate()
	var civs = GameWorld.civilians
	print("=== %s  civilians=%d  DAY_TICKS=%d ===" % [
		archetype, civs.size(), GameWorld.DAY_TICKS])

	# Snapshot starting positions.
	var start_pos := {}
	for c in civs:
		start_pos[c.id] = Vector2i(c.x, c.y)

	# Advance ~1.2 days of ticks, sampling state distribution periodically.
	var total: int = int(GameWorld.DAY_TICKS * 1.2)
	for t in range(total):
		GameWorld.advance_tick()
		if t % 60 == 0 or t == total - 1:
			_report(GameWorld, civs, t)

	# How many civilians ever moved from their start tile?
	var moved: int = 0
	for c in civs:
		if Vector2i(c.x, c.y) != start_pos.get(c.id, Vector2i(c.x, c.y)):
			moved += 1
	print("--- civilians that moved from start: %d / %d ---" % [moved, civs.size()])
	quit()


func _report(GameWorld, civs: Array, t: int) -> void:
	var counts := {}
	for c in civs:
		counts[c.state] = int(counts.get(c.state, 0)) + 1
	print("tick %4d  tod=%.2f  states=%s" % [
		GameWorld.sim_tick, GameWorld.time_of_day(), str(counts)])
