extends SceneTree

# Civilian threat-response test:
#   Godot --headless --path . -s tools/test_civ_threat.gd -- region
# Generates a world, drops a threat in a populated area, and reports how
# civilian fear/states evolve (expect flee / hide / occasional fight).

func _init() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var archetype: String = args[0] if args.size() > 0 else "region"
	var GW = root.get_node("/root/GameWorld")

	GW.world_archetype = archetype
	GW.generate()
	var civs = GW.civilians
	if civs.is_empty():
		print("no civilians"); quit(); return

	# Settle a few ticks so civilians are on their routine.
	for i in range(20):
		GW.advance_tick()

	# Pick a civilian and drop a threat right on top of its location:
	# a corpse + the armed player adjacent. Nearby civilians should panic.
	var focus = civs[0]
	GW.corpses.append({"x": focus.x, "y": focus.y})
	GW.player.x = focus.x + 1
	GW.player.y = focus.y
	print("=== threat planted at (%d,%d), %d civilians ===" % [focus.x, focus.y, civs.size()])

	for t in range(25):
		GW.advance_tick()
		# keep the player parked on the threat spot (advance_tick may not move it)
		GW.player.x = focus.x + 1
		GW.player.y = focus.y
		if t % 5 == 0 or t == 24:
			_report(civs, t)

	# Summary: how many ever entered a panic state near the threat.
	var fled := 0; var hid := 0; var fought := 0; var scared := 0
	for c in civs:
		if c.fear >= 0.35: scared += 1
		match c.state:
			"flee":  fled += 1
			"hide":  hid += 1
			"fight": fought += 1
	print("--- near-threat outcome: scared=%d flee=%d hide=%d fight=%d ---" % [
		scared, fled, hid, fought])
	quit()


func _report(civs: Array, t: int) -> void:
	var counts := {}
	var max_fear := 0.0
	for c in civs:
		counts[c.state] = int(counts.get(c.state, 0)) + 1
		max_fear = maxf(max_fear, c.fear)
	print("t+%2d  max_fear=%.2f  states=%s" % [t, max_fear, str(counts)])
