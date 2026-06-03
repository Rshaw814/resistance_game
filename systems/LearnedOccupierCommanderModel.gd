class_name LearnedOccupierCommanderModel
extends RefCounted

## Loads occupier_strategy_tree.json (trained by train_commander.py).
##
## Predicts the best group strategy from the CommandPicture + group state.
## Integrated as a soft override in EnemyCommanderAI.select_strategy():
## when the picture is weak (low confidence or no active contact) and the
## model predicts with high confidence, the ML recommendation takes over.
## When local evidence is strong (high-confidence sighting), the native
## hard-wired logic always wins.
##
## Bias threshold / override model (unlike the resistance side's additive bias,
## the occupier strategy is a discrete choice with no score dict to add to):
##   • picture_best_conf < OVERRIDE_CONF_CEILING  → ML may override
##   • ml_prob > OVERRIDE_ML_THRESHOLD            → ML overrides native result
##   • Otherwise                                  → native result unchanged
##
## Encoders: occupier_cmd_encoders.json (separate from resistance encoders).

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "occupier_strategy_tree.json"
const ENC_FILENAME  := "occupier_cmd_encoders.json"

## Only override the native strategy when the picture's best contact confidence
## is below this ceiling.  Strong intel → the hand-crafted logic handles it well.
const OVERRIDE_CONF_CEILING:  float = 0.45

## Minimum ML prediction probability to apply the override.
const OVERRIDE_ML_THRESHOLD:  float = 0.65

## Log1p features must match train_commander.py CMD_LOG1P exactly.
const LOG1P_FEATURES: Array = [
	"picture_contact_age",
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
		push_warning("LearnedOccupierCommanderModel: tree JSON parse failed")
		return false
	_tree = parsed_tree.get("tree", parsed_tree) as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedOccupierCommanderModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedOccupierCommanderModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Feature builder
# =============================================================================

## Build feature dict from a live EnemyCommandGroup and its CommandPicture.
## Call at the point of strategy selection (inside EnemyCommanderAI.select_strategy).
func build_features(grp: EnemyCommandGroup, picture: CommandPicture,
		tick: int) -> Dictionary:
	var has_contact:   int   = 0
	var best_conf:     float = 0.0
	var best_urgency:  float = 0.0
	var contact_count: int   = 0
	var contact_age:   int   = 9999
	var uncertainty:   float = 0.0

	if picture != null:
		has_contact   = 1 if picture.has_active_contact() else 0
		var bc := picture.best_contact()
		if not bc.is_empty():
			best_conf    = snappedf(float(bc.get("confidence",  0.0)), 0.001)
			uncertainty  = snappedf(float(bc.get("uncertainty", 0.0)), 0.001)
			var bc_tick: int = int(bc.get("tick_updated", tick))
			contact_age  = tick - bc_tick
			var c := best_conf
			if   c >= 0.80: best_urgency = 0.95
			elif c >= 0.60: best_urgency = 0.80
			elif c >= 0.40: best_urgency = 0.65
			elif c >= 0.25: best_urgency = 0.45
			else:           best_urgency = 0.25
		contact_count = picture.active_contacts().size()

	var has_obj: int = 1 if grp.priority_objective != Vector2i(-1, -1) else 0

	return {
		"mission_type":          GameWorld.mission_type,
		# prev_strategy intentionally excluded — it causes trivial leakage when strategy
		# rarely changes (1.000 importance in single-mission-type training data).
		"organization_quality":  snappedf(grp.organization_quality, 0.001),
		"chaos_level":           snappedf(grp.chaos_level, 0.001),
		"group_size":            float(grp.member_ids.size()),
		"picture_has_contact":   float(has_contact),
		"picture_best_conf":     best_conf,
		"picture_best_urgency":  best_urgency,
		"picture_contact_count": float(contact_count),
		"picture_contact_age":   float(contact_age),
		"picture_uncertainty":   uncertainty,
		"has_priority_obj":      float(has_obj),
	}


# =============================================================================
# Prediction / override
# =============================================================================

## Returns the ML-predicted strategy, or "" if model unavailable / not confident.
func predict(grp: EnemyCommandGroup, picture: CommandPicture,
		tick: int) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {}
	var features := build_features(grp, picture, tick)
	var leaf     := _find_leaf(_tree, features)
	return {
		"strategy": str(leaf.get("leaf", "")),
		"prob":     float(leaf.get("prob", 0.0)),
	}


## Apply a soft strategy override.
## Returns the ML-recommended strategy if conditions are met; otherwise returns
## `native_strategy` unchanged.
##
## Override fires when ALL of:
##   1. Picture evidence is weak (best_conf < OVERRIDE_CONF_CEILING)
##   2. ML confidence >= OVERRIDE_ML_THRESHOLD
##   3. ML suggests a valid, non-empty strategy
func maybe_override(native_strategy: String, grp: EnemyCommandGroup,
		picture: CommandPicture, tick: int) -> String:
	if not _loaded or _tree.is_empty():
		return native_strategy

	# Don't override when evidence is strong — the native logic is calibrated for this.
	var best_conf: float = 0.0
	if picture != null:
		var bc := picture.best_contact()
		if not bc.is_empty():
			best_conf = float(bc.get("confidence", 0.0))
	if best_conf >= OVERRIDE_CONF_CEILING:
		return native_strategy

	var result := predict(grp, picture, tick)
	if result.is_empty():
		return native_strategy

	var ml_strategy: String = result.get("strategy", "")
	var ml_prob:     float  = float(result.get("prob", 0.0))

	if ml_strategy == "" or ml_prob < OVERRIDE_ML_THRESHOLD:
		return native_strategy

	return ml_strategy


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
