class_name LearnedSquadModel
extends RefCounted

## Loads resistance_squad_tree.json (trained by train_resistance_commander.py).
##
## Predicts the appropriate squad task for a given operative slot.
## Features: strategic_objective, operative_slot, known_guards_nearby, etc.
##
## Integration mode: HIGH_CONF_OVERRIDE
##   When the ML prediction confidence > OVERRIDE_THRESHOLD, the predicted
##   task replaces the rule-based assignment for that operative slot.
##   Below the threshold the rule-based assignment stands unchanged.
##
## This means the ML model can only change assignments it's confident about —
## so bugs from low-quality ML predictions don't silently degrade behaviour.
##
## Encoder note: squad categoricals use "squad_" prefix in the encoder file
## (e.g. "squad_mission_type", "squad_strategic_objective").

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "resistance_squad_tree.json"
const ENC_FILENAME  := "resistance_cmd_encoders.json"

## Minimum confidence required to override a rule-based task assignment.
const OVERRIDE_THRESHOLD: float = 0.85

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
		push_warning("LearnedSquadModel: tree JSON parse failed")
		return false
	_tree = parsed_tree as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedSquadModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedSquadModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Prediction
# =============================================================================

## Predict the task for one operative slot.
## Returns {"task": String, "prob": float} or {} when unavailable.
func predict_slot(strategic_type: String, operative_slot: int,
		known_guards: int, mission_type: String) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {}
	var features := {
		"mission_type":        mission_type,
		"strategic_objective": strategic_type,
		"operative_slot":      float(operative_slot),
		"known_guards_nearby": float(known_guards),
		"strategic_priority":  0.0,   # not used at inference; set to neutral
		"squad_size":          4.0,
		"casualties":          0.0,
		"wounded":             0.0,
		"extraction_reachable": 0.0,
	}
	var leaf := _find_leaf(_tree.get("tree", _tree) as Dictionary, features)
	return {
		"task": leaf.get("leaf", ""),
		"prob": float(leaf.get("prob", 0.0)),
	}


## Try to override a rule-based task string for one slot.
## Returns the ML-suggested task if confidence > OVERRIDE_THRESHOLD,
## otherwise returns rule_task unchanged.
func maybe_override_task(rule_task: String, strategic_type: String,
		operative_slot: int, known_guards: int,
		mission_type: String) -> String:
	var result := predict_slot(strategic_type, operative_slot,
		known_guards, mission_type)
	if result.is_empty():
		return rule_task
	var ml_task: String = result.get("task", "")
	var ml_prob: float  = float(result.get("prob", 0.0))
	if ml_task != "" and ml_task != rule_task and ml_prob >= OVERRIDE_THRESHOLD:
		return ml_task
	return rule_task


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
	# Squad categoricals are stored with "squad_" prefix in the merged encoder file.
	var enc_key := "squad_" + name
	if _encoders.has(enc_key):
		var vocab := _encoders[enc_key] as Dictionary
		var key   := str(raw_value)
		if vocab.has(key):
			return float(int(vocab[key]))
		return -1.0
	# Numeric — no log1p needed for squad features
	return float(raw_value)
