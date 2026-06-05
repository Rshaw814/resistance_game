extends SceneTree
func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	GW.world_archetype = "region"
	GW.generate()
	print("=== region civilians=%d markets=%d parks=%d bars=%d churches=%d ===" % [
		GW.civilians.size(), GW.markets.size(), GW.parks.size(), GW.bars.size(), GW.churches.size()])
	# Run a day, sample destination-kind distribution at day and night.
	for sample in [["DAY", 0.45], ["NIGHT", 0.80]]:
		# advance to target tod
		var target_tick = int(float(sample[1]) * GW.DAY_TICKS)
		# fresh-ish: just advance many ticks and read at the moment tod≈target
		var counts = {}
		# advance until tod close to target
		for i in range(GW.DAY_TICKS):
			GW.advance_tick()
			if abs(GW.time_of_day() - float(sample[1])) < 0.01:
				break
		for c in GW.civilians:
			if not c.is_alive(): continue
			counts[c.state] = int(counts.get(c.state,0)) + 1
		print("%s tod=%.2f states=%s" % [sample[0], GW.time_of_day(), str(counts)])
	quit()
