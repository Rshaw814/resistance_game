class_name ActionParamSet
extends RefCounted

## Per-operative behavioral parameters that can be overridden by the learned
## parameter model (LearnedParamModel).
##
## Defaults match the hand-tuned constants previously hard-coded in
## ResistanceOperativeAgent.  When no model is loaded these defaults apply,
## preserving existing behaviour exactly.
##
## Exploration noise (bulk-sim training mode):
##   randomize_for_exploration() perturbs each param within a bounded range
##   so bulk runs generate training data with varied param values.  The
##   SimDataLogger records which values were used; the Python trainer learns
##   which values correlate with success in each situational context.

# ---- Core danger thresholds ------------------------------------------------
## hide when _danger_score() exceeds this × personality_risk
var danger_tolerance:        float = 4.0
## reroute path when next tile danger exceeds this × personality_risk
var danger_path_limit:       float = 9.0

# ---- Hide / evade timing ---------------------------------------------------
## force reroute after hiding this many ticks
var max_hide_ticks:          int   = 20
## minimum ticks in evade before checking if clear
var evade_min_clear_ticks:   int   = 6

# ---- Belief system weighting -----------------------------------------------
## scale [0,1] belief_map danger into the DangerMapSystem range
var belief_map_danger_scale: float = 6.0
## minimum belief_map confidence to count an entity as known
var belief_conf_threshold:   float = 0.10

# ---- Recon timing ----------------------------------------------------------
## multiplier on RECON_DURATION (1.0 = use code default)
var recon_duration_mult:     float = 1.0


# =============================================================================
# Factories
# =============================================================================

## Returns a fresh set with default values (equivalent to the hand-tuned code).
static func defaults() -> ActionParamSet:
	return ActionParamSet.new()


## Returns a copy of this set as a Dictionary for logging / serialisation.
func to_dict() -> Dictionary:
	return {
		"param_danger_tolerance":        snappedf(danger_tolerance,        0.001),
		"param_danger_path_limit":       snappedf(danger_path_limit,       0.001),
		"param_max_hide_ticks":          max_hide_ticks,
		"param_evade_min_clear_ticks":   evade_min_clear_ticks,
		"param_belief_map_danger_scale": snappedf(belief_map_danger_scale, 0.001),
		"param_belief_conf_threshold":   snappedf(belief_conf_threshold,   0.001),
		"param_recon_duration_mult":     snappedf(recon_duration_mult,     0.001),
	}


## Perturb params within bounded ranges for training-data exploration.
## Called during bulk simulation so each run samples a different param set,
## giving the training script outcome variance to learn from.
## rng_seed: per-run seed for reproducibility.
func randomize_for_exploration(rng_seed: int = 0) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = rng_seed

	# Each param is sampled uniformly within ±RANGE of its default.
	# Ranges chosen so even the extremes produce plausible (if suboptimal) behaviour.
	danger_tolerance        = rng.randf_range(2.0,  7.0)   # default 4.0
	danger_path_limit       = rng.randf_range(5.0,  14.0)  # default 9.0
	max_hide_ticks          = rng.randi_range(8,    35)     # default 20
	evade_min_clear_ticks   = rng.randi_range(3,    12)     # default 6
	belief_map_danger_scale = rng.randf_range(2.0,  12.0)  # default 6.0
	belief_conf_threshold   = rng.randf_range(0.05, 0.25)  # default 0.10
	recon_duration_mult     = rng.randf_range(0.5,  2.0)   # default 1.0


## Clamp all params to valid ranges (call after loading from a model).
func clamp_to_valid() -> void:
	danger_tolerance        = clampf(danger_tolerance,        0.5,  20.0)
	danger_path_limit       = clampf(danger_path_limit,       danger_tolerance, 30.0)
	max_hide_ticks          = clampi(max_hide_ticks,          4,    60)
	evade_min_clear_ticks   = clampi(evade_min_clear_ticks,   2,    20)
	belief_map_danger_scale = clampf(belief_map_danger_scale, 1.0,  20.0)
	belief_conf_threshold   = clampf(belief_conf_threshold,   0.01, 0.50)
	recon_duration_mult     = clampf(recon_duration_mult,     0.25, 4.0)
