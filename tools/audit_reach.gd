extends SceneTree

# Reachability audit:
#   Godot --headless --path . -s tools/audit_reach.gd -- region
# Reports disconnected passable pockets, unreachable objective/civic access
# tiles, and any civilian whose home→work path does not exist.

func _init() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var archetype: String = args[0] if args.size() > 0 else "region"
	var GW = root.get_node("/root/GameWorld")
	var CS = root.get_node("/root/CivilianSystem")

	GW.world_archetype = archetype
	GW.generate()
	var w: int = GW.width
	var h: int = GW.height
	var world = GW.world

	# 1. Largest passable component vs total passable (disconnected pockets).
	var total_pass: int = 0
	for y in range(h):
		for x in range(w):
			if (world[y][x] as Tile).is_passable():
				total_pass += 1
	var ps = Constants.PLAYER_START
	var reach: Dictionary = GW._flood_reachable(ps)
	print("=== %s reachability ===" % archetype)
	print("passable tiles: %d   reachable from player start: %d   isolated: %d (%.1f%%)" % [
		total_pass, reach.size(), total_pass - reach.size(),
		100.0 * float(total_pass - reach.size()) / float(maxi(total_pass, 1))])

	# 2. Objective/building access tiles not in the player-reachable component.
	var bad_obj: int = 0
	for b in GW.buildings:
		var at: Vector2i = b.get("access_tile", Vector2i(-1, -1))
		if at.x >= 0 and not reach.has(at):
			bad_obj += 1
			print("  UNREACHABLE objective: %s @ %s" % [b.get("type","?"), str(at)])
	print("objective sites unreachable: %d / %d" % [bad_obj, GW.buildings.size()])

	# 3. Civilians: home→work path existence + both endpoints in player component.
	var no_path: int = 0
	var home_isolated: int = 0
	var work_isolated: int = 0
	for c in GW.civilians:
		if not reach.has(c.home_tile):
			home_isolated += 1
		if not reach.has(c.work_tile):
			work_isolated += 1
		if CS._bfs_path(world, c.home_tile, c.work_tile).is_empty() \
				and c.home_tile != c.work_tile:
			no_path += 1
	print("civilians: %d   home unreachable: %d   work unreachable: %d   no home→work path: %d" % [
		GW.civilians.size(), home_isolated, work_isolated, no_path])
	quit()
