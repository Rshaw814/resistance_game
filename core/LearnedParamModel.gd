class_name LearnedParamModel
extends RefCounted

## Loads param_trees.json (trained by train_action_params.py).
##
## Predicts a full ActionParamSet from the current operative's feature vector.
## One regression tree per parameter; each leaf holds a float value rather
## than a class label.
##
## JSON format (one key per parameter name):
##   {
##     "danger_tolerance":  { split/leaf tree... },
##     "max_hide_ticks":    { split/leaf tree... },
##     ...
##   }
##
## Leaf node format (regression):
##   {"leaf": 3.75, "prob": 0.88, "samples": 142}
##   where "leaf" is the predicted float value,
##   "prob" is the fraction of training samples at this leaf that came from
##   successful runs (confidence proxy), "samples" is training set size.
##
## Split node format: identical to LearnedActionModel.
##   {"feature": "danger_cur", "threshold": 1.234, "left": {...}, "right": {...}}
##
## Uses the same encoders.json as LearnedActionModel and the same
## LOG1P_FEATURES transform so feature encoding is consistent across models.

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "param_trees.json"
const ENC_FILENAME  := "encoders.json"

## Minimum leaf success-fraction to apply a predicted value.
## Below this the prediction is unreliable — fall back to the default.
const MIN_LEAF_PROB: float = 0.40

const LOG1P_FEATURES := ["danger_cur", "next_tile_danger", "belief_spread"]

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
		return false   # model not active — silent
	var parsed = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed is Dictionary:
		push_warning("LearnedParamModel: param_trees.json parse failed")
		return false
	_trees = parsed as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedParamModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedParamModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Prediction
# =============================================================================

## Predict a full ActionParamSet from a feature dictionary.
## Falls back to ActionParamSet.defaults() for any parameter whose tree is
## absent or whose leaf confidence is below MIN_LEAF_PROB.
func predict(features: Dictionary) -> ActionParamSet:
	var ps := ActionParamSet.new()   # start from defaults
	if not _loaded or _trees.is_empty():
		return ps

	ps.danger_tolerance        = _predict_param("danger_tolerance",        features, ps.danger_tolerance)
	ps.danger_path_limit       = _predict_param("danger_path_limit",       features, ps.danger_path_limit)
	ps.max_hide_ticks          = roundi(_predict_param("max_hide_ticks",   features, float(ps.max_hide_ticks)))
	ps.evade_min_clear_ticks   = roundi(_predict_param("evade_min_clear_ticks", features, float(ps.evade_min_clear_ticks)))
	ps.belief_map_danger_scale = _predict_param("belief_map_danger_scale", features, ps.belief_map_danger_scale)
	ps.belief_conf_threshold   = _predict_param("belief_conf_threshold",   features, ps.belief_conf_threshold)
	ps.recon_duration_mult     = _predict_param("recon_duration_mult",     features, ps.recon_duration_mult)

	ps.clamp_to_valid()
	return ps


## Predict one parameter; returns default_val if tree missing or low-confidence.
func _predict_param(param_name: String, features: Dictionary,
		default_val: float) -> float:
	if not _trees.has(param_name):
		return default_val
	var leaf := _find_leaf(_trees[param_name] as Dictionary, features)
	var prob: float = float(leaf.get("prob", 0.0))
	if prob < MIN_LEAF_PROB:
		return default_val
	return float(leaf.get("leaf", default_val))


# =============================================================================
# Tree traversal (identical logic to LearnedActionModel)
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
