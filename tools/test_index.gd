extends SceneTree
func _init() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var arch: String = args[0] if args.size() > 0 else "region"
	var GW = root.get_node("/root/GameWorld")
	GW.world_archetype = arch
	GW.generate()
	print("=== %s ===" % arch)
	print("streets: %d   districts: %d" % [GW.streets.size(), GW.districts.size()])
	# District type breakdown
	var types := {}
	for d in GW.districts:
		types[d.type] = int(types.get(d.type, 0)) + 1
	print("district types: %s" % str(types))
	# Street class breakdown
	var cls := {}
	for s in GW.streets:
		cls[s["class"]] = int(cls.get(s["class"], 0)) + 1
	print("street classes: %s" % str(cls))
	# Sample addresses near a few civilians
	for i in range(mini(3, GW.civilians.size())):
		var c = GW.civilians[i]
		var a = GW.address_of(c.home_tile)
		print("  civ %d home %s -> street=%d house=%d district=%d" % [
			c.id, str(c.home_tile), a.street, a.house_number, a.district])
	quit()
