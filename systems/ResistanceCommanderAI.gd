class_name ResistanceCommanderAI
extends RefCounted

# ============================================================================
# ResistanceCommanderAI — stateless strategic brain for the resistance.
#
# Reads ONLY from ResistanceWorldModel (the commander's picture) and the
# current game metadata (mission_type, mission_state).  Never accesses
# true guard positions, exact map state, or hidden objective data.
#
# Every N ticks the command system calls:
#   score_objectives(world, mission_type, mission_state, operatives_alive, belief_map?) → Dict
#   pick_strategy(scores) → String (best strategic objective type)
#   assign_to_squads(strategy, squads, world, tick, next_cid, belief_map?) → per-squad contracts
# ============================================================================

const COMMANDER_TICK_INTERVAL: int = 8   # how often the commander re-evaluates

# Shared ML model — loaded once from active_models/ if available.
# Provides an additive score bias on top of the hand-crafted scoring.
# Use apply_models.py to activate or deactivate.
static var _shared_model: LearnedCommanderModel = null

static func _ensure_model_loaded() -> void:
	if _shared_model != null:
		return
	var m := LearnedCommanderModel.new()
	if m.load_model():
		_shared_model = m

# =============================================================================
# Objective scoring
# =============================================================================

## Score each strategic objective based on world model state.
## Returns Dictionary: objective_type → float score.
## Caller picks the highest score.
## belief_map: commander's unified belief map — when provided, its confidence-
## weighted enemy counts and spatial intel replace the world model's integers.
func score_objectives(world: ResistanceWorldModel,
		mission_type: String, mission_state: String,
		operatives_alive: int,
		belief_map: ActorBeliefMap = null) -> Dictionary:

	# ---- Extract belief-map intel -------------------------------------------
	# Prefer belief_map counts over world model when available: the belief map
	# is confidence-weighted and reflects report quality, not raw event counts.
	var bmi := _bm_enemy_intel(belief_map)
	var bm_known:     int   = bmi["known_count"]
	var bm_readiness: float = bmi["readiness"]
	var bm_alerted:   bool  = bmi["is_alerted"]
	var bm_coverage:  float = bmi["coverage"]   # [0,1]: how much area has been seen

	var scores: Dictionary = {}
	# Use the higher of the two enemy strength estimates — trust the louder signal.
	var est_str: int   = maxi(world.enemy_strength_estimate,
		bm_known + world.suspected_guards.size() / 2)
	# Blend readiness: belief_map weighted-average, world model's estimate as floor.
	var rdy: float     = maxf(world.enemy_readiness_estimate,
		bm_readiness if bm_known > 0 else 0.0)
	var cas:     int   = world.casualties
	var wounded: int   = world.wounded_count
	var has_ext: bool  = world.best_extraction_pos() != Vector2i(-1, -1)
	var obj_found: bool = world.primary_objective_found()
	var obj_done:  bool = world.primary_objective_complete()

	# ---- Base scores ---------------------------------------------------------

	# Extract: highest priority if objective is done
	scores[ResistanceObjectiveContract.STRAT_EXTRACT] = \
		8.0 if obj_done else (2.0 if obj_found else 0.5)

	# Secure extraction: always useful; critical if blocked or objective done
	scores[ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION] = \
		4.0 if obj_done else (2.0 if has_ext else 3.0)

	# Regroup: only valuable when team is significantly depleted (lost >40%).
	# Raw casualty count was causing the commander to retreat on the first
	# casualty instead of pushing through.  Gate on alive fraction instead.
	var alive_frac: float = float(operatives_alive) / float(maxi(1, operatives_alive + cas))
	if alive_frac < 0.60:
		# Serious depletion — regroup proportional to how much was lost
		scores[ResistanceObjectiveContract.STRAT_REGROUP] = \
			(1.0 - alive_frac) * 5.0 + (rdy * 1.0 if rdy > 0.70 else 0.0)
	else:
		# Minor casualties — small nudge, not a strategic pivot
		scores[ResistanceObjectiveContract.STRAT_REGROUP] = \
			float(cas) * 0.40 + (rdy * 0.80 if rdy > 0.70 else 0.0)

	# Avoid contact: when heavily outnumbered or extraction blocked
	scores[ResistanceObjectiveContract.STRAT_AVOID_CONTACT] = \
		(float(est_str) / float(maxi(1, operatives_alive)) - 1.5) * 1.5

	# Recon: the dominant early-mission strategy — decays naturally as intel arrives.
	#
	# Three additive components:
	#   1. Known-but-unlocated secondaries: each one adds 3.5 pts — the commander
	#      knows these buildings exist (pre-mission intel) but can't act on them
	#      without a map location.  This creates a genuine scout-first incentive.
	#   2. Discovery-fill decay: up to +5.0 when nothing is located; falls to 0
	#      as secondaries are found.  Natural arc: recon → objectives.
	#   3. Map coverage: still valuable when large areas are unseen.
	var known_str: float = float(bm_known if bm_known > 0 else world.active_guard_count())
	var unlocated: int   = world.unlocated_known_count()

	var recon_base: float = float(unlocated) * 3.5   # component 1

	# Component 2: decay from 5.0 → 0 as secondaries get located
	var total_known: int = world.known_objectives.size()
	if total_known > 0:
		var located: int = 0
		for obj_type in world.known_objectives:
			if world.discovered_objectives.has(obj_type):
				located += 1
		var fill: float = clampf(float(located) / float(total_known), 0.0, 1.0)
		recon_base += lerpf(5.0, 0.0, fill)
	else:
		recon_base += 2.0   # no known secondaries — still worth basic recon

	# Component 3: map coverage
	if bm_coverage < 0.30:
		recon_base += lerpf(2.5, 0.0, bm_coverage / 0.30)

	# Mild guard-density penalty — once we know where guards are, less need to scout
	recon_base -= known_str * 0.2

	scores[ResistanceObjectiveContract.STRAT_RECON_SECTOR] = maxf(recon_base, 0.0)

	# Mission-specific objectives get a base score from mission_type
	_boost_mission_objectives(scores, mission_type, world)

	# ---- Adjustments based on world model -----------------------------------

	# Enemy alerted: de-prioritise all offensive objectives equally.
	# Also check belief_map — a hunting guard in the entity records means the
	# commander received an alert report even if world model hasn't caught up yet.
	# In overtake we accept a smaller penalty (0.70×) because contact is
	# expected; other mission types use a harder cut (0.55×).
	if world.enemy_is_alerted() or bm_alerted:
		var alert_mult: float = 0.70 if mission_type == "overtake" else 0.55
		for otype in [ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
					   ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
					   ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
					   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
					   ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS]:
			scores[otype] = scores.get(otype, 0.0) * alert_mult

	# Casualties hurt offensive capacity — but cap the penalty so heavy
	# casualties never zero out an objective (floor at 0.50 of pre-penalty value).
	if cas > 0:
		scores[ResistanceObjectiveContract.STRAT_REGROUP] += float(cas) * 0.30
		for otype in [ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
					   ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
					   ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
					   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
					   ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS]:
			scores[otype] = scores.get(otype, 0.0) * maxf(0.50, 1.0 - float(cas) * 0.12)

	# Wounded operatives: small regroup nudge (individual healing is at squad level)
	if wounded > 0:
		scores[ResistanceObjectiveContract.STRAT_REGROUP] += float(wounded) * 0.30

	# Apply ML model bias (additive; only fires when active_models/ is populated).
	_ensure_model_loaded()
	if _shared_model != null:
		_shared_model.apply_bias(scores, world, mission_type)

	# Clamp all scores to [0..15]
	for key in scores.keys():
		scores[key] = clampf(scores.get(key, 0.0), 0.0, 15.0)

	return scores


