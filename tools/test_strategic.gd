extends SceneTree
func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	GW.world_archetype = "region"
	await GW.generate()
	var S = GW.strategic
	print("=== districts=%d  global_control=%.2f  global_support=%.2f ===" % [
		S.districts.size(), S.global_control(), S.global_support()])

	# Pick a populated district to perturb.
	var target = null
	for d in S.districts:
		if int(d["population"]) > 0:
			target = d
			break
	if target == null:
		target = S.districts[0]
	var tile = target["centroid"]
	print("target: %s  pop=%d  support=%.2f  presence=%d  control=%.2f" % [
		S._label(target), target["population"], target["support"],
		target["occupier_presence"], target["occupier_control"]])

	# Inject resistance activity into that district.
	for i in range(4):
		S.report_incident(tile, "guard_killed", "resistance", 0.22)
	print("after 4 incidents -> heat=%.2f  intel=%.2f  incidents=%d" % [
		target["heat"], target["known_resistance"], target["incidents"]])

	# Drive strategic turns directly (the period gate is exercised by advance_tick;
	# here we test the turn logic itself: decay + recompute).
	var msgs = S._strategic_turn()
	print(msgs[0])
	print("after turn 1 -> heat=%.3f  intel=%.3f  control=%.2f" % [
		target["heat"], target["known_resistance"], target["occupier_control"]])

	for i in range(5):
		S._strategic_turn()
	print("after 6 quiet turns -> heat=%.4f  intel=%.4f  mean_heat=%.4f" % [
		target["heat"], target["known_resistance"], S.mean_heat()])

	# Verify the period gate via advance_tick a few times (integration smoke test).
	var fired := [0]
	GW.strategic_turn.connect(func(t): fired[0] = t)
	GW.sim_tick = S.STRATEGIC_PERIOD - 1
	GW.advance_tick()   # sim_tick hits a multiple of STRATEGIC_PERIOD -> turn fires
	print("period-gate: advance_tick at boundary fired turn=%d (>0 expected)" % fired[0])

	print("=== queries: hottest=%s  most_known=%s ===" % [
		S._label(S.hottest_district()), S._label(S.most_known_district())])
	print("OK")
	quit()
