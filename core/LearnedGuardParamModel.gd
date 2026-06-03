class_name LearnedGuardParamModel
extends RefCounted

## Loads guard_param_trees.json (trained by train_guard_action_params.py).
##
## Predicts a full guard action_params dictionary from the patrol agent's
## current situational context.  One regression tree per parameter; each leaf
## holds a predicted float value.  Mirrors LearnedParamModel (resistance side).
##
## JSON format:
##   { "pursue_threshold": {tree}, "sweep_score_weight": {tree}, ... }
##
## Leaf:  {"leaf": 0.32, "prob": 0.85, "samples": 210}
## Split: {"feature": "suspicion", "threshold": 0.42, "left": {...}, "right": {...}}
##
## Encoders: guard_encoders.json  (separate vocab from resistance encoders.json).
##
## LOG1P features must match EXACTLY the LOG1P_FEATURES set in
## train_guard_action_params.py — both encode raw → log1p before comparing
## against tree thresholds, so any mismatch silently corrupts all splits on
## those features.

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "guard_param_trees.json"
const ENC_FILENAME  := "guard_encoders.json"

## Minimum leaf "prob" to trust a prediction.  Below this the tree has too few
## training samples at this leaf to be reliable — fall back to the default.
## Guard data is noisier than resistance data so we use a lower floor (0.30 vs
## the resistance side's 0.40).
const MIN_LEAF_PROB: float = 0.30

## Must match LOG1P_FEATURES in train_guard_action_params.py exactly.
const LOG1P_FEATURES: Array = [
	"belief_radius", "cleared_zones_n",
	"dist_to_belief", "alive_guards_n", "ticks_remaining",
	"objective_age", "objective_failed_attempts", "objective_reassignments",
]

var _trees:    Dictionary = {}   # param_name → tree root dict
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
		return false   # no model on disk — silent, not an error
	var parsed = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed is Dictionary:
		push_warning("LearnedGuardParamModel: guard_param_trees.json parse failed")
		return false
	_trees = parsed as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedGuardParamModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedGuardParamModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Feature builder
# =============================================================================

