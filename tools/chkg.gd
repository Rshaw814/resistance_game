extends SceneTree
func _init():
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	var groups = {}
	for p in GW.patrols:
		groups[p.guard_group] = int(groups.get(p.guard_group,0))+1
	print("RESULT patrols=%d groups=%s" % [GW.patrols.size(), str(groups)])
	quit()
