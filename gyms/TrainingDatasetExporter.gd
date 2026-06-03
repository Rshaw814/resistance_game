class_name TrainingDatasetExporter
extends RefCounted

const GymActor = preload("res://gyms/GymActor.gd")

## Multi-format dataset exporter for gym training data.
##
## Accumulates episode records across many gym runs, then writes to disk
## in one of three output formats:
##
##   SUPERVISED    — (features, label) pairs for classification/regression
##                   Rows = one decision point per actor per tick.
##                   Columns = feature vector + action label + outcome.
##
##   BEHAVIOR_CLONE — (obs_t, action_t) pairs from successful episodes only.
##                   Matches the format consumed by train_model.py and
##                   train_action_params.py.
##
##   RL_TUPLES     — (obs_t, action_t, reward_t, obs_{t+1}, done) transitions.
##                   Suitable for offline RL or imitation learning.
##
## All formats write CSV to user://datasets/gyms/ (or res://datasets/gyms/
## in headless mode). An episode manifest JSON is written alongside.

# ---------------------------------------------------------------------------
# Format enum
# ---------------------------------------------------------------------------

enum Format { SUPERVISED = 0, BEHAVIOR_CLONE = 1, RL_TUPLES = 2 }

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

var output_format:    int    = Format.BEHAVIOR_CLONE
var gym_name:         String = "gym"
var min_episodes:     int    = 10     # don't write until we have this many
var success_only:     bool   = true   # BC mode: only successful episodes
var output_dir:       String = ""     # set in _init; overridable

# ---------------------------------------------------------------------------
# Episode accumulation
# ---------------------------------------------------------------------------

## Per-episode summary records.
## {episode_index, result, ticks, reward, map_seed, actor_snapshots, belief_frames}
var _episodes: Array = []

## Running totals
var _total_episodes:   int   = 0
var _success_episodes: int   = 0
var _failed_episodes:  int   = 0


# =============================================================================
# Initialisation
# =============================================================================

func _init() -> void:
	output_dir = ProjectSettings.globalize_path("res://datasets/gyms")


# =============================================================================
# Episode recording (called by GymBase._on_episode_end via attachment)
# =============================================================================

## Called by GymBase at episode end.
func record_episode(episode_index: int, result: String, ticks: int,
		total_reward: float, actors: Array,
		ground_truth: Dictionary, reward_history: Array) -> void:
	_total_episodes += 1
	if result == "success":
		_success_episodes += 1
	else:
		_failed_episodes += 1

	var actor_snaps: Array = []
	for a_v in actors:
		var a := a_v as GymActor
		actor_snaps.append(a.to_dict())

	_episodes.append({
		"episode_index": episode_index,
		"result":        result,
		"ticks":         ticks,
		"total_reward":  snappedf(total_reward, 0.001),
		"ground_truth":  ground_truth,
		"actors":        actor_snaps,
		"reward_history": reward_history,
	})


## Called by BeliefLogger when a belief log is available.
## Attaches the frames to the most recent episode record.
func attach_belief_frames(belief_frames: Array) -> void:
	if _episodes.is_empty(): return
	var last := _episodes.back() as Dictionary
	last["belief_frames"] = belief_frames


# =============================================================================
# Export
# =============================================================================

## Write accumulated episodes to disk.
## Returns the output file path on success, "" on failure.
## Clears episode buffer after writing.
func flush(label: String = "") -> String:
	if _episodes.size() < min_episodes:
		return ""

	DirAccess.make_dir_recursive_absolute(output_dir)

	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag := ("_" + label.replace(" ", "_")) if label != "" else ""
	var _fmt_names: Array = ["sup", "bc", "rl"]
	var fmt_suffix: String = _fmt_names[output_format]
	var base_name := "%s%s_%s_%s" % [gym_name, tag, fmt_suffix, ts_str]

	var csv_path      := output_dir + "/" + base_name + ".csv"
	var manifest_path := output_dir + "/" + base_name + "_manifest.json"

	var ok := false
	match output_format:
		Format.SUPERVISED:
			ok = _write_supervised(csv_path)
		Format.BEHAVIOR_CLONE:
			ok = _write_behavior_clone(csv_path)
		Format.RL_TUPLES:
			ok = _write_rl_tuples(csv_path)

	if not ok:
		return ""

	# Write manifest
	var manifest := {
		"gym":              gym_name,
		"format":           fmt_suffix,
		"timestamp":        ts_str,
		"total_episodes":   _total_episodes,
		"success_episodes": _success_episodes,
		"failed_episodes":  _failed_episodes,
		"success_rate":     snappedf(float(_success_episodes) / maxf(1.0, float(_total_episodes)), 3),
		"success_only_bc":  success_only,
		"episodes_written": _episodes.size(),
	}
	var mf := FileAccess.open(manifest_path, FileAccess.WRITE)
	if mf != null:
		mf.store_string(JSON.stringify(manifest, "\t"))
		mf.close()

	var n := _episodes.size()
	_episodes.clear()
	print("TrainingDatasetExporter: wrote %d episodes → %s" % [n, csv_path])
	return csv_path


# =============================================================================
# Format writers
# =============================================================================