## Pick the best strategy string from a scores dict.
func pick_strategy(scores: Dictionary, world: ResistanceWorldModel) -> String:
	if scores.is_empty():
		return ResistanceObjectiveContract.STRAT_RECON_SECTOR

	var best_type: String = ""
	var best_score: float = -1.0
	for otype in scores:
		if scores[otype] > best_score:
			best_score = scores[otype]
			best_type  = otype

	# Safety: if all scores are tiny, default to recon or extract
	if best_score < 0.5:
		if world.primary_objective_complete():
			return ResistanceObjectiveContract.STRAT_EXTRACT
		return ResistanceObjectiveContract.STRAT_RECON_SECTOR

	return best_type


# =============================================================================
# Squad assignment
# =============================================================================

## Given the chosen strategy, issue objective contracts to each squad.
## Returns Array of ResistanceObjectiveContract (one per squad).
func assign_to_squads(strategy: String, squads: Array,
		world: ResistanceWorldModel, tick: int,
		next_cid: int,
		belief_map: ActorBeliefMap = null) -> Array:

	var contracts: Array = []
	var cid: int = next_cid

	# Use belief-map estimates for the contract metadata when available.
	var bmi := _bm_enemy_intel(belief_map)
	var bm_known: int   = bmi["known_count"]
	var bm_rdy:   float = bmi["readiness"]
	var str_est:  int   = maxi(world.enemy_strength_estimate,
		bm_known + world.suspected_guards.size() / 2)
	var rdy_est:  float = maxf(world.enemy_readiness_estimate,
		bm_rdy if bm_known > 0 else 0.0)

	for squad_obj in squads:
		var squad := squad_obj as ResistanceSquad
		var target_pos: Vector2i = _target_for_strategy(strategy, world, squad, belief_map)
		var pri: int  = _priority_for_strategy(strategy, world)
		var conf: float = _confidence_for_strategy(world, belief_map)

		var c := ResistanceObjectiveContract.make_strategic(
			strategy, squad.squad_id, target_pos, pri,
			str_est, rdy_est,
			conf, tick, cid, _expiry_for_strategy(strategy))
		contracts.append(c)
		cid += 1

	return contracts


