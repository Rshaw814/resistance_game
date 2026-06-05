class_name DebugSessionLogger
extends RefCounted

# ============================================================================
# DebugSessionLogger — behavioral debug output for bulk runs.
#
# PURPOSE: debugging, not training. Instead of per-tick CSV rows (which the
# existing SimDataLogger/OccupierSimDataLogger handle), this writes one compact
# JSON file per bulk batch containing:
#   • Per-episode summaries (result, key stats, anomaly flags)
#   • World-zone / district usage (which areas the operative visited)
#   • Guard behavioral breakdown (how many ticks in each alert state, anomalies)
#   • Civilian activity snapshot (state distribution at end of each episode)
#   • Strategic turn log (ops chosen, outcomes, campaign metrics)
#   • Anomaly/bug signals (guards alerting with no belief, no-path events, etc.)
#
# STORAGE: one JSON file per batch, ~15–50 KB for 10 episodes (vs 4+ MB CSV).
# Files are written to res://datasets/debug/ and auto-rotated (keep last 20).
# ============================================================================

const MAX_DEBUG_FILES: int = 20   # rotate: delete oldest when above this
const OUTPUT_DIR:      String = "res://datasets/debug"

var _batch_start_time: int    = 0
var _episodes:         Array  = []   # one dict per episode
var _strategic_turns:  Array  = []   # one dict per strategic turn observed
var _world_meta:       Dictionary = {}   # set once at batch start
var _anomalies:        Array  = []   # cross-episode anomaly events

# Per-episode accumulators (reset by begin_episode).
var _ep:               Dictionary = {}
var _guard_state_ticks: Dictionary = {}   # alert_state -> tick count
var _district_visits:  Dictionary = {}   # district_id -> visit count (operative)
var _civ_state_snap:   Dictionary = {}   # civ state -> count at episode end
var _strat_turn_count: int = 0
var _no_path_count:    int = 0
var _guards_alert_no_belief: int = 0

# ---------------------------------------------------------------------------

func begin_batch(game_world) -> void:
	_batch_start_time = Time.get_ticks_msec()
	_episodes.clear()
	_strategic_turns.clear()
	_anomalies.clear()
	# Snapshot world metadata once — doesn't change across reused episodes.
	var S = game_world.strategic
	_world_meta = {
		"archetype":      game_world.world_archetype,
		"width":          game_world.width,
		"height":         game_world.height,
		"num_districts":  S.districts.size() if S != null else 0,
		"num_buildings":  game_world.buildings.size(),
		"num_civilians":  game_world.civilians.size(),
		"num_patrols":    game_world.patrols.size(),
		"sites":          _count_site_types(game_world),
	}

func begin_episode(episode_num: int) -> void:
	_ep = {"episode": episode_num, "start_tick": 0}
	_guard_state_ticks = {}
	_district_visits = {}
	_civ_state_snap = {}
	_no_path_count = 0
	_guards_alert_no_belief = 0
	_strat_turn_count = 0

func record_tick(game_world, operative) -> void:
	# Guard behavioral distribution.
	for p_obj in game_world.patrols:
		var p = p_obj
		if not p.is_alive():
			continue
		var st: String = p.alert_state
		_guard_state_ticks[st] = int(_guard_state_ticks.get(st, 0)) + 1
		# Anomaly: guard is not patrolling but has no active belief.
		if st != "patrol" and not p.belief.is_active():
			_guards_alert_no_belief += 1

	# Operative district usage.
	if operative != null and game_world.district_grid.size() > 0:
		var did: int = game_world.district_at(operative.pos)
		if did >= 0:
			_district_visits[did] = int(_district_visits.get(did, 0)) + 1

	# Operative no-path events (from its decision log).
	if operative != null:
		for d in operative.get_stats().get("decisions", []):
			if String(d).find("no path") >= 0:
				_no_path_count += 1

func record_strategic_turn(game_world) -> void:
	_strat_turn_count += 1
	if game_world.strategic == null:
		return
	var S = game_world.strategic
	var E = game_world.economy
	_strategic_turns.append({
		"turn":              S.turn,
		"global_support":    snapped(S.global_support(), 0.001),
		"global_control":    snapped(S.global_control(), 0.001),
		"mean_heat":         snapped(S.mean_heat(), 0.001),
		"occ_funds":         snapped(E.amount("occupier","funds"), 1.0) if E else 0,
		"res_funds":         snapped(E.amount("resistance","funds"), 1.0) if E else 0,
		"res_weapons":       snapped(E.amount("resistance","weapons"), 0.1) if E else 0,
		"cells":             game_world.resistance_net.cells.size() if game_world.resistance_net else 0,
		"members":           game_world.resistance_net.total_members() if game_world.resistance_net else 0,
		"resistance_ops":    game_world.resistance_strategy.last_choice if game_world.resistance_strategy else [],
		"alive_guards":      game_world.alive_patrol_count(),
		"campaign_status":   game_world.campaign.status if game_world.campaign else "?",
		"escalation_tier":   game_world.campaign.tier if game_world.campaign else 0,
	})

