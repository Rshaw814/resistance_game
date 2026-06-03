class_name BeliefLogger
extends RefCounted

const GymActor  = preload("res://gyms/GymActor.gd")
const BeliefMap = preload("res://gyms/BeliefMap.gd")

## Delta-compressed belief state logger for gym episodes.
##
## Records the evolution of every actor's belief map across an episode.
## Compression strategy:
##   - Full snapshot every SNAPSHOT_INTERVAL ticks
##   - Delta records between snapshots (only changed cells)
##   - Entity records logged whenever they change
##
## Output: Array of frame dicts, suitable for TrainingDatasetExporter.
##
## Memory budget: 200 ticks × 4 actors × ~50 changed cells/tick
##   ≈ 40,000 cell records — well within RAM.

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

const SNAPSHOT_INTERVAL: int   = 20     # full snapshot every N ticks
const MIN_DELTA:          float = 0.01  # min change to log a cell delta
const MAX_FRAMES:         int   = 10000 # safety cap

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

var _episode_index:  int    = 0
var _gym_name:       String = ""
var _rng_seed:       int    = 0

## Accumulated frames for the current episode.
var _frames: Array = []

## Per-actor previous belief snapshots for delta computation.
## actor_id → {layer: PackedFloat32Array}
var _prev_snapshots: Dictionary = {}

## Entity record cache for delta detection.
## actor_id → {entity_key: {x, y, confidence, tick}}
var _prev_entities: Dictionary = {}

var _dropped: int = 0


# =============================================================================
# Episode lifecycle
# =============================================================================

func begin_episode(episode_index: int, gym_name: String, rng_seed: int) -> void:
	_episode_index = episode_index
	_gym_name      = gym_name
	_rng_seed      = rng_seed
	_frames.clear()
	_prev_snapshots.clear()
	_prev_entities.clear()
	_dropped = 0


## Called by GymBase every tick.
## actors: Array[GymActor]
## ground_truth: dict from gym._collect_ground_truth()
func log_tick(tick: int, actors: Array, ground_truth: Dictionary) -> void:
	if _frames.size() >= MAX_FRAMES:
		_dropped += 1
		return

	var frame: Dictionary = {
		"tick":         tick,
		"ground_truth": ground_truth,
		"actor_beliefs": [],
	}

	for a_v in actors:
		var a := a_v as GymActor
		if a.belief == null or not a.belief.is_initialized(): continue

		var is_snapshot := (tick % SNAPSHOT_INTERVAL == 0)
		var belief_entry: Dictionary

		if is_snapshot:
			belief_entry = _build_full_snapshot(a, tick)
			_store_snapshot_cache(a)
		else:
			belief_entry = _build_delta(a, tick)

		if belief_entry != null:
			frame["actor_beliefs"].append(belief_entry)

	_frames.append(frame)


func end_episode(episode_index: int, result: String,
		ticks: int, total_reward: float) -> void:
	# Final frame: mark episode outcome
	_frames.append({
		"tick":         ticks,
		"episode_end":  true,
		"result":       result,
		"total_reward": snappedf(total_reward, 0.001),
		"dropped":      _dropped,
	})


# =============================================================================
# Snapshot builders
# =============================================================================

func _build_full_snapshot(a: GymActor, tick: int) -> Dictionary:
	return {
		"actor_id":  a.actor_id,
		"faction":   a.faction,
		"type":      "snapshot",
		"tick":      tick,
		"cells":     a.belief.to_sparse_snapshot(),
		"entities":  _copy_entity_records(a.belief.entity_records),
	}


