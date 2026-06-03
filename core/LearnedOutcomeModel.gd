class_name LearnedOutcomeModel
extends RefCounted

## Loads and queries outcome_tree.json (trained by train_model.py).
##
## Predicts whether the current operative situation will lead to success (1)
## or failure (0), returning a probability in [0, 1].
##
## Used as a supplementary signal — a predicted failure probability can
## nudge the operative toward more cautious behaviour (evade, hide) rather
## than directly overriding the state machine.
##
## Model features: same schema as LearnedActionModel (operative world-state).
## Uses the same encoders.json.

static var ACTIVE_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")
const TREE_FILENAME := "outcome_tree.json"
const ENC_FILENAME  := "encoders.json"

const LOG1P_FEATURES := ["danger_cur", "next_tile_danger", "belief_spread"]

const FALLBACK_PROB := 0.5   ## neutral when model unavailable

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
		return false   # model not active — silent, not an error
	var parsed_tree = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed_tree is Dictionary:
		push_warning("LearnedOutcomeModel: tree JSON parse failed")
		return false
	_tree = parsed_tree as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedOutcomeModel: encoders not found at %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedOutcomeModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true


func is_loaded() -> bool:
	return _loaded


# =============================================================================
# Prediction
# =============================================================================

## Returns estimated success probability [0..1].
## 0.5 = model unavailable or neutral.
func predict_success_prob(features: Dictionary) -> float:
	if not _loaded or _tree.is_empty():
		return FALLBACK_PROB
	var leaf := _find_leaf(_tree, features)
	var label: String = leaf.get("leaf", "")
	var prob:  float  = float(leaf.get("prob", 0.5))
	# "success" leaf → return prob directly; "failed" leaf → return 1.0 - prob
	if label == "success":
		return prob
	return 1.0 - prob


## Returns true when the model predicts failure with high confidence.
## threshold: minimum failure probability to consider risky (default 0.70).
func predicts_failure(features: Dictionary, threshold: float = 0.70) -> bool:
	return predict_success_prob(features) < (1.0 - threshold)


# =============================================================================
# Feature builder  (identical schema to LearnedActionModel.build_features)
# =============================================================================

func build_features(op: ResistanceOperativeAgent, world: Array) -> Dictionary:
	var path_rem: int = maxi(0, op.path.size() - op._path_step)

	var danger_cur: float = 0.0
	var next_d:     float = 0.0
	if op.belief_system != null and op.belief_system.is_grid_valid():
		danger_cur = op.belief_system.cached_danger_at(op.pos.x, op.pos.y)
		if path_rem > 0 and op._path_step < op.path.size():
			var nt := op.path[op._path_step] as Vector2i
			next_d = op.belief_system.cached_danger_at(nt.x, nt.y)
	elif op.danger != null and not world.is_empty():
		danger_cur = op.danger.danger_at(op.pos.x, op.pos.y, world, op.known_guards)
		if path_rem > 0 and op._path_step < op.path.size():
			var nt := op.path[op._path_step] as Vector2i
			next_d = op.danger.danger_at(nt.x, nt.y, world, op.known_guards)

	var alerted_n: int = 0
	for g in op.known_guards:
		if (g as Dictionary).get("alert", "") in ["hunting", "sweeping"]:
			alerted_n += 1

	var hp_frac: float = 1.0
	if op.proxies_player and GameWorld.player != null and GameWorld.player.max_hp > 0:
		hp_frac = float(GameWorld.player.hp) / float(GameWorld.player.max_hp)
	elif op.agent_state != null and op.agent_state.max_hp > 0:
		hp_frac = float(op.agent_state.hp) / float(op.agent_state.max_hp)

	var obj_dist: float = -1.0
	if op.objective_pos != Vector2i(-1, -1):
		obj_dist = float(abs(op.pos.x - op.objective_pos.x)
			+ abs(op.pos.y - op.objective_pos.y))
	var ext_dist: float = -1.0
	if op.extraction_pos != Vector2i(-1, -1):
		ext_dist = float(abs(op.pos.x - op.extraction_pos.x)
			+ abs(op.pos.y - op.extraction_pos.y))

	return {
		"mission_type":     GameWorld.mission_type,
		"res_role":         op.res_role,
		"active_order":     op._active_order.get("type", ""),
		"state_before":     op.state,
		"danger_cur":       danger_cur,
		"next_tile_danger": next_d,
		"confidence":       op.confidence,
		"known_guards_n":   float(op.known_guards.size()),
		"alerted_n":        float(alerted_n),
		"belief_tracked":   float(op.belief_system.tracked_count()
			if op.belief_system != null else 0),
		"belief_spread":    (op.belief_system.mean_spread()
			if op.belief_system != null else 0.0),
		"obj_complete":     1.0 if op.objective_complete else 0.0,
		"hp_frac":          hp_frac,
		"turns_elapsed":    float(op.turns_elapsed),
		"personality_risk": op.personality_risk,
		"alive_guards":     float(GameWorld.patrols.size()),
		"obj_dist":         obj_dist,
		"ext_dist":         ext_dist,
		"path_len":         float(path_rem),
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