# =============================================================================
# Private helpers
# =============================================================================

func _boost_mission_objectives(scores: Dictionary, mission_type: String,
		world: ResistanceWorldModel) -> void:

	match mission_type:
		"assassination":
			scores[ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND] = \
				scores.get(ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND, 0.0) + 5.0
			scores[ResistanceObjectiveContract.STRAT_RECON_SECTOR] = \
				scores.get(ResistanceObjectiveContract.STRAT_RECON_SECTOR, 0.0) + 2.0

		"sabotage":
			scores[ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY] = \
				scores.get(ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY, 0.0) + 5.0
			scores[ResistanceObjectiveContract.STRAT_DISABLE_COMMS] = \
				scores.get(ResistanceObjectiveContract.STRAT_DISABLE_COMMS, 0.0) + 3.0
			scores[ResistanceObjectiveContract.STRAT_DISABLE_POWER] = \
				scores.get(ResistanceObjectiveContract.STRAT_DISABLE_POWER, 0.0) + 3.0

		"rescue":
			scores[ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS] = \
				scores.get(ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS, 0.0) + 6.0
			scores[ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION] = \
				scores.get(ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION, 0.0) + 2.0

		"intel":
			scores[ResistanceObjectiveContract.STRAT_RECON_SECTOR] = \
				scores.get(ResistanceObjectiveContract.STRAT_RECON_SECTOR, 0.0) + 4.0
			scores[ResistanceObjectiveContract.STRAT_AVOID_CONTACT] = \
				scores.get(ResistanceObjectiveContract.STRAT_AVOID_CONTACT, 0.0) + 2.0

		"destroy":
			scores[ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS] = \
				scores.get(ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS, 0.0) + 5.0
			scores[ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY] = \
				scores.get(ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY, 0.0) + 2.0

		"overtake":
			# Score-maximisation: all objectives carry equal priority.
			# Each discovered incomplete objective is boosted by its reward_value.
			# Combo multiplier: each already-completed objective increases urgency
			# for the remaining ones by 25% — completing more is always better.
			var combo_mult: float = 1.0 + float(world.objectives_complete) * 0.25

			var _obj_strat: Dictionary = {
				MissionObjective.TYPE_CAPTURE_COMMAND:  ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
				MissionObjective.TYPE_DESTROY_BARRACKS: ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
				MissionObjective.TYPE_RESCUE_PRISONERS: ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS,
				MissionObjective.TYPE_SABOTAGE_ARMORY:  ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
				MissionObjective.TYPE_CAPTURE_ARMORY:   ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
			}
			for _obj_type in _obj_strat:
				if not world.discovered_objectives.has(_obj_type):
					continue
				var _entry := world.discovered_objectives[_obj_type] as Dictionary
				if _entry.get("completed", false):
					continue   # already scored, nothing left to earn here
				var _reward: float = float(_entry.get("reward_value", 5.0))
				var _strat: String  = String(_obj_strat[_obj_type])
				scores[_strat] = scores.get(_strat, 0.0) + _reward * combo_mult

			# If very few objectives are known, push scouts out to find them.
			if world.discovered_objectives.size() <= 1:
				scores[ResistanceObjectiveContract.STRAT_RECON_SECTOR] = \
					scores.get(ResistanceObjectiveContract.STRAT_RECON_SECTOR, 0.0) + 4.0

			# Known-but-unlocated secondaries: score at half reward so they are
			# visible to the commander but don't beat a located objective.
			# They compete with recon_sector (which also gets their pull), so
			# the net effect is: find them first, then execute the full score.
			for _ktype in world.known_objectives:
				if world.discovered_objectives.has(_ktype):
					continue   # already located — handled by main discovered loop above
				var _kstrat: String = String(_obj_strat.get(_ktype, ""))
				if _kstrat == "":
					continue
				var _kreward: float = float(
					(world.known_objectives[_ktype] as Dictionary).get("reward_value", 5.0))
				scores[_kstrat] = scores.get(_kstrat, 0.0) + _kreward * 0.5 * combo_mult

			# ── Strategic feedback: completed secondaries boost the assault ──────
			# Each completed secondary changes the battlefield in a concrete way
			# (weaker guards, no reinforcements, more operatives) so the assault
			# on the command center becomes proportionally more viable.
			# These bonuses are additive on top of the base assault score and
			# stack — a full secondary sweep strongly favours all-out assault.
			var assault_boost: float = 0.0
			if world.is_secondary_complete(MissionObjective.TYPE_DESTROY_BARRACKS):
				# No reinforcements → assault attrition is bounded
				assault_boost += 3.5
				# De-prioritise further barracks scouting
				scores[ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS] = 0.0
			if world.is_secondary_complete(MissionObjective.TYPE_SABOTAGE_ARMORY):
				# Guards do significantly less damage → assault far safer
				assault_boost += 4.0
				scores[ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY] = 0.0
			if world.is_secondary_complete(MissionObjective.TYPE_CAPTURE_ARMORY):
				# Resistance weapons upgraded → assault more lethal
				assault_boost += 3.0
				scores[ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY] = 0.0
			if world.is_secondary_complete(MissionObjective.TYPE_RESCUE_PRISONERS):
				# Extra fighters spawned → greater force ratio
				assault_boost += 2.5
				scores[ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS] = 0.0
			if assault_boost > 0.0:
				scores[ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND] = \
					scores.get(ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND, 0.0) \
					+ assault_boost
				# When secondaries are done, recon has diminishing returns
				scores[ResistanceObjectiveContract.STRAT_RECON_SECTOR] = \
					maxf(0.0, scores.get(ResistanceObjectiveContract.STRAT_RECON_SECTOR, 0.0) \
					- assault_boost * 0.5)

	# Bonus: if barracks found in world model, boost destroy_barracks
	if world.building_status.values().any(
			func(b): return (b as Dictionary).get("status", "") == "hostile"):
		scores[ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS] = \
			scores.get(ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS, 0.0) + 1.5

	# Known extraction raises extract/secure priority
	if world.best_extraction_pos() != Vector2i(-1, -1):
		scores[ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION] = \
			scores.get(ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION, 0.0) + 1.0


