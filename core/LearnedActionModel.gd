class_name LearnedActionModel
extends RefCounted

## Loads and traverses a decision tree exported by train_model.py.
##
## Tree JSON format:
##   Split: {"feature": "danger_cur", "threshold": 2.5,
##            "left": {...}, "right": {...}}
##   Leaf:  {"leaf": "move", "prob": 0.92, "samples": 1200}
##
## Features that were log1p-scaled during training are listed in LOG1P_FEATURES.
## Categorical features are looked up in the encoders dict (encoders.json).
## The GDScript tree traversal mirrors the Python prediction exactly.

static var MODELS_DIR: String:
	get: return ProjectSettings.globalize_path("res://active_models")

## Features that were log1p-transformed before tree splitting.
## We must apply the same transform before comparing to thresholds.
const LOG1P_FEATURES := ["danger_cur", "next_tile_danger", "belief_spread"]

## Returned when the model is unloaded or encounters an error.
const FALLBACK := ""

var _tree:     Dictionary = {}
var _encoders: Dictionary = {}
var _loaded:   bool       = false

# =============================================================================
# Loading
# =============================================================================

## Load a tree JSON and its encoder vocab.  Returns true on success.
func load_model(tree_filename: String = "action_tree.json") -> bool:
	var tree_path := "%s/%s" % [MODELS_DIR, tree_filename]
	var enc_path  := "%s/encoders.json" % MODELS_DIR

	var tf := FileAccess.open(tree_path, FileAccess.READ)
	if tf == null:
		push_warning("LearnedActionModel: cannot open %s" % tree_path)
		return false
	var parsed_tree = JSON.parse_string(tf.get_as_text())
	tf.close()
	if not parsed_tree is Dictionary:
		push_warning("LearnedActionModel: tree JSON parse failed")
		return false
	_tree = parsed_tree as Dictionary

	var ef := FileAccess.open(enc_path, FileAccess.READ)
	if ef == null:
		push_warning("LearnedActionModel: cannot open %s" % enc_path)
		return false
	var parsed_enc = JSON.parse_string(ef.get_as_text())
	ef.close()
	if not parsed_enc is Dictionary:
		push_warning("LearnedActionModel: encoders JSON parse failed")
		return false
	_encoders = parsed_enc as Dictionary

	_loaded = true
	return true

func is_loaded() -> bool:
	return _loaded

# =============================================================================
# Prediction
# =============================================================================

## Predict an action label from a raw feature dictionary.
## Returns one of "move" | "hide" | "evade" | "recon" | "" (unloaded/error).
func predict(features: Dictionary) -> String:
	if not _loaded or _tree.is_empty():
		return FALLBACK
	var leaf := _find_leaf(_tree, features)
	return leaf.get("leaf", FALLBACK)

## Like predict() but also returns the leaf's confidence probability.
func predict_conf(features: Dictionary) -> Dictionary:
	if not _loaded or _tree.is_empty():
		return {"action": FALLBACK, "prob": 0.0}
	var leaf := _find_leaf(_tree, features)
	return {
		"action": leaf.get("leaf", FALLBACK),
		"prob":   float(leaf.get("prob", 0.0)),
	}

# =============================================================================
# Feature builder  (called by ResistanceOperativeAgent)
# =============================================================================

## Build the complete feature dictionary from a live operative.
## All values are raw (unscaled) — encoding/log-scaling is done inside predict().
func build_features(op: ResistanceOperativeAgent, world: Array) -> Dictionary:
	var path_rem: int = maxi(0, op.path.size() - op._path_step)

	# Danger — use probabilistic cache when valid, fall back to classic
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
		obj_dist = float(abs(op.pos.x - op.objective_pos.x) \
			+ abs(op.pos.y - op.objective_pos.y))
	var ext_dist: float = -1.0
	if op.extraction_pos != Vector2i(-1, -1):
		ext_dist = float(abs(op.pos.x - op.extraction_pos.x) \
			+ abs(op.pos.y - op.extraction_pos.y))

	return {
		# Categoricals — raw strings; _encode_feature() maps to integer codes
		"mission_type": GameWorld.mission_type,
		"res_role":     op.res_role,
		"active_order": op._active_order.get("type", ""),
		"state_before": op.state,
		# Numerics — raw, unscaled
		"danger_cur":       danger_cur,
		"next_tile_danger": next_d,
		"confidence":       op.confidence,
		"known_guards_n":   float(op.known_guards.size()),
		"alerted_n":        float(alerted_n),
		"belief_tracked":   float(op.belief_system.tracked_count() \
			if op.belief_system != null else 0),
		"belief_spread":    (op.belief_system.mean_spread() \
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
	var fname: String = node["feature"]
	var thresh: float = float(node["threshold"])
	var encoded: float = _encode_feature(fname, features.get(fname, 0.0))
	if encoded <= thresh:
		return _find_leaf(node["left"] as Dictionary, features)
	else:
		return _find_leaf(node["right"] as Dictionary, features)

func _encode_feature(name: String, raw_value: Variant) -> float:
	# Categorical: look up integer code from the encoder vocab
	if _encoders.has(name):
		var vocab := _encoders[name] as Dictionary
		var key   := str(raw_value)
		if vocab.has(key):
			return float(int(vocab[key]))
		return -1.0   # unseen label — goes left at any split

	# Numeric: apply log1p transform for heavy-tail features (matches Python)
	var val: float = float(raw_value)
	if name in LOG1P_FEATURES:
		val = log(1.0 + maxf(val, 0.0))
	return val
