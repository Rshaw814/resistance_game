extends SceneTree
func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	var TF = root.get_node("/root/TrafficField")
	GW.world_archetype = "region"
	GW.generate()
	print("=== region civilians=%d markets=%d ===" % [GW.civilians.size(), GW.markets.size()])
	# Sample normalcy at a busy time (afternoon ~0.45) across the map: downsample heatmap.
	var tod := 0.45
	var w = GW.width; var h = GW.height; var step = 4
	# Find peak for scaling
	var peak := 0.0
	for y in range(0,h,step):
		for x in range(0,w,step):
			peak = maxf(peak, TF.normalcy(Vector2i(x,y), tod))
	print("peak normalcy @ tod=%.2f: %.3f" % [tod, peak])
	var ramp = " .:-=+*#%@"
	for y in range(0,h,step):
		var line := ""
		for x in range(0,w,step):
			var v = TF.normalcy(Vector2i(x,y), tod)
			var idx = clampi(int((v/maxf(peak,0.0001)) * (ramp.length()-1)), 0, ramp.length()-1)
			line += ramp[idx]
		print(line)
	quit()