func _target_for_strategy(strategy: String, world: ResistanceWorldModel,
		squad: ResistanceSquad, belief_map: ActorBeliefMap = null) -> Vector2i:
	if strategy == ResistanceObjectiveContract.STRAT_EXTRACT or \
			strategy == ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION:
		var ext := world.best_extraction_pos()
		if ext != Vector2i(-1, -1):
			return ext
	elif strategy == ResistanceObjectiveContract.STRAT_REGROUP:
		# Rally to squad leader's last known position (or grid centre)
		if squad.leader_id >= 0:
			var f := world.friendly_status.get(squad.leader_id, {}) as Dictionary
			if not f.is_empty():
				var p: Vector2i = f.get("pos", Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2))
				return p
	elif strategy == ResistanceObjectiveContract.STRAT_RECON_SECTOR:
		return _recon_target(world, belief_map)
	elif strategy == ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND:
		var d := world.discovered_objectives.get(MissionObjective.TYPE_CAPTURE_COMMAND, {}) as Dictionary
		if not d.is_empty():
			return d.get("access_tile", Vector2i(-1, -1))
	elif strategy == ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS:
		var d := world.discovered_objectives.get(MissionObjective.TYPE_DESTROY_BARRACKS, {}) as Dictionary
		if not d.is_empty():
			return d.get("access_tile", Vector2i(-1, -1))
	elif strategy == ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS:
		var d := world.discovered_objectives.get(MissionObjective.TYPE_RESCUE_PRISONERS, {}) as Dictionary
		if not d.is_empty():
			return d.get("access_tile", Vector2i(-1, -1))
	elif strategy == ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY:
		var d := world.discovered_objectives.get(MissionObjective.TYPE_SABOTAGE_ARMORY, {}) as Dictionary
		if not d.is_empty():
			return d.get("access_tile", Vector2i(-1, -1))
	elif strategy == ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY:
		var d := world.discovered_objectives.get(MissionObjective.TYPE_CAPTURE_ARMORY, {}) as Dictionary
		if not d.is_empty():
			return d.get("access_tile", Vector2i(-1, -1))

	# Fallback: aim at objective or mid-grid
	for oname in world.objective_status:
		var o := world.objective_status[oname] as Dictionary
		if o.get("status", "") in ["found"]:
			var p: Vector2i = o.get("pos", Vector2i(-1, -1))
			return p

	return Vector2i(Constants.GRID_W / 2, Constants.GRID_H / 2)