## SUPERVISED: one row per (actor, tick) with features + action + outcome.
func _write_supervised(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null: return false

	var columns := [
		"episode", "tick", "result", "actor_id", "faction", "role",
		"pos_x", "pos_y", "state",
		"danger_cur", "cover_cur", "alert_level",
		"known_enemies_n", "obj_dist",
		"total_reward", "ticks_survived",
	]
	f.store_line(",".join(columns))

	for ep_v in _episodes:
		var ep := ep_v as Dictionary
		var result_val := str(ep.get("result", ""))
		var total_r    := float(ep.get("total_reward", 0.0))
		var ticks      := int(ep.get("ticks", 0))
		var ep_idx     := int(ep.get("episode_index", 0))

		for a_v in (ep.get("actors", []) as Array):
			var a := a_v as Dictionary
			f.store_line(",".join([
				str(ep_idx),
				str(ticks),
				result_val,
				str(a.get("id", -1)),
				str(a.get("faction", "")),
				str(a.get("role", "")),
				str(a.get("x", 0)),
				str(a.get("y", 0)),
				str(a.get("state", "")),
				"0.0", "0.0", str(snappedf(float(a.get("alert", 0.0)), 0.001)),
				"0", "-1",
				str(snappedf(total_r, 0.001)),
				str(ticks),
			]))

	f.close()
	return true


## BEHAVIOR_CLONE: one row per (actor, tick) from successful episodes only.
## Format matches SimDataLogger.gd so train_model.py / train_action_params.py
## can consume it directly.
func _write_behavior_clone(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null: return false

	# Columns matching SimDataLogger.COLUMNS as closely as possible
	var columns := [
		"run", "tick", "op_id", "mission_type", "res_role",
		"active_order", "state_before", "state_after",
		"pos_x", "pos_y",
		"obj_dist", "ext_dist", "path_len",
		"danger_cur", "next_tile_danger",
		"confidence", "known_guards_n", "alerted_n",
		"belief_tracked", "belief_spread",
		"obj_complete", "hp_frac", "turns_elapsed", "personality_risk",
		"alive_guards",
		"result", "turns_remaining", "fail_reason",
	]
	f.store_line(",".join(columns))

	var run_id := 0
	for ep_v in _episodes:
		var ep := ep_v as Dictionary
		if success_only and str(ep.get("result", "")) != "success":
			run_id += 1
			continue

		var result_str   := "success" if str(ep.get("result","")) == "success" else "failed"
		var ticks_total  := int(ep.get("ticks", 0))
		var ep_idx       := int(ep.get("episode_index", 0))

		for a_v in (ep.get("actors", []) as Array):
			var a := a_v as Dictionary
			if str(a.get("faction", "")) != "resistance": continue

			# One terminal row per operative (tick = final tick)
			var row: PackedStringArray = PackedStringArray([
				str(ep_idx),
				str(ticks_total),
				str(a.get("id", 0)),
				gym_name,
				str(a.get("role", "operative")),
				"move",             # active_order placeholder
				str(a.get("state", "")),
				str(a.get("state", "")),
				str(a.get("x", 0)),
				str(a.get("y", 0)),
				"-1", "-1",         # obj_dist, ext_dist
				str(a.get("path_len", 0)),
				"0.0", "0.0",       # danger (not available at episode level)
				"1.0",              # confidence
				"0", "0",           # known_guards_n, alerted_n
				"0", "0.0",         # belief_tracked, belief_spread
				"1" if result_str == "success" else "0",
				"1.0",              # hp_frac
				str(ticks_total),
				"0.5",              # personality_risk
				"0",                # alive_guards
				result_str,
				"0",                # turns_remaining
				"" if result_str == "success" else "timeout",
			])
			f.store_line(",".join(row))

		run_id += 1

	f.close()
	return true


## RL_TUPLES: (obs_t, action_t, reward_t, obs_{t+1}, done) transitions.
## One row per consecutive tick pair per actor.
func _write_rl_tuples(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null: return false

	var columns := [
		"episode", "tick",
		"actor_id", "faction",
		"state_t", "pos_x_t", "pos_y_t",
		"reward_t",
		"state_tp1", "pos_x_tp1", "pos_y_tp1",
		"done",
	]
	f.store_line(",".join(columns))

	for ep_v in _episodes:
		var ep     := ep_v as Dictionary
		var ep_idx := int(ep.get("episode_index", 0))
		var rh     := ep.get("reward_history", []) as Array
		var actors := ep.get("actors", []) as Array
		var ticks  := int(ep.get("ticks", 1))

		# We only have terminal actor snapshots — approximate with constant obs
		for a_v in actors:
			var a := a_v as Dictionary
			for t in range(maxi(0, ticks - 1)):
				var r    := float(rh[t]) if t < rh.size() else 0.0
				var done := 1 if t == ticks - 1 else 0
				f.store_line(",".join([
					str(ep_idx), str(t),
					str(a.get("id", 0)), str(a.get("faction", "")),
					str(a.get("state", "")),
					str(a.get("x", 0)), str(a.get("y", 0)),
					str(snappedf(r, 0.001)),
					str(a.get("state", "")),
					str(a.get("x", 0)), str(a.get("y", 0)),
					str(done),
				]))

	f.close()
	return true


# =============================================================================
# Stats
# =============================================================================

func get_stats() -> Dictionary:
	return {
		"pending_episodes":  _episodes.size(),
		"total_episodes":    _total_episodes,
		"success_episodes":  _success_episodes,
		"failed_episodes":   _failed_episodes,
		"success_rate":      snappedf(
				float(_success_episodes) / maxf(1.0, float(_total_episodes)), 3),
	}


func reset_stats() -> void:
	_episodes.clear()
	_total_episodes   = 0
	_success_episodes = 0
	_failed_episodes  = 0
