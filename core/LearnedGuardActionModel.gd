class_name LearnedGuardActionModel
extends RefCounted

## Loads guard_action_tree.json (trained by train_guard_model.py).
##
## Predicts the most likely next guard action at decision points and returns an
## additive score bias that _score_actions() blends in.  The bias is additive
## rather than a hard override so the native Boltzmann scoring still dominates
## when local evidence is strong — a guard who clearly sees the operative engages
## regardless of what the model says.
##
## Usage in PatrolAgent._score_actions():
##   var biases := _guard_action_model.score_biases_from_features(features)
##   for action in biases:
##       scores[action] = scores.get(action, 0.0) + biases[action]
##   # then prune / sample as normal
##
## Format: identical shallow classification tree to LearnedActionModel.
## Leaf:  {"leaf": "pursue", "prob": 0.78, "samples": 430}
## Split: {"feature": "suspicion", "threshold": 0.42, "left": {...}, "right": {...}}
##
## LOG1P features must match EXACTLY the LOG1P_FEATURES in train_guard_model.py.

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "guard_action_tree.json"
const ENC_FILENAME  := "guard_encoders.json"

const FALLBACK := ""

## Maximum additive bias injected for a single action.  This caps how much the
## ML model can skew scoring without hard-overriding native evidence.  At 1.5
## the model can double a mid-strength score (≈0.8) but cannot lift a 0-scored
## action above the native pruning threshold on its own.
const MAX_BIAS: float = 1.5

## Minimum predicted probability to inject any bias.  Below this the prediction
## is too uncertain to be worth applying.
const MIN_PRED_PROB: float = 0.50

## Must match LOG1P_FEATURES in train_guard_model.py exactly.
const LOG1P_FEATURES: Array = [
	"dist_to_belief", "ticks_remaining", "objective_age",
	"objective_distance", "objective_failed_attempts", "objective_reassignments",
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
		return false   # model not active — silent
	var parsed_tree = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed_tree is Dictionary:
		push_warning("LearnedGuardActionModel: tree JSON parse failed")
		return false
	_tree = parsed_tree as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedGuardActionModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedGuardActionModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Feature builder  (same schema as LearnedGuardParamModel.build_features)
# =============================================================================

## Build feature dict from a live PatrolAgent.
## Identical schema to LearnedGuardParamModel — callers that use both models
## should build features once and pass to both predict_from_features() and
## score_biases_from_features() to avoid duplicate computation.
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
		"mission_type":   GameWorld.mission_type,
		"guard_type":     patrol.guard_type,
		"rank":           patrol.rank,
		"action_before":  patrol.current_action,
		"objective_type": obj_type,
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
		"ticks_remaining": 0.0,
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

## Predict the most likely action label.
## Returns "" when model unavailable or confidence is too low.
func predict(patrol: PatrolAgent) -> String:
	if not _loaded or _tree.is_empty():
		return FALLBACK
	var leaf := _find_leaf(_tree, build_features(patrol))
	return str(leaf.get("leaf", FALLBACK))


## Predict with confidence probability.
func predict_conf(patrol: PatrolAgent) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {"action": FALLBACK, "prob": 0.0}
	var leaf := _find_leaf(_tree, build_features(patrol))
	return {
		"action": str(leaf.get("leaf", FALLBACK)),
		"prob":   float(leaf.get("prob", 0.0)),
	}


## Return additive score biases to apply in _score_actions() BEFORE pruning.
##
## The predicted action receives a positive additive bias that scales linearly
## from 0 (at prob == MIN_PRED_PROB) to MAX_BIAS (at prob == 1.0).  This means:
##   • High-confidence predictions meaningfully shift the score distribution.
##   • Uncertain predictions (prob ≈ 0.5) contribute almost nothing.
##   • The native scorer still wins when local evidence is strong.
##
## Returns {} when model is unavailable or the prediction is too uncertain.
func score_biases(patrol: PatrolAgent) -> Dictionary:
	return score_biases_from_features(build_features(patrol))


## Score biases from a pre-built feature dict.  Use this when you are calling
## both the param model and the action model on the same tick — build features
## once and pass to both.
func score_biases_from_features(features: Dictionary) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {}
	var leaf := _find_leaf(_tree, features)
	var action: String = str(leaf.get("leaf", ""))
	var prob:   float  = float(leaf.get("prob", 0.0))
	if action == "" or prob < MIN_PRED_PROB:
		return {}
	# Linear scale: 0 at min prob, MAX_BIAS at prob=1.
	var t: float  = (prob - MIN_PRED_PROB) / (1.0 - MIN_PRED_PROB)
	var bias: float = clampf(t * MAX_BIAS, 0.0, MAX_BIAS)
	return {action: bias}


# =============================================================================
# Traversal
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
	if _encoders.has(name):
		var vocab := _encoders[name] as Dictionary
		var key   := str(raw_value)
		if vocab.has(key):
			return float(int(vocab[key]))
		return -1.0
	var val: float = float(raw_value)
	if name in LOG1P_FEATURES:
		val = log(1.0 + maxf(val, 0.0))
	return val
