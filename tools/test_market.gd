extends SceneTree
func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	var TF = root.get_node("/root/TrafficField")
	GW.world_archetype = "region"
	GW.generate()
	print("=== region civilians=%d markets=%d ===" % [GW.civilians.size(), GW.markets.size()])

	var tod := 0.75   # leisure hours — crowds out and about
	# Map-wide average normalcy over developed tiles (sampled).
	var sum := 0.0; var n := 0; var peak := 0.0
	for y in range(0, GW.height, 3):
		for x in range(0, GW.width, 3):
			var v: float = TF.normalcy(Vector2i(x, y), tod)
			sum += v; n += 1; peak = maxf(peak, v)
	var avg := sum / float(maxi(n, 1))
	print("tod=%.2f  map avg normalcy=%.4f  peak=%.4f" % [tod, avg, peak])

	for i in range(GW.markets.size()):
		var m: Vector2i = GW.markets[i]
		var v: float = TF.normalcy(m, tod)
		print("  market %d @ %s  normalcy=%.4f  (%.1fx map avg)" % [
			i, str(m), v, v / maxf(avg, 0.0001)])
	quit()