## Extract enemy intel summary from commander_belief_map.
## Returns: {known_count, readiness, is_alerted, coverage}
## All zero/false when belief_map is null or uninitialized.
## readiness: confidence-weighted average alert level, normalised to [0,1].
## coverage: fraction of expected guards confirmed — proxy for intel completeness.
func _bm_enemy_intel(belief_map: ActorBeliefMap) -> Dictionary:
	var empty := {"known_count": 0, "readiness": 0.0, "is_alerted": false, "coverage": 0.0}
	if belief_map == null or not belief_map.is_initialized():
		return empty

	var count:    int   = 0
	var rdy_sum:  float = 0.0
	var alerted:  bool  = false

	# Alert weight table mirrors DangerMapSystem (hunting = 6.0 max).
	const ALERT_NORM: Dictionary = {
		"patrol": 0.17, "curious": 0.37, "cautious_return": 0.30,
		"sweeping": 0.58, "hunting": 1.0,
	}
	for eid in belief_map.entity_records.keys():
		var rec := belief_map.entity_records[eid] as Dictionary
		if rec.get("target_kind", "") != "enemy":
			continue
		var conf: float = float(rec.get("confidence", 0.0))
		if conf < 0.10:
			continue
		count += 1
		var alert: String = rec.get("type_hint", "patrol")
		rdy_sum += ALERT_NORM.get(alert, 0.17) * conf
		if alert in ["hunting", "sweeping"]:
			alerted = true

	var readiness: float = clampf(rdy_sum / float(maxi(1, count)), 0.0, 1.0)
	# Coverage: treat knowing ~8 guards as "full picture"; scale linearly below.
	var coverage: float  = clampf(float(count) / 8.0, 0.0, 1.0)

	return {
		"known_count": count,
		"readiness":   readiness,
		"is_alerted":  alerted,
		"coverage":    coverage,
	}


