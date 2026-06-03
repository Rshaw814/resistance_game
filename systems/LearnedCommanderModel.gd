class_name LearnedCommanderModel
extends RefCounted

## Loads resistance_strategy_tree.json (trained by train_resistance_commander.py).
##
## Predicts the best strategic objective from the commander's world model state.
## Integrated as an ADDITIVE BIAS on top of the hand-crafted score_objectives()
## output — it never fully overrides the scoring, it shifts scores toward the
## ML-recommended strategy in proportion to prediction confidence.
##
## Bias formula:
##   boost = (ml_prob - BIAS_THRESHOLD) * BIAS_SCALE
##   e.g. 80% confidence → boost = (0.80 - 0.50) * 8.0 = +2.4 to the ML strategy's score
##
## Encoder note: resistance_cmd_encoders.json uses prefix "cmd_" for commander
## categoricals (e.g. "cmd_mission_type") to distinguish them from squad encoders
## ("squad_mission_type") which live in the same file.

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "resistance_strategy_tree.json"
const ENC_FILENAME  := "resistance_cmd_encoders.json"

## Only apply bias when ML confidence exceeds this threshold.
const BIAS_THRESHOLD: float = 0.50
## Points added per unit of confidence above the threshold.
## At 100% confidence: boost = (1.0 - 0.5) × 8.0 = +4.0 points.
const BIAS_SCALE:     float = 8.0

## Features scaled with log1p before tree comparison.
const LOG1P_FEATURES := [
	"known_guards", "suspected_guards",
	"estimated_enemy_strength", "casualties", "discovered_objectives",
]

var _tree:     Dictionary = {}
var _encoders: Dictionary = {}
var _loaded:   bool       = false


# =============================================================================
# Loading
# =============================================================================

func load_model() -> bool:
	var tree_path := "%s/%s" % [ACTIVE_DIR, TREE_FILENAME]
	var enc_path  := "%s/%s" % [ACTIVE_DIR, ENC_FILENAME]

	var tf := FileAccess.open(tree_path, FileAccess.READ)
	if tf == null:
		return false   # not active — silent
	var parsed_tree = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed_tree is Dictionary:
		push_warning("LearnedCommanderModel: tree JSON parse failed")
		return false
	_tree = parsed_tree as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedCommanderModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedCommanderModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Prediction
# =============================================================================

## Returns {"strategy": String, "prob": float} or {} when unavailable.
func predict(features: Dictionary) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {}
	var leaf := _find_leaf(_tree.get("tree", _tree) as Dictionary, features)
	return {
		"strategy": leaf.get("leaf", ""),
		"prob":     float(leaf.get("prob", 0.0)),
	}


## Apply ML bias to an existing scores dict (from score_objectives).
## Boosts the ML-recommended strategy's score if confidence > BIAS_THRESHOLD.
## Modifies the dict in-place.
func apply_bias(scores: Dictionary, world: ResistanceWorldModel,
		mission_type: String) -> void:
	if not _loaded:
		return
	var features := build_features(world, mission_type)
	var result   := predict(features)
	if result.is_empty():
		return
	var ml_strat: String = result.get("strategy", "")
	var ml_prob:  float  = float(result.get("prob", 0.0))
	if ml_strat == "" or ml_prob <= BIAS_THRESHOLD:
		return
	var boost: float = (ml_prob - BIAS_THRESHOLD) * BIAS_SCALE
	scores[ml_strat] = scores.get(ml_strat, 0.0) + boost


# =============================================================================
# Feature builder
# =============================================================================

func build_features(world: ResistanceWorldModel, mission_type: String) -> Dictionary:
	return {
		"mission_type":             mission_type,
		"known_guards":             float(world.active_guard_count()),
		"suspected_guards":         float(world.suspected_guards.size()),
		"objectives_complete":      float(world.objectives_complete),
		"objectives_found":         float(world.objectives_found),
		"discovered_objectives":    float(world.discovered_objectives.size()),
		"extraction_known":         1.0 if world.best_extraction_pos() != Vector2i(-1,-1) else 0.0,
		"extraction_blocked":       float(_extraction_blocked(world)),
		"estimated_enemy_strength": float(world.enemy_strength_estimate),
		"enemy_readiness":          world.enemy_readiness_estimate,
		"friendly_alive":           float(world.believed_alive_count()),
		"casualties":               float(world.casualties),
		"wounded":                  float(world.wounded_count),
		"enemy_alerted":            1.0 if world.enemy_is_alerted() else 0.0,
	}


# =============================================================================
# Internal traversal
# =============================================================================

func _find_leaf(node: Dictionary, features: Dictionary) -> Dictionary:
	if node.has("leaf"):
		return node
	var fname:  String = node["feature"]
	var thresh: float  = float(node["threshold"])
	var val: float     = _encode_feature(fname, features.get(fname, 0.0))
	if val <= thresh:
		return _find_leaf(node["left"]  as Dictionary, features)
	else:
		return _find_leaf(node["right"] as Dictionary, features)


func _encode_feature(name: String, raw_value: Variant) -> float:
	# Commander categoricals are stored with "cmd_" prefix in the merged encoder file.
	var enc_key := "cmd_" + name
	if _encoders.has(enc_key):
		var vocab := _encoders[enc_key] as Dictionary
		var key   := str(raw_value)
		if vocab.has(key):
			return float(int(vocab[key]))
		return -1.0
	var val: float = float(raw_value)
	if name in LOG1P_FEATURES:
		val = log(1.0 + maxf(val, 0.0))
	return val


func _extraction_blocked(world: ResistanceWorldModel) -> int:
	for e in world.known_extraction:
		if (e as Dictionary).get("blocked", false):
			return 1
	return 0