func end_episode(game_world, result: String, operative) -> void:
	# Civilian state snapshot.
	for c_obj in game_world.civilians:
		var st: String = c_obj.state
		_civ_state_snap[st] = int(_civ_state_snap.get(st, 0)) + 1

	var stats = operative.get_stats() if operative != null else {}
	var ep_record := {
		"episode":            _ep.get("episode", 0),
		"result":             result,
		"fail_reason":        stats.get("fail_reason", ""),
		"ticks":              stats.get("turns_elapsed", 0),
		"objective_complete": stats.get("objective_complete", false),
		"times_seen":         stats.get("times_seen", 0),
		"times_hid":          stats.get("times_hid", 0),
		"takedowns":          stats.get("takedowns_succeeded", 0),
		"peak_danger":        snapped(float(stats.get("peak_danger", 0.0)), 0.01),
		"states_visited":     stats.get("states_visited", {}),
		"no_path_events":     _no_path_count,
		# Guard behavior
		"guard_state_ticks":  _guard_state_ticks,
		"guards_alert_no_belief": _guards_alert_no_belief,
		# World usage
		"district_visits":    _district_visits,
		"civ_states_end":     _civ_state_snap,
		"strategic_turns":    _strat_turn_count,
	}
	_episodes.append(ep_record)

	# Flag notable anomalies.
	if _no_path_count > 10:
		_anomalies.append("ep%d: high no-path count (%d)" % [_ep.get("episode",0), _no_path_count])
	if _guards_alert_no_belief > 500:
		_anomalies.append("ep%d: %d guard-alert-no-belief ticks" % [_ep.get("episode",0), _guards_alert_no_belief])
	if result == "failed" and stats.get("times_seen", 0) == 0:
		_anomalies.append("ep%d: failed with zero detections (nav/objective issue?)" % _ep.get("episode",0))

func flush(label: String = "") -> String:
	var elapsed_s: float = (Time.get_ticks_msec() - _batch_start_time) / 1000.0
	var output := {
		"label":             label,
		"timestamp":         Time.get_datetime_string_from_system().replace("T", "_"),
		"elapsed_s":         snapped(elapsed_s, 0.1),
		"world":             _world_meta,
		"episodes":          _episodes,
		"strategic_turns":   _strategic_turns,
		"anomalies":         _anomalies,
		"summary": {
			"total_episodes":  _episodes.size(),
			"successes":       _episodes.filter(func(e): return e["result"] == "success").size(),
			"timeouts":        _episodes.filter(func(e): return e.get("fail_reason","") == "timeout").size(),
			"eliminated":      _episodes.filter(func(e): return e.get("fail_reason","") == "eliminated").size(),
			"objective_hits":  _episodes.filter(func(e): return bool(e["objective_complete"])).size(),
			"mean_ticks":      _mean_field("ticks"),
			"mean_seen":       _mean_field("times_seen"),
			"mean_peak_danger": _mean_field("peak_danger"),
			"total_no_path":   _episodes.reduce(func(acc, e): return acc + int(e.get("no_path_events",0)), 0),
			"total_alert_no_belief": _episodes.reduce(func(acc, e): return acc + int(e.get("guards_alert_no_belief",0)), 0),
		},
	}
	# Write JSON.
	var dir := DirAccess.open("res://")
	if dir != null:
		if not dir.dir_exists("datasets/debug"):
			dir.make_dir_recursive("datasets/debug")
	var ts: String = Time.get_datetime_string_from_system().replace("T","_").replace(":","")
	var fname: String = "debug_%s_%s.json" % [label if label != "" else "session", ts]
	var path: String = "%s/%s" % [OUTPUT_DIR, fname]
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify(output, "\t", false))
		f.close()
		_rotate_old_files()
		return path
	return ""

# ---------------------------------------------------------------------------

func _rotate_old_files() -> void:
	var dir := DirAccess.open(OUTPUT_DIR)
	if dir == null:
		return
	var files: Array = []
	dir.list_dir_begin()
	var fname: String = dir.get_next()
	while fname != "":
		if fname.ends_with(".json"):
			files.append(fname)
		fname = dir.get_next()
	dir.list_dir_end()
	files.sort()   # alphabetical = chronological (timestamp prefix)
	while files.size() > MAX_DEBUG_FILES:
		dir.remove(files.pop_front())

func _mean_field(key: String) -> float:
	if _episodes.is_empty(): return 0.0
	var s: float = 0.0
	for e in _episodes: s += float(e.get(key, 0.0))
	return snapped(s / float(_episodes.size()), 0.01)

func _count_site_types(gw) -> Dictionary:
	var counts: Dictionary = {}
	for b in gw.buildings:
		var t: String = String(b.get("type",""))
		counts[t] = int(counts.get(t, 0)) + 1
	return counts