func _recon_target(world: ResistanceWorldModel,
		belief_map: ActorBeliefMap = null) -> Vector2i:
	var quad_w: int = Constants.GRID_W / 2
	var quad_h: int = Constants.GRID_H / 2
	var quadrants: Array = [
		Vector2i(quad_w / 2,           quad_h / 2),
		Vector2i(quad_w + quad_w / 2,  quad_h / 2),
		Vector2i(quad_w / 2,           quad_h + quad_h / 2),
		Vector2i(quad_w + quad_w / 2,  quad_h + quad_h / 2),
	]

	# Score each quadrant: lower = more interesting to scout.
	# Incorporates two signals:
	#   1. Known-building density (original heuristic — fewer buildings seen = less explored)
	#   2. Belief-map intel density — count entity/building records near quadrant centre.
	#      A quadrant with no known enemies AND no known buildings in the belief map is
	#      the most information-poor area and should be scouted first.
	var best: Vector2i = quadrants[0]
	var best_score: float = 9999.0
	var search_r: int = Constants.GRID_W / 4

	for q_obj in quadrants:
		var q := q_obj as Vector2i
		var score: float = 0.0

		# Signal 1: world-model known buildings nearby (0 = unexplored)
		for bpos in world.building_status.keys():
			var dist: int = abs((bpos as Vector2i).x - q.x) \
				+ abs((bpos as Vector2i).y - q.y)
			if dist <= search_r:
				score += 1.0

		# Signal 2: belief-map entity/building records near this quadrant.
		# More intel here → less valuable to recon.
		if belief_map != null and belief_map.is_initialized():
			for eid in belief_map.entity_records.keys():
				var rec := belief_map.entity_records[eid] as Dictionary
				var rx: int = int(rec.get("x", -1))
				var ry: int = int(rec.get("y", -1))
				if rx < 0:
					continue
				var conf: float = float(rec.get("confidence", 0.0))
				if conf < 0.1:
					continue
				var dist: int = abs(rx - q.x) + abs(ry - q.y)
				if dist <= search_r:
					score += conf   # weight by confidence: certain intel counts more
			for bid in belief_map.building_records.keys():
				var brec := belief_map.building_records[bid] as Dictionary
				var bx: int = int(brec.get("x", -1))
				var by: int = int(brec.get("y", -1))
				if bx < 0:
					continue
				var dist: int = abs(bx - q.x) + abs(by - q.y)
				if dist <= search_r:
					score += 0.5   # buildings are static, half-weight

		if score < best_score:
			best_score = score
			best = q

	return best


func _priority_for_strategy(strategy: String,
		world: ResistanceWorldModel) -> int:
	if strategy in [ResistanceObjectiveContract.STRAT_EXTRACT]:
		return 3
	# All mission-completion objectives share the same priority.
	if strategy in [ResistanceObjectiveContract.STRAT_ASSAULT_COMMAND,
					ResistanceObjectiveContract.STRAT_RESCUE_PRISONERS,
					ResistanceObjectiveContract.STRAT_DESTROY_BARRACKS,
					ResistanceObjectiveContract.STRAT_SABOTAGE_ARMORY,
					ResistanceObjectiveContract.STRAT_CAPTURE_ARMORY,
					ResistanceObjectiveContract.STRAT_REGROUP,
					ResistanceObjectiveContract.STRAT_SECURE_EXTRACTION]:
		return 2
	if world.enemy_is_alerted():
		return 2
	return 1


func _confidence_for_strategy(world: ResistanceWorldModel,
		belief_map: ActorBeliefMap = null) -> float:
	# Confidence in issuing this order reflects quality of intelligence.
	# Use belief_map's confidence-weighted count when available — it's a
	# better proxy for intel quality than the world model's raw integer.
	var base: float = 0.5
	var bmi := _bm_enemy_intel(belief_map)
	var guard_count: int = bmi["known_count"] if bmi["known_count"] > 0 \
		else world.active_guard_count()
	# More known guards = better picture of the threat environment.
	base += float(guard_count) * 0.05
	base += float(world.objectives_found) * 0.15
	if world.best_extraction_pos() != Vector2i(-1, -1):
		base += 0.10
	# Penalise low coverage — the commander knows they're operating on thin intel.
	base -= lerpf(0.15, 0.0, clampf(bmi["coverage"], 0.0, 1.0))
	return clampf(base, 0.20, 0.95)


func _expiry_for_strategy(strategy: String) -> int:
	if strategy == ResistanceObjectiveContract.STRAT_EXTRACT:
		return 30
	if strategy == ResistanceObjectiveContract.STRAT_REGROUP:
		return 25
	if strategy == ResistanceObjectiveContract.STRAT_AVOID_CONTACT:
		return 20
	return 80