## Build the feature dictionary from a live PatrolAgent.
## All values are raw (pre-log, pre-encode); _encode_feature() handles transforms.
##
## NOTE: `ticks_remaining` cannot be known at inference time (it is a retroactive
## field in the training data).  It is set to 0.0 as a conservative approximation
## ("late in mission").  The other 23 features provide adequate signal.
func build_features(patrol: PatrolAgent) -> Dictionary:
	var b := patrol.belief

	var dist_to_belief: int = -1
	if b.is_active():
		dist_to_belief = abs(patrol.x - roundi(b.pos.x)) \
					   + abs(patrol.y - roundi(b.pos.y))

	var in_cover: int = 0
	if patrol._cover_target != Vector2i(-1, -1) \
			and patrol.x == patrol._cover_target.x \
			and patrol.y == patrol._cover_target.y:
		in_cover = 1

	var op_hp_frac: float = 1.0
	if GameWorld.player != null and GameWorld.player.max_hp > 0:
		op_hp_frac = float(GameWorld.player.hp) / float(GameWorld.player.max_hp)

	var alive_n: int = GameWorld.alive_patrol_count()

	# Objective contract fields — all -1 / "" when no contract active.
	var obj_type:    String = ""
	var obj_pri:     int    = -1
	var obj_age:     int    = -1
	var obj_score:   float  = 0.0
	var obj_frac:    float  = 0.0
	var obj_dist:    int    = -1
	var obj_recent:  float  = 0.0
	var obj_failed:  int    = 0
	var obj_reassign: int   = 0
	var c := patrol.active_contract
	if c != null:
		obj_type     = c.objective_type
		obj_pri      = c.priority
		obj_age      = c.ticks_active
		obj_score    = c.score_so_far
		obj_frac     = c.completion_fraction()
		obj_recent   = c.recent_progress()
		obj_failed   = c.failed_attempts
		obj_reassign = c.reassignments
		if c.target_position != Vector2i(-1, -1):
			obj_dist = abs(patrol.x - c.target_position.x) \
					 + abs(patrol.y - c.target_position.y)

	return {
		# Categoricals — raw strings; _encode_feature() maps to integer codes.
		"mission_type":   GameWorld.mission_type,
		"guard_type":     patrol.guard_type,
		"rank":           patrol.rank,
		"action_before":  patrol.current_action,
		"objective_type": obj_type,
		# Numerics — raw, unscaled.
		"alert_tier":     float(patrol.alert_tier),
		"suspicion":      patrol.suspicion,
		"belief_conf":    snappedf(b.confidence,             0.001),
		"belief_eff_conf": snappedf(b.effective_confidence(), 0.001),
		"belief_radius":  snappedf(b.radius,                 0.001),
		"cleared_zones_n": float(b.cleared_zones.size()),
		"belief_active":  float(1 if b.is_active() else 0),
		"in_cover":       float(in_cover),
		"is_peeking":     1.0 if patrol._is_peeking else 0.0,
		"dist_to_belief": float(dist_to_belief),
		"pers_aggression": patrol.personality.get("aggression", 1.0),
		"pers_caution":    patrol.personality.get("caution",    1.0),
		"pers_alertness":  patrol.personality.get("alertness",  1.0),
		"alive_guards_n": float(alive_n),
		"operative_hp_frac": op_hp_frac,
		"ticks_remaining": 0.0,   # retroactive in training; 0 = conservative estimate
		"objective_priority": float(obj_pri),
		"objective_age":      float(obj_age),
		"objective_score_so_far": obj_score,
		"objective_completion_fraction": obj_frac,
		"objective_distance": float(obj_dist),
		"objective_recent_progress": obj_recent,
		"objective_failed_attempts": float(obj_failed),
		"objective_reassignments":   float(obj_reassign),
	}


# =============================================================================
# Prediction
# =============================================================================

## Predict guard action parameters from the patrol's current state.
## Returns a Dictionary ready for patrol.set_action_params().
## Returns {} when the model is not loaded.
func predict(patrol: PatrolAgent) -> Dictionary:
	if not _loaded or _trees.is_empty():
		return {}
	return _predict_from_features(build_features(patrol))


## Predict from a pre-built feature dict (avoids rebuilding when the caller
## already has features in hand, e.g. when sharing with the action model).
func predict_from_features(features: Dictionary) -> Dictionary:
	if not _loaded or _trees.is_empty():
		return {}
	return _predict_from_features(features)


func _predict_from_features(features: Dictionary) -> Dictionary:
	var result: Dictionary = {}
	var defaults: Dictionary = PatrolAgent.DEFAULT_ACTION_PARAMS

	for param_name in _trees:
		var default_val: float = float(defaults.get(param_name, 0.0))
		result[param_name] = _predict_one(param_name, features, default_val)

	return result


func _predict_one(param_name: String, features: Dictionary,
		default_val: float) -> float:
	if not _trees.has(param_name):
		return default_val
	var leaf := _find_leaf(_trees[param_name] as Dictionary, features)
	if float(leaf.get("prob", 0.0)) < MIN_LEAF_PROB:
		return default_val
	return float(leaf.get("leaf", default_val))


# =============================================================================
# Tree traversal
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
	# Categorical: look up integer code from encoder vocab.
	if _encoders.has(name):
		var vocab := _encoders[name] as Dictionary
		var key   := str(raw_value)
		if vocab.has(key):
			return float(int(vocab[key]))
		return -1.0   # unseen label → goes left at any split
	# Numeric: apply log1p transform for heavy-tail features.
	var val: float = float(raw_value)
	if name in LOG1P_FEATURES:
		val = log(1.0 + maxf(val, 0.0))
	return val
