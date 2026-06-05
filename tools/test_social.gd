extends SceneTree
func _init() -> void:
	await process_frame
	var GW = root.get_node("/root/GameWorld")
	var CS = root.get_node("/root/CivilianSystem")
	GW.world_archetype = "region"
	GW.generate()
	var civs = GW.civilians
	print("=== region civilians=%d  global_support=%.2f ===" % [civs.size(), GW.resistance_support])
	# Friend count stats
	var fmin=999; var fmax=0; var fsum=0
	for c in civs:
		fmin=mini(fmin,c.friends.size()); fmax=maxi(fmax,c.friends.size()); fsum+=c.friends.size()
	print("friends: min=%d max=%d avg=%.1f" % [fmin, fmax, float(fsum)/maxi(civs.size(),1)])
	# Support histogram
	var b = {"strong_opp":0,"mild_opp":0,"neutral":0,"mild_supp":0,"strong_supp":0}
	for c in civs:
		var s = c.support
		if s < -0.6: b.strong_opp += 1
		elif s < -0.2: b.mild_opp += 1
		elif s <= 0.2: b.neutral += 1
		elif s <= 0.6: b.mild_supp += 1
		else: b.strong_supp += 1
	print("support: %s" % str(b))
	print("recruitable(>=0.45): %d" % CS.recruitable(0.45).size())
	# Clustering check: are friends' supports correlated? avg |diff| friend vs random
	var fdiff=0.0; var fn=0; var rdiff=0.0; var rn=0
	for c in civs:
		for fid in c.friends:
			fdiff += abs(c.support - civs[fid].support); fn+=1
		var r = civs[randi()%civs.size()]
		rdiff += abs(c.support - r.support); rn+=1
	print("avg |support diff|: friends=%.3f  random=%.3f (friends should be lower)" % [
		fdiff/maxi(fn,1), rdiff/maxi(rn,1)])
	quit()