func _build_delta(a: GymActor, tick: int) -> Dictionary:
	var prev_snap := _prev_snapshots.get(a.actor_id, {}) as Dictionary
	if prev_snap.is_empty():
		# No previous snapshot — emit a full one
		var snap := _build_full_snapshot(a, tick)
		_store_snapshot_cache(a)
		return snap

	var changed_cells: Dictionary = {}

	# Compare each layer
	var layers := ["enemy", "friendly", "objective", "danger"]
	for layer in layers:
		var cur_arr: PackedFloat32Array = _get_layer_array(a.belief, layer)
		var prv_arr: PackedFloat32Array = prev_snap.get(layer, PackedFloat32Array()) as PackedFloat32Array
		if prv_arr.size() != cur_arr.size():
			continue
		for i in range(cur_arr.size()):
			var delta := absf(cur_arr[i] - prv_arr[i])
			if delta >= MIN_DELTA:
				var x := i % a.belief.width
				var y := i / a.belief.width
				var key := "%d,%d" % [x, y]
				if not changed_cells.has(key):
					changed_cells[key] = {}
				(changed_cells[key] as Dictionary)[layer[0]] = snappedf(cur_arr[i], 0.001)

	# Entity deltas
	var entity_deltas: Dictionary = {}
	var prev_ents := _prev_entities.get(a.actor_id, {}) as Dictionary
	for ek in a.belief.entity_records:
		var cur_rec := a.belief.entity_records[ek] as Dictionary
		var prv_rec := prev_ents.get(ek, {}) as Dictionary
		if prv_rec.is_empty() \
				or int(cur_rec.get("tick", -1)) != int(prv_rec.get("tick", -1)) \
				or absf(float(cur_rec.get("confidence", 0)) - float(prv_rec.get("confidence", 0))) >= MIN_DELTA:
			entity_deltas[ek] = cur_rec

	# Update caches
	_store_snapshot_cache(a)

	if changed_cells.is_empty() and entity_deltas.is_empty():
		return {}   # no change — caller can skip

	return {
		"actor_id": a.actor_id,
		"faction":  a.faction,
		"type":     "delta",
		"tick":     tick,
		"cells":    changed_cells,
		"entities": entity_deltas,
	}


func _store_snapshot_cache(a: GymActor) -> void:
	_prev_snapshots[a.actor_id] = {
		"enemy":     _get_layer_array(a.belief, "enemy").duplicate(),
		"friendly":  _get_layer_array(a.belief, "friendly").duplicate(),
		"objective": _get_layer_array(a.belief, "objective").duplicate(),
		"danger":    _get_layer_array(a.belief, "danger").duplicate(),
	}
	_prev_entities[a.actor_id] = _copy_entity_records(a.belief.entity_records)


func _get_layer_array(bm: BeliefMap, layer: String) -> PackedFloat32Array:
	match layer:
		"enemy":     return bm._enemy
		"friendly":  return bm._friendly
		"cover":     return bm._cover
		"building":  return bm._building
		"objective": return bm._objective
		"danger":    return bm._danger
	return PackedFloat32Array()


func _copy_entity_records(recs: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for k in recs:
		out[k] = (recs[k] as Dictionary).duplicate()
	return out


# =============================================================================
# Export
# =============================================================================

## Return all logged frames as a flat array (for TrainingDatasetExporter).
func get_frames() -> Array:
	return _frames.duplicate()


## Return summary stats.
func get_stats() -> Dictionary:
	var snapshot_count := 0
	var delta_count    := 0
	var total_cells    := 0
	for frame_v in _frames:
		var frame := frame_v as Dictionary
		for ab_v in (frame.get("actor_beliefs", []) as Array):
			var ab := ab_v as Dictionary
			if ab.get("type", "") == "snapshot":
				snapshot_count += 1
				total_cells    += (ab.get("cells", {}) as Dictionary).size()
			elif ab.get("type", "") == "delta":
				delta_count += 1
				total_cells += (ab.get("cells", {}) as Dictionary).size()
	return {
		"episode":        _episode_index,
		"gym":            _gym_name,
		"frames":         _frames.size(),
		"snapshots":      snapshot_count,
		"deltas":         delta_count,
		"total_cells":    total_cells,
		"dropped_frames": _dropped,
	}


## Clear all frame data (call after export to free memory).
func flush() -> void:
	_frames.clear()
	_prev_snapshots.clear()
	_prev_entities.clear()
	_dropped = 0
