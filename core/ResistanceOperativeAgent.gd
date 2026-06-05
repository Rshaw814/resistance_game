class_name ResistanceOperativeAgent
extends RefCounted

# ============================================================================
# AI-controlled resistance operative.
#
# Controls GameWorld.player.x/y each tick so that the existing guard
# perception (LOS, noise, belief) and mission logic work without modification.
#
# Knowledge rules (mirrors how guards perceive the player):
#   KNOWS      — mission objective position, extraction zone (briefing)
#   SEES       — guards within OPERATIVE_VISION_RADIUS with clear LOS
#   HEARS      — hunting/sweeping guards shouting within HEAR_ALERT_RADIUS
#              — moving guards at close range (footsteps, HEAR_FOOTSTEP_RADIUS)
#   REMEMBERS  — guard positions for GUARD_MEMORY_TICKS after last observation;
#                sound-detected positions carry positional jitter + lower confidence
#   DOES NOT KNOW — guard routes, exact positions beyond hearing/sight
# ============================================================================

# ---- State constants --------------------------------------------------------
const STATE_PLAN_OBJ  = "plan_to_objective"
const STATE_SCOUT     = "scout_area"         # move toward objective while blending, below conf threshold
const STATE_MOVE_OBJ  = "move_to_objective"
const STATE_HIDE      = "hide_or_wait"
const STATE_REROUTE   = "reroute"
const STATE_DO_OBJ    = "complete_objective"
const STATE_PLAN_EXT  = "plan_to_extract"
const STATE_MOVE_EXT  = "move_to_extract"
const STATE_EVADE     = "evade_contact"
const STATE_RECON         = "recon_scan"
const STATE_FOLLOW_ORDER  = "follow_order"   # navigating to a commander-issued waypoint
const STATE_SUCCESS   = "success"
const STATE_FAILED    = "failed"

# ---- Positions --------------------------------------------------------------
var pos:                Vector2i = Vector2i(2, 2)
# objective_pos: the passable tile the operative navigates to (access tile, safe A* target).
# objective_world_tile: the building center used for interaction proximity checks.
# These are kept separate because the building interior is solid (impassable).
var objective_pos:       Vector2i = Vector2i(-1, -1)
var objective_world_tile: Vector2i = Vector2i(-1, -1)
var extraction_pos:      Vector2i = Vector2i(-1, -1)   # nearest base_level>=1 tile

# ---- Mission state ----------------------------------------------------------
var objective_complete: bool   = false
var state:              String = STATE_PLAN_OBJ

# ---- Navigation -------------------------------------------------------------
var path:       Array = []   # Array[Vector2i] remaining steps
var _path_step: int   = 0

# ---- Danger system ----------------------------------------------------------
var danger: DangerMapSystem = null

# ---- Perception constants ---------------------------------------------------
const OPERATIVE_VISION_RADIUS: int   = 7    # tiles, same as PLAYER_VISION_RADIUS
const HEAR_ALERT_RADIUS:       int   = 8    # hunting/sweeping guards heard shouting
const HEAR_FOOTSTEP_RADIUS:    int   = 4    # moving guards heard at close range
const SOUND_CONF_ALERT:        float = 0.55 # confidence of a heard alert shout
const SOUND_CONF_FOOTSTEP:     float = 0.30 # confidence of heard footsteps

# ---- Guard memory -----------------------------------------------------------
# Each entry: {id, x, y, alert, conf, source, last_tick}
#   source — "sight" | "alert_shout" | "footstep"
#   conf   — [0..1] how certain the position is
var known_guards: Array = []
const GUARD_MEMORY_TICKS: int = 12

# ---- Personality (randomised per operative) ---------------------------------
# risk_tolerance > 1.0 = bolder, pushes through more danger before hiding.
# risk_tolerance < 1.0 = cautious, hides earlier and stays hidden longer.
var personality_risk: float = 1.0

# ---- Behavior tuning --------------------------------------------------------
# Calibrated against DangerMapSystem: one hunting guard at dist 2 with LOS ≈ 10.5
var danger_tolerance:  float = 4.0    # hide when danger exceeds this (× personality_risk)
var danger_path_limit: float = 9.0    # reroute when next path tile exceeds this (× personality_risk)
var max_hide_ticks:    int   = 20     # force reroute after hiding this long
var max_stuck_ticks:   int   = 8      # force reroute after being stuck this long

# ---- Path failure retry -----------------------------------------------------
var _path_fail_count: int = 0
const MAX_PATH_FAILS: int  = 6

# ---- Reroute commit ---------------------------------------------------------
# After finding an alternate route, commit to it for N ticks and skip the
# per-step danger gate — prevents oscillating between 2-3 step short paths.
var _reroute_commit: int = 0
const REROUTE_COMMIT_TICKS: int = 5

# ---- Takedown cooldown ------------------------------------------------------
var _takedown_cooldown: int    = 0
const TAKEDOWN_COOLDOWN_TICKS:   int = 8   # ticks after a failed attempt before retrying
const EMERGENCY_COOLDOWN_TICKS:  int = 3   # minimum wait even for emergency attempts

# ---- Real-time movement (ai_view mode) --------------------------------------
# When true the Player3D physics body moves the operative; _step_to() is a no-op
# and _sync_player_pos() reads back the grid position instead of writing it.
var realtime_mode: bool = false
# Metres from a waypoint centre at which we consider it "reached" and advance.
const RT_WAYPOINT_REACH_DIST: float = 1.8

# ---- Evasion ----------------------------------------------------------------
# Consecutive ticks with no active hunter LOS before we exit evade mode.
var _evade_clear_ticks: int = 0
const EVADE_CLEAR_TICKS:   int = 2   # 2 consecutive clear ticks sufficient — guard AI handles its own cooldown

# ---- Confidence -------------------------------------------------------------
# Tracks how well the operative knows the area they're moving through.
# Drives path danger weighting and movement caution — low confidence forces
# cover-hugging cautious routes; high confidence allows more direct movement.
#
#   Starts at 0.15 (almost nothing known).
#   Rises toward target = CONF_MIN + (known_guards × CONF_PER_GUARD) each tick.
#   Boosted by CONF_SCAN_BONUS each time a recon cycle completes.
#   Decays at CONF_DECAY per tick so stale intel loses value.
var confidence:        float = 0.15
var _recon_scans_done: int   = 0    # completed scan cycles (first scan is 2× duration)
const CONF_MIN:        float = 0.10
const CONF_MAX:        float = 1.00
const CONF_PER_GUARD:  float = 0.18   # confidence target added per known guard position
const CONF_SCAN_BONUS: float = 0.12   # one-time boost when a scan cycle completes
const CONF_DECAY:      float = 0.004  # confidence lost per tick as intel ages
const CONF_RAMP:       float = 0.05   # max confidence gained per tick when guards visible

# ---- Confidence gate (3b placeholder) ---------------------------------------
# The operative's meta-goal is to destabilize the occupation, but it ACTS on
# the information it currently has. Until it knows enough about its immediate
# environment, it scouts while blending in rather than committing to an
# objective action. Actions that require exposing the operative (commit to
# objective, engage, takedown) are gated on confidence >= this threshold.
# This is the trainable parameter for the eventual EV-based 3b policy.
const CONF_ACT_THRESHOLD: float = 0.35   # must know ≥ 2 guard positions to commit

# ---- Exposure ---------------------------------------------------------------
# Open-ground penalty added to A* tile costs, scaled by (1 - confidence).
# At low confidence exposed tiles are heavily penalised; operative routes along
# building walls and through alleys. At high confidence the penalty fades away.
const EXPOSURE_WEIGHT: float = 0.80

# ---- Cautious movement pace -------------------------------------------------
# Ticks to wait before the next step (tick-based) or before resuming movement
# (real-time, signalled to the controller via is_move_paused()).
# Set after crossing into an exposed tile when confidence is low.
var _move_pause: int = 0

# ---- Recon / scan -----------------------------------------------------------
# Operative deliberately stops to observe guard positions before committing to a route.
# In real-time mode the controller holds ai_wish_dir = ZERO so the body stays still.
var _recon_ticks:      int = 0   # ticks spent in current scan window
var _steps_since_scan: int = 0   # movement steps since last deliberate scan pause
const RECON_DURATION:       int = 4    # ticks of observation before replanning (halved at high confidence)
const SCAN_INTERVAL_STEPS:  int = 20   # trigger a scan pause every N movement steps

# ---- Internal timers --------------------------------------------------------
var hide_timer:  int      = 0
var stuck_timer: int      = 0
var _prev_pos:   Vector2i = Vector2i(-1, -1)
var _sim_tick:   int      = 0

# ---- Stats (exported via get_stats()) ---------------------------------------
var turns_elapsed:        int        = 0
var times_seen:           int        = 0
var times_hid:            int        = 0
var route_length:         int        = 0
var fail_reason:          String     = ""
var takedowns_attempted:  int        = 0
var takedowns_succeeded:  int        = 0
var path_replans:         int        = 0
var guard_contacts_close: int        = 0   # ticks a guard was within 2 tiles
var peak_danger:          float      = 0.0
var states_visited:       Dictionary = {}  # state_name → tick count

# ---- Decision log (last 30 entries) -----------------------------------------
var decision_log: Array = []

# ---- Identity and multi-operative support -----------------------------------
# operative_id:   unique per-operative ID (0 = legacy single proxy).
# proxies_player: true  → the operative's position and state is GameWorld.player
#                          (legacy single-op; all existing guard perception works).
#                 false → the operative has its own private agent_state (ammo, hp …)
#                          and does NOT write to GameWorld.player.  Guards do not
#                          yet perceive non-proxy operatives (future work).
# agent_state:    own PlayerState when proxies_player = false.
# pending_effects: effect descriptors queued each tick for the controller to render.
#                  Each entry is a Dictionary with at least a "type" key.
var operative_id:    int         = 0
var proxies_player:  bool        = true
var agent_state:     PlayerState = null
var pending_effects: Array       = []

# ---- Resistance command structure -------------------------------------------
# res_knowledge:        shared intel map — guard sightings built from LOS each tick,
#                       merged with squad-mates on physical contact.
# res_role:             set by ResistanceCommandSystem.initialize().
# squad_id:             squad this operative belongs to (-1 = unassigned).
# commander_objective:  strategic objective type string, set by commander AI.
# squad_objective:      squad-level task type string, set by squad-leader AI.
# individual_objective: active ResistanceObjectiveContract, set by command system.
# _active_order:        last order received from the commander; expires after ORDER_EXPIRY_TICKS.
# _order_received_tick: the sim_tick when the active order arrived.
var res_knowledge:        ResistanceKnowledgeMap         = null
var res_role:             String                         = "operative"
## Weapon profile from Constants.OPERATIVE_WEAPON_PROFILES — set lazily on first shot.
var weapon_profile: Dictionary = {}
var squad_id:             int                            = -1
var commander_objective:  String                         = ""
var squad_objective:      String                         = ""
var individual_objective: ResistanceObjectiveContract    = null
var _active_order:        Dictionary                     = {}
var _order_received_tick: int                            = -999
const ORDER_EXPIRY_TICKS: int = 35

# ---- Probabilistic guard belief model ---------------------------------------
# belief_system replaces the point-estimate danger queries with probability-
# distribution-integrated expected danger.  The operative maintains a sparse
# probability distribution per guard that diffuses each tick and is sharpened
# by Bayesian updates from sight and sound observations.
# _danger_score() wraps both: uses the precomputed cache when valid, falls
# back to classic DangerMapSystem when the cache is stale or empty.
var belief_system: GuardBeliefSystem = null

# ---- Learned action parameters ----------------------------------------------
# Holds the full set of tunable behavioral parameters for this operative.
# Defaults match the previous hard-coded constants; overridden each tick when
# LearnedParamModel is loaded.  Also populated via randomize_for_exploration()
# in bulk simulation mode to generate diverse training data.
var action_params: ActionParamSet = null

# ---- Per-actor belief map ---------------------------------------------------
# Unified imperfect world model: tile-level presence channels + entity records.
# Additive alongside belief_system (which is NOT removed in Phase 1).
# Populated via _update_belief_map_from_observations() each tick.
var belief_map: ActorBeliefMap = null

# ---- Learned action model ---------------------------------------------------
# Shared across all instances — loaded once from datasets/models/action_tree.json.
# _query_action_model() returns "move"|"hide"|"evade"|"recon"|"" (unavailable).
# "" means the model isn't loaded; all existing heuristics apply unchanged.
static var _shared_action_model:  LearnedActionModel  = null
static var _shared_outcome_model: LearnedOutcomeModel = null
static var _shared_param_model:   LearnedParamModel   = null
static var _model_load_attempted: bool = false

# =============================================================================
# Lifecycle
# =============================================================================

# Returns the PlayerState this operative reads and writes.
# • proxy mode  : GameWorld.player (legacy behaviour — guards perceive this)
# • multi-op    : own private agent_state
func _state() -> PlayerState:
	return GameWorld.player if proxies_player else agent_state

func initialize(world: Array, start_pos: Vector2i = Vector2i(-1, -1)) -> void:
	danger = DangerMapSystem.new()

	# Create own PlayerState when not proxying the human player.
	if not proxies_player and agent_state == null:
		agent_state = PlayerState.new()

	# Ensure a fresh knowledge map exists (ResistanceCommandSystem may have
	# already created one before initialize() is called — don't overwrite it).
	if res_knowledge == null:
		res_knowledge = ResistanceKnowledgeMap.new()

	# Probabilistic belief system — always create fresh on initialize.
	belief_system = GuardBeliefSystem.new()

	# Per-actor unified belief map — sized to the current world grid.
	# world is Array[Array[Tile]]: outer index = y (height), inner = x (width).
	belief_map = ActorBeliefMap.new()
	var bm_h: int = world.size() if not world.is_empty() else Constants.GRID_H
	var bm_w: int = (world[0] as Array).size() if not world.is_empty() else Constants.GRID_W
	belief_map.initialize(bm_w, bm_h, operative_id, "resistance")

	# Per-operative parameter set — always starts from defaults.
	action_params = ActionParamSet.new()

	# Learned models — loaded once, shared across all operative instances.
	if not _model_load_attempted:
		_model_load_attempted = true
		var m := LearnedActionModel.new()
		if m.load_model():
			_shared_action_model = m
			print("[AI] Loaded action_tree.json — ML movement decisions active")
		else:
			print("[AI] No action_tree.json found — using hand-crafted heuristics")
		var om := LearnedOutcomeModel.new()
		if om.load_model():
			_shared_outcome_model = om
			print("[AI] Loaded outcome_tree.json — ML failure detection active")
		var pm := LearnedParamModel.new()
		if pm.load_model():
			_shared_param_model = pm
			print("[AI] Loaded param_trees.json — ML behavioral parameters active")

	# Starting position: explicit override > proxy player pos > default.
	if start_pos != Vector2i(-1, -1):
		pos = start_pos
	elif proxies_player:
		pos = Vector2i(GameWorld.player.x, GameWorld.player.y)
	else:
		pos = Vector2i(2, 2)   # sensible default; caller should provide start_pos

	# Sync the backing state so _step_to() and noise behave correctly from tick 0.
	_state().x = pos.x
	_state().y = pos.y

	_sim_tick        = GameWorld.sim_tick
	_prev_pos        = pos
	# Always start with a scan — never plan before gathering any intel.
	# The first scan runs 2× RECON_DURATION ticks to observe the starting area fully.
	state        = STATE_RECON
	_recon_ticks = 0
	confidence   = 0.15
	# Personality: risk tolerance in [0.55 .. 1.45].
	# Affects danger threshold, max hide duration, and path jitter.
	personality_risk = randf_range(0.55, 1.45)
	max_hide_ticks   = roundi(lerpf(28.0, 12.0, clampf(personality_risk - 0.55, 0.0, 0.9) / 0.9))
	_resolve_targets(world)
	_observe_environment(world)
	_log("Operative initialized  obj:%s  ext:%s  mission:%s  conf:%.2f" % [
		str(objective_pos), str(extraction_pos), GameWorld.mission_type, confidence])

func _resolve_targets(world: Array) -> void:
	# Objective anchor: center of the building (may be impassable — do NOT path here).
	objective_world_tile = GameWorld.objective_world_tile

	# Navigation target: the published access tile (passable entrance outside the building).
	# Fall back to a BFS search for the nearest passable tile if it is unset or
	# happens to be blocked (e.g., future building shapes with different layouts).
	var access := GameWorld.objective_access_tile
	if access == Vector2i(-1, -1) or not _tile_passable(access.x, access.y, world):
		access = _find_passable_near(objective_world_tile, world)
	objective_pos = access

	# Extraction: find the closest tile with base_level >= 1.
	var best_dist: float = 999999.0
	for ty in range(world.size()):
		var row := world[ty] as Array
		for tx in range(row.size()):
			var tile := row[tx] as Tile
			if tile.base_level >= 1:
				var d := float(abs(tx - pos.x) + abs(ty - pos.y))
				if d < best_dist:
					best_dist      = d
					extraction_pos = Vector2i(tx, ty)

# =============================================================================
# Main tick — called once per sim tick by ResistanceMissionAIController
# =============================================================================

func tick(world: Array) -> void:
	# In realtime mode the physics body drives position via grid_moved signal;
	# pull that back into our logical position before running the state machine.
	if realtime_mode:
		pos = Vector2i(_state().x, _state().y)
	_sim_tick   = GameWorld.sim_tick
	turns_elapsed += 1

	# Refresh behavioral parameters from the learned model every 5 ticks.
	# Syncs action_params values back to the class-level vars so all existing
	# callers of danger_tolerance / max_hide_ticks etc. see updated values
	# without needing to be changed.
	if _shared_param_model != null and _shared_param_model.is_loaded() \
			and turns_elapsed % 5 == 0:
		var features := _shared_action_model.build_features(self, []) \
			if _shared_action_model != null else {}
		action_params = _shared_param_model.predict(features)
		_apply_action_params()

	# In tick-based mode, advance combat cooldowns once per tick (≈1 s per tick).
	# Realtime mode: Main._process / controller calls update_cooldowns(delta) on
	# GameWorld.player each frame, so we only need to handle the tick-based case.
	if not realtime_mode:
		if proxies_player:
			GameWorld.player.update_cooldowns(1.0)
		elif agent_state != null:
			agent_state.update_cooldowns(1.0)

	# Clear per-tick effect queue so the controller renders only this tick's effects.
	pending_effects.clear()

	# Check game-level win/loss (set by GameWorld.advance_tick).
	if GameWorld.mission_state == "escaped":
		state      = STATE_SUCCESS
		fail_reason = ""
		_sync_player_pos()
		return
	if not _state().is_alive():
		state      = STATE_FAILED
		fail_reason = "eliminated"
		return

	# Hard timeout guard.
	if turns_elapsed > 280:
		state      = STATE_FAILED
		fail_reason = "timeout"
		return

	# Track which state we're spending ticks in.
	states_visited[state] = states_visited.get(state, 0) + 1

	# Emergency heal: use medicine whenever HP is critically low, regardless of state.
	# Previously heal() only fired inside _do_hide_or_wait, so time-pressured operatives
	# were walking around at 3-7% HP until dying.  25% is the proactive threshold;
	# the hide handler keeps its 50% threshold for less urgent top-ups.
	var _st_hp := _state()
	if float(_st_hp.hp) < float(_st_hp.max_hp) * 0.25:
		action_heal()

	# Diffuse belief distributions before any observations this tick.
	if belief_system != null:
		belief_system.tick_diffuse(world, _sim_tick)

	# Update observable guard knowledge for this tick (sight + sound).
	_observe_environment(world)
	observe_guards_into_knowledge(world)   # feed LOS data into the shared intel map
	_update_guard_memory()
	_tally_detection(world)

	# Apply negative evidence: visible tiles with no guard reduce guard prob there.
	if belief_system != null:
		belief_system.apply_los_exclusions(pos, world)

	# Update unified belief map from this tick's observations.
	_update_belief_map_from_observations(world)

	_update_confidence()

	# Commander orders have priority over autonomous behaviour; role defaults
	# apply when no order is active.  Both run before the survival instinct so
	# the instinct can still override ordered movement if a hunter has LOS.
	_apply_active_order(world)
	if _active_order.is_empty():
		_apply_role_defaults(world)

	# Survival instinct: if a hunting or sweeping guard has direct LOS to us right now,
	# drop everything and evade — freeze / hide-in-place makes things worse because the
	# guard already sees us and will close in.  Applies from any non-terminal state
	# including hide (crouching doesn't help if they have a clear sightline).
	#
	# Exception: do NOT evade when already standing on the extraction tile.
	# If the instinct fires at extraction it moves the operative away so
	# _sync_player_pos() writes the wrong position and the win never triggers —
	# causing a 100-200 tick loop of returning to the tile and being driven off again.
	if state not in [STATE_EVADE, STATE_SUCCESS, STATE_FAILED]:
		if _is_being_actively_hunted(world) and not _is_at_extraction():
			_log("!! CONTACT — dropping to evasion")
			_evade_clear_ticks = 0
			path       = []
			_path_step = 0
			state      = STATE_EVADE

	# Assassination: keep objective_pos tracking the commander's current position
	# so _do_plan_to_objective() always plans toward the actual target, not the building.
	if GameWorld.mission_type == "assassination" and not objective_complete:
		for p_obj in GameWorld.patrols:
			var p := p_obj as PatrolAgent
			if p.id == GameWorld.commander_id and p.is_alive():
				objective_pos = Vector2i(p.x, p.y)
				break

	# Run the state machine.
	match state:
		STATE_PLAN_OBJ:    _do_plan_to_objective(world)
		STATE_MOVE_OBJ:    _do_move_to_objective(world)
		STATE_HIDE:        _do_hide_or_wait(world)
		STATE_REROUTE:     _do_reroute(world)
		STATE_DO_OBJ:      _do_complete_objective()
		STATE_PLAN_EXT:    _do_plan_to_extract(world)
		STATE_MOVE_EXT:    _do_move_to_extract(world)
		STATE_EVADE:       _do_evade(world)
		STATE_RECON:       _do_recon(world)
		STATE_SCOUT:       _do_scout(world)
		STATE_FOLLOW_ORDER: _do_follow_order(world)

	# Sync position back to the backing state (GameWorld.player in proxy mode,
	# agent_state in multi-op mode) so the rest of the game sees the right tile.
	_sync_player_pos()

# =============================================================================
# State handlers
# =============================================================================

func _do_plan_to_objective(world: Array) -> void:
	if objective_pos == Vector2i(-1, -1):
		_fail("no_objective")
		return
	if _is_at_objective():
		_path_fail_count = 0
		state = STATE_DO_OBJ
		return
	path_replans += 1
	# Danger weight scales inversely with confidence.
	# Low confidence (little intel) → high weight → path hugs cover, avoids open ground.
	# High confidence (guards located) → lower weight → more direct, efficient route.
	# Assassination uses a lower base since closing on a moving target demands flexibility.
	var d_weight: float
	if GameWorld.mission_type == "assassination":
		d_weight = lerpf(3.0, 0.8, confidence)
	else:
		d_weight = lerpf(5.0, 1.5, confidence)
	# Adaptive jitter: after repeated replans the same low-danger route keeps leading into
	# the same guarded area.  Progressively increasing jitter finds different approach angles.
	# Low early on (doesn't disrupt a good first plan); caps at 1.2 after ~10 replans.
	var plan_jitter := clampf(float(path_replans) * 0.12 - 0.2, 0.0, 1.2)
	_log("Planning to obj — conf:%.2f  d_weight:%.1f  jitter:%.2f" % [
		confidence, d_weight, plan_jitter])
	if belief_system != null:
		belief_system.precompute_danger_grid(world)
	path       = _astar(pos, objective_pos, world, d_weight, plan_jitter)
	_path_step  = 0
	if path.is_empty():
		_path_fail_count += 1
		_log("No path to objective (%d/%d) — waiting" % [_path_fail_count, MAX_PATH_FAILS])
		if _path_fail_count >= MAX_PATH_FAILS:
			_fail("no_path_to_objective")
			return
		hide_timer = 0
		state = STATE_HIDE   # wait a few ticks then re-enter planning
		return
	_path_fail_count = 0
	_log("Route to objective: %d steps" % path.size())
	state = STATE_MOVE_OBJ

func _do_move_to_objective(world: Array) -> void:
	if _is_at_objective():
		state = STATE_DO_OBJ
		return
	if path.is_empty() or _path_step >= path.size():
		state = STATE_PLAN_OBJ
		return

	# Cautious pause: low confidence + exposed terrain → hesitate before moving.
	# In tick-based mode this skips the step entirely; in realtime the controller
	# reads is_move_paused() to zero out the wish direction.
	if _move_pause > 0:
		_move_pause -= 1
		return

	# Danger check at current position.
	var cur_d := _danger_score(pos.x, pos.y, world)
	peak_danger = maxf(peak_danger, cur_d)

	# Takedown only when danger is extreme — last resort, not opportunistic spam.
	if cur_d > danger_tolerance * personality_risk * 1.8:
		if _try_takedown_adjacent(world):
			return

	# Query the learned model for a movement recommendation.
	# The model was trained on successful-run trajectories; its confidence
	# gates how much it overrides the hand-crafted heuristics below.
	var ml := _query_action_model(world)
	var ml_action: String = ml.get("action", "")
	var ml_prob:   float  = float(ml.get("prob",   0.0))

	# Late-game approach pressure: past turn 160 with the objective still incomplete,
	# the cost of an evade detour (5-15 ticks) outweighs the benefit — only the
	# survival instinct block above should trigger evasion that late.
	# Also compute objective-phase time pressure for the hide threshold (mirrors
	# the exfil_pressure logic in _do_move_to_extract).
	var obj_pressure: float = 0.0
	if not objective_complete:
		var _ohp_st   := _state()
		var _ohp_frac := float(_ohp_st.hp) / float(maxi(_ohp_st.max_hp, 1))
		obj_pressure = clampf(float(turns_elapsed - 160) / 80.0, 0.0, 1.0) \
			* clampf((_ohp_frac - 0.25) / 0.25, 0.0, 1.0)

	# High-confidence "evade" from the model: escape before the survival instinct fires.
	# Suppressed late-game (turn 160+) — evade detours when nearly out of time do more
	# harm than good; the survival instinct handles actual LOS contact regardless.
	if ml_action == "evade" and ml_prob >= 0.75 and obj_pressure < 0.3:
		_log("ML evade (p=%.2f, d=%.2f) — pre-emptive evasion" % [ml_prob, cur_d])
		_evade_clear_ticks = 0
		path       = []
		_path_step = 0
		state      = STATE_EVADE
		return

	# Model says "move" with high confidence → raise hide threshold significantly.
	# Winners push through moderate danger; don't crouch when the path is clear.
	var effective_tol := danger_tolerance * personality_risk
	if ml_action == "move" and ml_prob >= 0.80:
		effective_tol *= 2.2   # ~9.2 at default settings — matches what the model learned
	elif ml_action == "hide" and ml_prob >= 0.70:
		effective_tol *= 0.6   # model is confident we should be hiding right now

	# Outcome model: when failure probability is very high and we are not yet
	# time-pressured, nudge the hide threshold down slightly so the operative
	# becomes more cautious.  Kept conservative (×0.75 cap, ≥0.80 threshold,
	# suppressed late-game) because the outcome tree has modest accuracy.
	if obj_pressure < 0.25:
		var fail_prob := _query_outcome_failure_prob(world)
		if fail_prob >= 0.80:
			var outcome_mult := lerpf(1.0, 0.75, clampf((fail_prob - 0.80) / 0.20, 0.0, 1.0))
			effective_tol *= outcome_mult
			_log("Outcome model: fail_prob=%.2f → tol ×%.2f" % [fail_prob, outcome_mult])

	# Apply approach-phase time pressure (same pattern as exfil_pressure).
	effective_tol *= lerpf(1.0, 2.5, obj_pressure)

	if _should_hide_tol(cur_d, effective_tol):
		times_hid  += 1
		hide_timer  = 0
		_log("Hiding — danger %.2f  ml:%s(p=%.2f)  eff_tol:%.2f" % [
			cur_d, ml_action if ml_action != "" else "heuristic", ml_prob, effective_tol])
		state = STATE_HIDE
		return

	# Danger check at next path tile.
	var next_tile := path[_path_step] as Vector2i
	# Commit: skip the next-tile danger gate for N ticks after a reroute so we
	# don't immediately oscillate back into reroute with a 2-3 step path.
	if _reroute_commit > 0:
		_reroute_commit -= 1
	else:
		var next_d := _danger_score(next_tile.x, next_tile.y, world)
		if next_d > danger_path_limit * personality_risk:
			_log("Next-tile danger %.2f — rerouting" % next_d)
			state = STATE_REROUTE
			return

	# Stuck check.
	if pos == _prev_pos:
		stuck_timer += 1
		if stuck_timer >= max_stuck_ticks:
			stuck_timer = 0
			_log("Stuck %d ticks — rerouting" % max_stuck_ticks)
			state = STATE_REROUTE
			return
	else:
		stuck_timer = 0

	_prev_pos = pos
	if not realtime_mode:
		# Tick-based mode: teleport one tile and emit noise directly.
		_step_to(next_tile, world)
		_path_step += 1
		# When low-confidence, pause briefly before entering exposed ground.
		# This simulates checking sightlines before crossing an open area.
		if confidence < 0.55 and _path_step < path.size():
			var ahead := path[_path_step] as Vector2i
			if _tile_exposure(ahead.x, ahead.y, world) > 0.60:
				_move_pause = randi_range(1, 1 + roundi(lerpf(2.0, 0.0, confidence / 0.55)))
	# Realtime mode: get_wish_dir_3d() drives the body each frame; _path_step
	# advances automatically when the body reaches each waypoint.

	# Periodic scan: pause every SCAN_INTERVAL_STEPS tiles to update guard intel
	# and replan with fresh positions before committing to the next route segment.
	# Suppressed in two cases:
	#   • very late-game (turn 200+) — time pressure outweighs intel value
	#   • assassination approach — the commander moves every tick, so a 4-8 tick pause
	#     lets the target drift further; scan intel is immediately stale anyway.
	_steps_since_scan += 1
	if _steps_since_scan >= SCAN_INTERVAL_STEPS and not known_guards.is_empty():
		var suppress_scan: bool = turns_elapsed >= 200 \
			or (GameWorld.mission_type == "assassination" and not objective_complete)
		if not suppress_scan:
			_recon_ticks = 0
			_log("Pause to scan after %d steps (%d guards known)" % [
				SCAN_INTERVAL_STEPS, known_guards.size()])
			state = STATE_RECON
		else:
			_steps_since_scan = 0   # reset silently — keep pushing

func _do_hide_or_wait(world: Array) -> void:
	hide_timer += 1
	_state().is_crouching = true

	# Emergency takedown — guard walked up while we were hiding; try to neutralise.
	_try_takedown_adjacent(world, true)

	# Heal if health is below 50% and medicine is available.
	var st := _state()
	if float(st.hp) < float(st.max_hp) * 0.50:
		action_heal()

	# Try to shift to a safer adjacent tile while crouching.
	var safer := _safest_adjacent(pos.x, pos.y, world)
	if safer != pos:
		_step_to(safer, world)

	# Check if threat has cleared.
	var cur_d := _danger_score(pos.x, pos.y, world)
	peak_danger = maxf(peak_danger, cur_d)
	if cur_d < danger_tolerance * 0.55:
		_log("Danger cleared (%.2f) — resuming" % cur_d)
		_state().is_crouching = false
		state = STATE_PLAN_EXT if objective_complete else STATE_PLAN_OBJ
		return

	# Shorten the hide budget when extraction is time-critical.
	# Ramps from full max_hide_ticks at turn 80 down to 4 ticks by turn 200.
	# Starts at turn 80 to match the exfil_pressure ramp — assassination runs that
	# complete the objective at turn 43–83 need short hides immediately, not at 160.
	var effective_max_hide := max_hide_ticks
	if objective_complete and turns_elapsed > 80:
		var urgency: float = clampf(float(turns_elapsed - 80) / 120.0, 0.0, 1.0)
		effective_max_hide = maxi(4, roundi(lerpf(float(max_hide_ticks), 4.0, urgency)))

	if hide_timer >= effective_max_hide:
		_log("Hide timeout (%d/%d ticks%s) — rerouting" % [
			hide_timer, effective_max_hide,
			"  [time-pressured]" if objective_complete and turns_elapsed > 160 else ""])
		_state().is_crouching = false
		hide_timer = 0
		state = STATE_REROUTE

func _do_reroute(world: Array) -> void:
	var target := extraction_pos if objective_complete else objective_pos
	# Try several danger weights in sequence; jitter breaks tie-breaking in A* so
	# each attempt is likely to find a different path than the previous route.
	# The jitter value adds a small random perturbation to each node's g-cost.
	if belief_system != null:
		belief_system.precompute_danger_grid(world)
	var attempts := [[4.0, 0.6], [6.0, 1.0], [3.0, 0.3], [8.0, 1.5]]
	for attempt in attempts:
		path       = _astar(pos, target, world, float(attempt[0]), float(attempt[1]))
		_path_step  = 0
		if not path.is_empty():
			path_replans    += 1
			_reroute_commit  = REROUTE_COMMIT_TICKS
			_log("Alternate route (%d steps, w=%.0f) — commit %d ticks" % [
				path.size(), float(attempt[0]), REROUTE_COMMIT_TICKS])
			state = STATE_MOVE_EXT if objective_complete else STATE_MOVE_OBJ
			return
	# No alternate path — throw a distraction rock if available, then hide.
	var distract := _pick_distraction_tile(world)
	if distract != Vector2i(-1, -1):
		action_throw_rock(distract.x, distract.y, world)
		_log("No alt path — rock thrown to (%d,%d) for distraction" % [distract.x, distract.y])
	else:
		_log("No alternate path found — hiding")
	hide_timer = 0
	state = STATE_HIDE

func _do_complete_objective() -> void:
	match GameWorld.mission_type:
		"intel", "rescue":
			if not _state().has_intel:
				_state().has_intel      = true
				GameWorld.mission_state = "has_intel"
				GameWorld.log_event("[AI] Operative %d secured the intel." % operative_id)
				_log("Intel secured")
			objective_complete = true
			state = STATE_PLAN_EXT

		"sabotage":
			if not GameWorld.bomb_planted:
				GameWorld.bomb_planted  = true
				GameWorld.bomb_timer    = 8
				GameWorld.mission_state = "has_intel"
				GameWorld.log_event("[AI] Operative %d planted the bomb." % operative_id)
				_log("Bomb planted — %d ticks to detonation" % GameWorld.bomb_timer)
			objective_complete = true
			state = STATE_PLAN_EXT

		"assassination":
			_try_assassination()

		"overtake":
			# Capture the command center.
			if not _state().has_intel:
				_state().has_intel      = true
				GameWorld.mission_state = "has_intel"
				if GameWorld.mission_manager != null:
					GameWorld.mission_manager.complete_building_objective(
						MissionObjective.TYPE_CAPTURE_COMMAND, pos, _sim_tick)
				if GameWorld.readiness != null:
					GameWorld.readiness.add(
						EnemyReadinessSystem.GAIN_COMMAND_CENTER_ATTACKED,
						"command_center_captured", _sim_tick)
				GameWorld.log_event("[AI] Operative %d captured command center!" % operative_id)
				_log("Command center captured")
			objective_complete = true
			state = STATE_PLAN_EXT

		_:
			# Unknown mission type — treat objective as done.
			objective_complete = true
			state = STATE_PLAN_EXT
			_log("Unknown mission type — marking objective complete")

func _try_assassination() -> void:
	# Find the commander guard.
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if p.id == GameWorld.commander_id and p.is_alive():
			var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
			if dist <= GameWorld.objective_interaction_radius:
				# Actually eliminate the commander — mirrors the takedown code so that
				# GameWorld.record_kill() sets commander_eliminated = true.
				# Without this, advance_tick()'s assassination win check never fires,
				# causing the operative to loop at extraction indefinitely (152-tick loop).
				p.hp = 0
				GameWorld.record_kill(p)
				GameWorld.patrols.erase(p)
				# Purge from local guard memory and belief system.
				for i in range(known_guards.size() - 1, -1, -1):
					if int((known_guards[i] as Dictionary)["id"]) == p.id:
						known_guards.remove_at(i)
						break
				if belief_system != null:
					belief_system.mark_guard_dead(p.id)
				objective_complete = true
				_log("Commander eliminated (id=%d, dist=%d)" % [p.id, dist])
				GameWorld.log_event("[AI] Commander eliminated — extracting.")
				state = STATE_PLAN_EXT
			else:
				# objective_pos is tracked toward commander each tick in tick().
				# Just trigger a fresh plan — _do_plan_to_objective() handles the rest.
				_log("Commander not in range (dist=%d) — replanning" % dist)
				state = STATE_PLAN_OBJ
			return

	# Commander no longer in patrol list — already eliminated.
	if GameWorld.commander_eliminated:
		objective_complete = true
		state = STATE_PLAN_EXT
		_log("Commander already eliminated")

func _do_plan_to_extract(world: Array) -> void:
	if extraction_pos == Vector2i(-1, -1):
		_fail("no_extraction_zone")
		return
	if _is_at_extraction():
		state = STATE_MOVE_EXT
		return
	path_replans += 1
	# Lighter confidence gating on extraction — objective done, urgency matters more.
	var d_weight_ext := lerpf(3.0, 1.5, confidence)
	if belief_system != null:
		belief_system.precompute_danger_grid(world)
	path       = _astar(pos, extraction_pos, world, d_weight_ext)
	_path_step  = 0
	if path.is_empty():
		_path_fail_count += 1
		_log("No path to extraction (%d/%d) — waiting" % [_path_fail_count, MAX_PATH_FAILS])
		if _path_fail_count >= MAX_PATH_FAILS:
			_fail("no_path_to_extraction")
			return
		hide_timer = 0
		state = STATE_HIDE
		return
	_path_fail_count = 0
	_log("Route to extraction: %d steps" % path.size())
	state = STATE_MOVE_EXT

func _do_move_to_extract(world: Array) -> void:
	if _is_at_extraction():
		# Belt-and-suspenders: if the player's actual tile is a base tile AND the
		# mission conditions are satisfied, set STATE_SUCCESS directly rather than
		# relying on advance_tick() seeing the right position on the next cycle.
		# This eliminates the 1-tick window where _sync_player_pos() could be
		# interrupted before advance_tick() fires.
		var at_base: bool = false
		var _w := GameWorld.world
		if not _w.is_empty() and pos.y >= 0 and pos.y < _w.size():
			var _row := _w[pos.y] as Array
			if pos.x >= 0 and pos.x < _row.size():
				at_base = (_row[pos.x] as Tile).base_level >= 1
		if at_base and objective_complete:
			_log("At extraction base tile — mission complete")
			state = STATE_SUCCESS
		return   # GameWorld also detects win via advance_tick on next cycle

	if path.is_empty() or _path_step >= path.size():
		state = STATE_PLAN_EXT
		return

	if _move_pause > 0:
		_move_pause -= 1
		return

	var cur_d := _danger_score(pos.x, pos.y, world)
	peak_danger = maxf(peak_danger, cur_d)

	if cur_d > danger_tolerance * personality_risk * 1.8:
		if _try_takedown_adjacent(world):
			return

	var ml_ex := _query_action_model(world)
	var ml_ex_action: String = ml_ex.get("action", "")
	var ml_ex_prob:   float  = float(ml_ex.get("prob",   0.0))

	if ml_ex_action == "evade" and ml_ex_prob >= 0.75:
		_log("ML evade (exfil, p=%.2f) — pre-emptive evasion" % ml_ex_prob)
		_evade_clear_ticks = 0
		path       = []
		_path_step = 0
		state      = STATE_EVADE
		return

	# Time pressure on extraction: ramps from ×1.0 at turn 80 to ×3.0 at turn 200.
	# Starts earlier (turn 80 vs the old turn 140) so that operatives who complete the
	# objective early — especially assassination runs where the commander dies at turn
	# 43–83 — feel urgency immediately rather than spending 60 relaxed ticks first.
	# Gated by HP: a critically low-HP operative must still be allowed to hide and heal —
	# rushing at 5% HP caused most of the new eliminations in iter 3.
	var _hp_st   := _state()
	var _hp_frac := float(_hp_st.hp) / float(maxi(_hp_st.max_hp, 1))
	var exfil_pressure: float = clampf(float(turns_elapsed - 80) / 120.0, 0.0, 1.0) \
		* clampf((_hp_frac - 0.25) / 0.25, 0.0, 1.0)  # fades to 0 below 25% HP

	var eff_tol_ex := danger_tolerance * personality_risk
	if ml_ex_action == "move" and ml_ex_prob >= 0.80:
		eff_tol_ex *= 2.2
	elif ml_ex_action == "hide" and ml_ex_prob >= 0.70:
		eff_tol_ex *= 0.6
	# Late-game urgency overrides the model: keep raising the threshold toward exit.
	eff_tol_ex *= lerpf(1.0, 3.0, exfil_pressure)

	if _should_hide_tol(cur_d, eff_tol_ex):
		times_hid  += 1
		hide_timer  = 0
		_log("Hiding (exfil) — danger %.2f  ml:%s(p=%.2f)  pressure:%.2f" % [
			cur_d, ml_ex_action if ml_ex_action != "" else "heuristic", ml_ex_prob, exfil_pressure])
		state = STATE_HIDE
		return

	var next_tile := path[_path_step] as Vector2i
	if _reroute_commit > 0:
		_reroute_commit -= 1
	else:
		var next_d := _danger_score(next_tile.x, next_tile.y, world)
		# Raise path-danger limit under time pressure — rerouting into a hide cycle
		# is worse than accepting a hot tile when turns are running out.
		var path_lim_ex: float = danger_path_limit * personality_risk \
			* lerpf(1.0, 2.0, exfil_pressure)
		if next_d > path_lim_ex:
			state = STATE_REROUTE
			return

	if pos == _prev_pos:
		stuck_timer += 1
		if stuck_timer >= max_stuck_ticks:
			stuck_timer = 0
			state = STATE_REROUTE
			return
	else:
		stuck_timer = 0

	_prev_pos = pos
	if not realtime_mode:
		_step_to(next_tile, world)
		_path_step += 1
		if confidence < 0.55 and _path_step < path.size():
			var ahead := path[_path_step] as Vector2i
			if _tile_exposure(ahead.x, ahead.y, world) > 0.60:
				_move_pause = randi_range(1, 1 + roundi(lerpf(2.0, 0.0, confidence / 0.55)))

	_steps_since_scan += 1
	# Suppress mid-route scan pauses on extraction when time is running low.
	# At turn 180+ the intel value of a 4–8 tick stop is not worth the delay.
	if _steps_since_scan >= SCAN_INTERVAL_STEPS and not known_guards.is_empty():
		if turns_elapsed < 180:
			_recon_ticks = 0
			_log("Pause to scan (exfil) after %d steps (%d guards known)" % [
				SCAN_INTERVAL_STEPS, known_guards.size()])
			state = STATE_RECON
		else:
			_steps_since_scan = 0   # reset counter silently — keep moving

func _do_evade(world: Array) -> void:
	# Last-ditch takedown if a guard is adjacent.
	_try_takedown_adjacent(world, true)

	# BFS to the tile (up to 5 steps) that best breaks LOS with all hunting guards.
	# We use a very low danger weight in A* so we actually move — any path is better
	# than standing still while being shot at.
	var escape_target := _find_evade_target(world, 5)
	if escape_target != pos:
		if realtime_mode:
			# Recompute path every tick so the body always heads the right direction.
			path       = _astar(pos, escape_target, world, 0.05)
			_path_step = 0
		else:
			var step_path := _astar(pos, escape_target, world, 0.05)
			if not step_path.is_empty():
				_step_to(step_path[0] as Vector2i, world)

	# Count ticks without any hunter having LOS to us.
	if _is_being_actively_hunted(world):
		_evade_clear_ticks = 0
	else:
		_evade_clear_ticks += 1
		if _evade_clear_ticks >= EVADE_CLEAR_TICKS:
			_evade_clear_ticks = 0
			if realtime_mode:
				path       = []
				_path_step = 0
			# Scan only when genuinely needed — skip it when:
			#   • objective already complete (extraction is time-critical, every tick counts)
			#   • late game (turn 180+) — standing still to scan is a timeout risk
			#   • confidence is sufficient and we already have guard positions
			var needs_recon: bool = not objective_complete \
				and turns_elapsed <= 180 \
				and (confidence < 0.65 or known_guards.is_empty())
			if needs_recon:
				_recon_ticks = 0
				_log("Contact broken — conf:%.2f low, scanning before replan" % confidence)
				state = STATE_RECON
			else:
				var reason: String = "obj complete" if objective_complete \
					else ("late-game t=%d" % turns_elapsed if turns_elapsed > 180 \
					else "conf %.2f sufficient" % confidence)
				_log("Contact broken — %s, replanning directly" % reason)
				state = STATE_PLAN_EXT if objective_complete else STATE_PLAN_OBJ

func _do_recon(_world: Array) -> void:
	# Stand still and observe — perception runs automatically each tick via tick() so
	# known_guards fills in with fresh guard positions.  In real-time mode the controller
	# zeroes ai_wish_dir so the physics body stays put.
	#
	# First scan (before any movement) is 2× RECON_DURATION — the operative thoroughly
	# observes the starting area before committing to any plan at all.
	_recon_ticks += 1
	# First scan: 2× duration — build the initial picture before any movement.
	# Mid-run at high confidence: 2 ticks only — just refresh positions, don't linger.
	# Otherwise: full RECON_DURATION.
	var scan_duration: int
	if _recon_scans_done == 0:
		scan_duration = RECON_DURATION * 2
	elif confidence >= 0.75:
		scan_duration = 2
	else:
		scan_duration = RECON_DURATION
	if _recon_ticks == 1:
		_log("Scan #%d started (dur:%d) — conf:%.2f  %d guards known" % [
			_recon_scans_done + 1, scan_duration, confidence, known_guards.size()])
	if _recon_ticks >= scan_duration:
		_recon_ticks      = 0
		_steps_since_scan = 0
		_recon_scans_done += 1
		# Boost confidence: completing a deliberate scan validates our situational picture.
		confidence = minf(CONF_MAX, confidence + CONF_SCAN_BONUS)

		if objective_complete:
			_log("Scan #%d complete — conf:%.2f — extracting" % [_recon_scans_done, confidence])
			state = STATE_PLAN_EXT
		elif confidence >= CONF_ACT_THRESHOLD:
			# Enough information to commit — plan toward the objective.
			_log("Scan #%d complete — conf:%.2f >= %.2f threshold — committing to objective" % [
				_recon_scans_done, confidence, CONF_ACT_THRESHOLD])
			state = STATE_PLAN_OBJ
		else:
			# Still below confidence threshold: scout toward the objective direction
			# while blending in, then scan again when in a better position.
			_log("Scan #%d complete — conf:%.2f below threshold — scouting toward objective" % [
				_recon_scans_done, confidence, CONF_ACT_THRESHOLD])
			state = STATE_SCOUT

# =============================================================================
# Scout — move toward the objective while blending in, below confidence threshold
# =============================================================================
# Placeholder for 3b: the operative doesn't yet know enough to commit to an
# objective action, so it moves cautiously toward the objective area, stays in
# cover, and scans periodically. When confidence crosses CONF_ACT_THRESHOLD
# it transitions to STATE_PLAN_OBJ; if danger rises it hides. The blend-in
# behaviour (is_suspect=false, no overt acts) means guards treat it as a
# civilian during this phase. Gaining information IS the operation right now.
func _do_scout(world: Array) -> void:
	# Already confident enough — commit.
	if confidence >= CONF_ACT_THRESHOLD:
		_log("Scout: conf %.2f reached threshold — committing to objective" % confidence)
		state = STATE_PLAN_OBJ
		return

	# If danger is high, hide first.
	var cur_d := _danger_score(pos.x, pos.y, world)
	if _should_hide(cur_d):
		times_hid += 1
		hide_timer = 0
		state = STATE_HIDE
		return

	# Periodically pause to scan (same cadence as mid-mission scans).
	_steps_since_scan += 1
	if _steps_since_scan >= SCAN_INTERVAL_STEPS:
		_recon_ticks = 0
		state = STATE_RECON
		return

	# Move toward the objective area along a safe, cover-hugging path.
	# Use a high danger weight so the route avoids guards (still blending in,
	# not yet committing to a dangerous approach).
	if objective_pos == Vector2i(-1, -1):
		return
	if path.is_empty() or _path_step >= path.size():
		path = _astar(pos, objective_pos, world, 4.0, 0.0)
		_path_step = 0
		if path.is_empty():
			# No safe route yet — stand still and scan.
			_recon_ticks = 0
			state = STATE_RECON
			return

	# Cautious step: pause before open ground when confidence is low.
	if _move_pause > 0:
		_move_pause -= 1
		return
	if _path_step < path.size():
		var next_tile := path[_path_step] as Vector2i
		var next_d    := _danger_score(next_tile.x, next_tile.y, world)
		if next_d > danger_path_limit * personality_risk:
			# Too hot — re-route or scan from here.
			path = []
			_steps_since_scan = SCAN_INTERVAL_STEPS   # force a scan next tick
			return
		if not realtime_mode:
			_step_to(next_tile, world)
			_path_step += 1
			if confidence < 0.30 and _path_step < path.size():
				var ahead := path[_path_step] as Vector2i
				if _tile_exposure(ahead.x, ahead.y, world) > 0.60:
					_move_pause = randi_range(1, 3)


# =============================================================================
# Guard perception — mirrors the enemy belief system
# =============================================================================

func _observe_environment(world: Array) -> void:
	_observe_by_sight(world)
	_observe_by_sound(world)

# Direct visual contact — same LOS rules as the player has against guards.
func _observe_by_sight(world: Array) -> void:
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
		if dist > OPERATIVE_VISION_RADIUS:
			continue
		if not LosSystem.has_los(pos.x, pos.y, p.x, p.y, world):
			continue
		# Confidence scales with distance; crouching guards are harder to read.
		var dist_frac := clampf(float(dist) / float(OPERATIVE_VISION_RADIUS), 0.0, 1.0)
		var conf      := lerpf(1.0, 0.65, dist_frac)
		_remember_guard(p, conf, "sight", 0, 0)
		# Feed probabilistic belief system — sight gives precise position.
		if belief_system != null:
			belief_system.update_from_sight(p.id, p.x, p.y, _sim_tick, conf, p.alert_state)

# Sound-based detection — hunting guards shout; moving guards make footsteps.
# Uses the same wall-attenuation function as NoiseSystem so cover matters.
func _observe_by_sound(world: Array) -> void:
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)

		# Hunting/sweeping guards are shouting — audible without LOS.
		# Model as noise level 5 ("loud"), same step-size as NoiseSystem for level 5-7.
		if p.alert_state in ["hunting", "sweeping", "curious"] and dist <= HEAR_ALERT_RADIUS:
			var base_level := 5 if p.alert_state == "hunting" else \
							  4 if p.alert_state == "sweeping" else 3
			var wall_red   := LosSystem.wall_noise_reduction(p.x, p.y, pos.x, pos.y, world)
			var effective  := maxi(0, base_level - dist / 3 - wall_red)
			if effective > 0:
				# Positional jitter: louder/closer = better fix on location.
				var jitter := clampi(dist / 3 - effective + 1, 0, 3)
				_remember_guard(p, SOUND_CONF_ALERT, "alert_shout", jitter, jitter)
				# Feed belief system — sound gives approximate position.
				if belief_system != null:
					belief_system.update_from_sound(p.id, p.x, p.y, _sim_tick,
						SOUND_CONF_ALERT, p.alert_state, jitter, world)

		# Moving guards make quiet footstep noise (level 2, step 2 per tile).
		# Only audible at very close range, and walls block it entirely.
		elif p.is_moving and dist <= HEAR_FOOTSTEP_RADIUS:
			var wall_red  := LosSystem.wall_noise_reduction(p.x, p.y, pos.x, pos.y, world)
			var effective := maxi(0, 2 - dist / 2 - wall_red)
			if effective > 0:
				_remember_guard(p, SOUND_CONF_FOOTSTEP, "footstep", 1, 1)
				# Feed belief system — footstep = 1-tile jitter around true position.
				if belief_system != null:
					belief_system.update_from_sound(p.id, p.x, p.y, _sim_tick,
						SOUND_CONF_FOOTSTEP, p.alert_state, 1, world)

# Store or update a guard observation.
# jitter_xy adds positional uncertainty (tiles) for sound-based detections.
func _remember_guard(p: PatrolAgent, conf: float, source: String,
		jitter_x: int, jitter_y: int) -> void:
	var gx := p.x
	var gy := p.y
	if jitter_x > 0:
		gx = clampi(gx + randi_range(-jitter_x, jitter_x), 0, Constants.GRID_W - 1)
	if jitter_y > 0:
		gy = clampi(gy + randi_range(-jitter_y, jitter_y), 0, Constants.GRID_H - 1)

	for i in range(known_guards.size()):
		var entry := known_guards[i] as Dictionary
		if int(entry["id"]) == p.id:
			# Only upgrade the position if new observation is at least as confident.
			if conf >= float(entry.get("conf", 0.0)):
				entry["x"]      = gx
				entry["y"]      = gy
				entry["alert"]  = p.alert_state
				entry["conf"]   = conf
				entry["source"] = source
			entry["last_tick"] = _sim_tick
			# Mirror into unified belief map.
			if belief_map != null and belief_map.is_initialized():
				belief_map.mark_enemy_observed(
					"guard_%d" % p.id, gx, gy, _sim_tick, conf,
					source, "alive", p.alert_state, 0, p.id)
			return
	known_guards.append({
		"id":        p.id,
		"x":         gx,
		"y":         gy,
		"alert":     p.alert_state,
		"conf":      conf,
		"source":    source,
		"last_tick": _sim_tick,
	})
	# Mirror into unified belief map.
	if belief_map != null and belief_map.is_initialized():
		belief_map.mark_enemy_observed(
			"guard_%d" % p.id, gx, gy, _sim_tick, conf,
			source, "alive", p.alert_state, 0, p.id)

func _update_guard_memory() -> void:
	var fresh: Array = []
	for entry in known_guards:
		if _sim_tick - int(entry["last_tick"]) <= GUARD_MEMORY_TICKS:
			fresh.append(entry)
	known_guards = fresh

func _tally_detection(world: Array) -> void:
	# Count ticks where at least one guard has LOS to our position.
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if p.is_alive() and LosSystem.patrol_can_see(p, _state(), world):
			times_seen += 1
			break   # count once per tick

	# Count ticks where any known guard was within 2 tiles (dangerously close).
	for entry in known_guards:
		var d: int = abs(int(entry["x"]) - pos.x) + abs(int(entry["y"]) - pos.y)
		if d <= 2:
			guard_contacts_close += 1
			break

# Update the unified belief map from direct observation this tick.
# Called after _tally_detection(); uses the same LOS data already computed.
# Decay runs every 5 ticks; danger cache rebuild every 10 ticks.
func _update_belief_map_from_observations(world: Array) -> void:
	if belief_map == null or not belief_map.is_initialized():
		return
	var tick := _sim_tick

	# Mark tiles the operative can see as seen; clear tiles with no enemy.
	# We iterate the 7×7 neighbourhood — same radius used by the rest of the
	# perception code.  A proper per-tile LOS check mirrors LosSystem logic.
	var see_r := 7
	for dy in range(-see_r, see_r + 1):
		for dx in range(-see_r, see_r + 1):
			var tx := pos.x + dx
			var ty := pos.y + dy
			if not belief_map.in_bounds(tx, ty):
				continue
			if not LosSystem.has_los(pos.x, pos.y, tx, ty, world):
				continue
			belief_map.mark_tile_seen(tx, ty, tick)
			# If no known_guard entry sits at this tile, treat it as clear.
			var has_guard_here := false
			for entry in known_guards:
				if int(entry["x"]) == tx and int(entry["y"]) == ty:
					has_guard_here = true
					break
			if not has_guard_here:
				belief_map.mark_tile_clear(tx, ty, tick)

	# Periodic decay and danger rebuild (cheap enough at every 5 ticks).
	if tick % 5 == 0:
		belief_map.decay(tick)
	if tick % 10 == 0:
		belief_map.recompute_danger()

	# Periodic debug summary.
	if tick % 20 == 0:
		_log(belief_map.to_debug_summary(tick))


## Sync action_params values to the class-level behavior vars so all existing
## code that reads danger_tolerance, max_hide_ticks etc. sees learned values.
func _apply_action_params() -> void:
	if action_params == null:
		return
	danger_tolerance  = action_params.danger_tolerance
	danger_path_limit = action_params.danger_path_limit
	max_hide_ticks    = action_params.max_hide_ticks


## Compatibility accessor: returns known_guards-format Dicts sourced from
## belief_map.entity_records instead of the raw known_guards array.
## Callers that need the belief-system version can use this; existing code
## that reads known_guards directly is unchanged (Phase 1 compat guarantee).
func get_known_guards_from_belief() -> Array:
	if belief_map == null or not belief_map.is_initialized():
		return known_guards
	return belief_map.get_known_guards_from_belief()

# =============================================================================
# Danger decision helpers
# =============================================================================

# Probabilistic hide decision.
# Returns true if the operative decides to hide based on:
#   - How far danger exceeds the personality-adjusted tolerance
#   - Urgency: the closer to the timeout, the less it hides (push through)
#   - A random roll so identical situations don't always produce the same choice
func _should_hide(danger: float) -> bool:
	if known_guards.is_empty():
		return false
	var effective_tol: float = danger_tolerance * personality_risk
	var excess: float = danger - effective_tol
	if excess <= 0.0:
		return false   # below threshold — never hide

	# Probability climbs from 0 at threshold to 1 at 2× threshold.
	var hide_prob: float = clampf(excess / effective_tol, 0.0, 1.0)

	# Urgency: reduce hide probability as the run progresses toward timeout.
	# At 60 turns (early game) full probability; at 200+ turns cut to ~20%.
	var urgency_frac: float = clampf(float(turns_elapsed - 40) / 160.0, 0.0, 1.0)
	hide_prob *= lerpf(1.0, 0.20, urgency_frac)

	return randf() < hide_prob

# Variant of _should_hide() that accepts a pre-computed tolerance value.
# Used by the ML-informed movement handlers where the model has already
# adjusted the effective tolerance (e.g. ×2.2 when model says "move",
# ×0.6 when model says "hide") before the threshold comparison.
func _should_hide_tol(danger: float, tolerance: float) -> bool:
	if known_guards.is_empty():
		return false
	var excess: float = danger - tolerance
	if excess <= 0.0:
		return false
	# Probability climbs from 0 at threshold to 1 at 2× threshold.
	var hide_prob: float = clampf(excess / tolerance, 0.0, 1.0)
	# Urgency taper: mirrors _should_hide() — late-run operatives push through danger.
	var urgency_frac: float = clampf(float(turns_elapsed - 40) / 160.0, 0.0, 1.0)
	hide_prob *= lerpf(1.0, 0.20, urgency_frac)
	return randf() < hide_prob

# =============================================================================
# Mission helpers
# =============================================================================

func _is_at_objective() -> bool:
	# Assassination: proximity to the commander, not the building.
	if GameWorld.mission_type == "assassination" and not objective_complete:
		for p_obj in GameWorld.patrols:
			var p := p_obj as PatrolAgent
			if p.id == GameWorld.commander_id and p.is_alive():
				return abs(pos.x - p.x) + abs(pos.y - p.y) \
					<= GameWorld.objective_interaction_radius
		# Commander no longer alive — already eliminated.
		return GameWorld.commander_eliminated

	# All other mission types: use the building center (world_tile) as anchor.
	# Falls back to objective_pos (access tile) when world_tile is unset.
	var anchor := objective_world_tile if objective_world_tile != Vector2i(-1, -1) \
		else objective_pos
	if anchor == Vector2i(-1, -1):
		return false
	var radius := GameWorld.objective_interaction_radius
	return abs(pos.x - anchor.x) + abs(pos.y - anchor.y) <= radius

func _is_at_extraction() -> bool:
	var world := GameWorld.world
	if world.is_empty():
		return false
	if pos.y >= 0 and pos.y < world.size():
		var row := world[pos.y] as Array
		if pos.x >= 0 and pos.x < row.size():
			if (row[pos.x] as Tile).base_level >= 1:
				return true
	if extraction_pos != Vector2i(-1, -1):
		return abs(pos.x - extraction_pos.x) + abs(pos.y - extraction_pos.y) <= 1
	return false

# =============================================================================
# Takedown
# =============================================================================
# Attempt a silent takedown on any guard directly adjacent (dist = 1).
# Returns true if a takedown was attempted (whether it succeeded or not).
# Guards that are actively hunting have a much lower success rate.
func _try_takedown_adjacent(world: Array, emergency: bool = false) -> bool:
	# Enforce cooldown between attempts.
	# Emergency attempts (guard on top of us while hiding) are allowed after a shorter
	# wait (EMERGENCY_COOLDOWN_TICKS) to prevent consecutive failed attempts each tick.
	if _takedown_cooldown > 0:
		_takedown_cooldown -= 1
		# Block non-emergency attempts for the full cooldown.
		# Block emergency attempts until EMERGENCY_COOLDOWN_TICKS ticks have elapsed.
		if not emergency \
				or _takedown_cooldown > TAKEDOWN_COOLDOWN_TICKS - EMERGENCY_COOLDOWN_TICKS:
			return false
		# Fall through: minimum emergency wait has elapsed.

	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
		if dist != 1:
			continue

		# Base success chance by alert state.
		var chance: float
		match p.alert_state:
			"patrol":          chance = 0.75
			"curious":         chance = 0.55
			"cautious_return": chance = 0.5
			"sweeping":        chance = 0.50
			"hunting":         chance = 0.25
			_:                 chance = 0.60

		# Bonus if guard is facing away.
		var op_dx := signi(pos.x - p.x)
		var op_dy := signi(pos.y - p.y)
		if p.facing_dx != -op_dx or p.facing_dy != -op_dy:
			chance = minf(chance + 0.12, 0.95)

		# Penalty if guard suspects something.
		if p.belief.is_active():
			chance = maxf(chance - 0.20, 0.10)

		# Captured armory provides better equipment — improves close-quarters success.
		if GameWorld.mission_manager != null and GameWorld.mission_manager.armory_captured:
			chance = minf(chance + 0.15, 0.95)

		takedowns_attempted += 1
		_log("Takedown attempt G%d [%s] p=%.0f%%" % [p.id, p.alert_state, chance * 100])

		if randf() < chance:
			p.hp = 0
			GameWorld.record_kill(p)
			GameWorld.patrols.erase(p)
			for i in range(known_guards.size()):
				if int((known_guards[i] as Dictionary)["id"]) == p.id:
					known_guards.remove_at(i)
					break
			takedowns_succeeded += 1
			_takedown_cooldown = 0
			if belief_system != null:
				belief_system.mark_guard_dead(p.id)
			_log("Takedown SUCCESS — guard %d eliminated" % p.id)
			GameWorld.log_event("[AI] Operative silently eliminated guard %d." % p.id)
			return true
		else:
			# Failed — guard is now alerted; enforce cooldown so we don't spam.
			p.force_alert(pos.x, pos.y, 0.90, Constants.ALERT_SEARCH_TICKS)
			_takedown_cooldown = TAKEDOWN_COOLDOWN_TICKS
			_log("Takedown FAILED — guard %d alerted, cooldown %d ticks" % [
				p.id, TAKEDOWN_COOLDOWN_TICKS])
			return true

	return false

# BFS outward from `anchor` to find the nearest passable tile.
# Used as a fallback when objective_access_tile is unset or impassable.
# Searches up to MAX_SEARCH tiles away before giving up.
func _find_passable_near(anchor: Vector2i, world: Array) -> Vector2i:
	if anchor == Vector2i(-1, -1):
		return Vector2i(-1, -1)
	if _tile_passable(anchor.x, anchor.y, world):
		return anchor

	const MAX_SEARCH: int = 12
	var visited: Dictionary = {}
	var queue: Array        = [anchor]
	visited[anchor]         = true

	while not queue.is_empty():
		var cur := queue.pop_front() as Vector2i
		var dirs: Array[Vector2i] = [
			Vector2i(1, 0), Vector2i(-1, 0),
			Vector2i(0, 1), Vector2i(0, -1),
		]
		for d in dirs:
			var nb := cur + d
			if nb.x < 0 or nb.x >= Constants.GRID_W \
					or nb.y < 0 or nb.y >= Constants.GRID_H:
				continue
			if visited.has(nb):
				continue
			visited[nb] = true
			if abs(nb.x - anchor.x) + abs(nb.y - anchor.y) > MAX_SEARCH:
				continue
			if _tile_passable(nb.x, nb.y, world):
				return nb
			queue.append(nb)

	return Vector2i(-1, -1)   # nothing found within search radius

# =============================================================================
# Movement
# =============================================================================

func _step_to(target: Vector2i, world: Array) -> void:
	if realtime_mode:
		return   # Physics body moves; grid_moved signal handles noise
	if target == pos:
		return
	if not _tile_passable(target.x, target.y, world):
		return
	# Emit footstep noise exactly as the human player would.
	var action: String = "crouch_move" if _state().is_crouching else "move"
	NoiseSystem.emit(target.x, target.y, action, world, GameWorld.patrols)
	pos          = target
	route_length += 1

func _sync_player_pos() -> void:
	if realtime_mode:
		return   # Physics body keeps state updated via grid_moved signal
	if proxies_player:
		GameWorld.player.x = pos.x
		GameWorld.player.y = pos.y
	else:
		agent_state.x = pos.x
		agent_state.y = pos.y

# =============================================================================
# Combat actions
# All actions check ammo/cooldowns, apply damage or noise, and queue visual
# effects in pending_effects for the controller to render.
# They operate on _state() so they work identically in proxy and multi-op modes.
# =============================================================================

## Returns this operative's weapon profile, initialising it lazily on first shot.
func get_weapon_profile() -> Dictionary:
	if not weapon_profile.is_empty():
		return weapon_profile
	var key: String
	match res_role:
		"scout":                key = "suppressed_pistol"
		"saboteur":             key = "smg"
		"fighter", "commander": key = "pistol"
		_:                      key = "rifle"   # operative / guardian / soldier
	weapon_profile = (Constants.OPERATIVE_WEAPON_PROFILES.get(key,
		Constants.OPERATIVE_WEAPON_PROFILES["rifle"]) as Dictionary).duplicate()
	return weapon_profile


## Shoot the nearest visible guard within weapon range.
## Noise level is weapon-dependent: suppressed_pistol barely registers.
func action_shoot(world: Array) -> void:
	var st := _state()
	if not st.is_action_ready("shoot"):
		return
	if st.ammo <= 0:
		return

	var wp         := get_weapon_profile()
	var max_range: int = int(wp["engage_range"])
	var target := _nearest_guard_in_los(world, max_range)
	if target == null:
		return

	st.ammo -= 1
	st.trigger_cooldown("shoot")

	# Noise level is weapon-dependent: suppressed weapons are nearly silent.
	var noise_action: String = str(wp.get("noise_action", "shoot"))
	NoiseSystem.emit(pos.x, pos.y, noise_action, world, GameWorld.patrols)
	_queue_effect({"type": "noise_ring", "x": pos.x, "y": pos.y,
		"noise_key": Constants.NOISE_ACTIONS.get(noise_action, "shoot")})
	# Suppressed weapons don't announce direction to the enemy command system.
	if noise_action == "crouch_move":
		pass   # no gunshot_heard registration — suppressed is quiet enough to skip
	elif GameWorld.enemy_cmd != null:
		var jx := clampi(pos.x + randi_range(-1, 1), 0, GameWorld.width - 1)
		var jy := clampi(pos.y + randi_range(-1, 1), 0, GameWorld.height - 1)
		GameWorld.enemy_cmd.register_gunshot_heard(jx, jy, GameWorld.sim_tick)

	# Strategic accuracy: cover + flanking + combat skill.
	var cover  := LosSystem.line_cover_bonus(pos.x, pos.y, target.x, target.y, world)
	var flank  := LosSystem.flanking_multiplier(
		pos.x - target.x, pos.y - target.y, target.facing_dx, target.facing_dy)
	var chance := clampf(
		(Constants.COMBAT_BASE_HIT_CHANCE + st.combat * 0.02) * flank * (1.0 - cover),
		0.05, 0.95)

	# Queue tracer (green-tinted so it's visually distinct from the player's shots).
	var ts := Constants.TILE_SIZE
	var from_3d := Vector3(float(pos.x) * ts + ts * 0.5, 0.85, float(pos.y) * ts + ts * 0.5)
	var to_3d   := Vector3(float(target.x) * ts + ts * 0.5, 0.85, float(target.y) * ts + ts * 0.5)
	_queue_effect({"type": "tracer", "from": from_3d, "to": to_3d})

	if randf() < chance:
		var dmg: int = randi_range(int(wp["dmg_min"]), int(wp["dmg_max"]))
		# Captured armory upgrades resistance weapons.
		if GameWorld.mission_manager != null:
			dmg = maxi(1, roundi(float(dmg) * GameWorld.mission_manager.resistance_weapon_modifier))
		var shot_dist: int = abs(pos.x - target.x) + abs(pos.y - target.y)
		var pos_err:   int = clampi(shot_dist >> 1, 0, 3)
		var approx_sx := clampi(pos.x + randi_range(-pos_err, pos_err), 0, GameWorld.width - 1)
		var approx_sy := clampi(pos.y + randi_range(-pos_err, pos_err), 0, GameWorld.height - 1)
		target.take_damage(dmg)
		target.on_hit_by_player(approx_sx, approx_sy)
		NoiseSystem.emit(target.x, target.y, "guard_hit", world, GameWorld.patrols)
		GameWorld.alert_guards_near(target.x, target.y, approx_sx, approx_sy, target.id)
		if not target.is_alive():
			_log("Shot — guard %d eliminated" % target.id)
			GameWorld.log_event("[AI] Op%d eliminated guard %d." % [operative_id, target.id])
			GameWorld.record_kill(target)
			GameWorld.patrols.erase(target)
			if belief_system != null:
				belief_system.mark_guard_dead(target.id)
			for i in range(known_guards.size()):
				if int((known_guards[i] as Dictionary)["id"]) == target.id:
					known_guards.remove_at(i)
					break
		else:
			_log("Shot — guard %d hit (%d HP)" % [target.id, target.hp])
			if GameWorld.enemy_cmd != null:
				GameWorld.enemy_cmd.register_guard_shot(target, GameWorld.sim_tick)
	else:
		_log("Shot — miss (chance %.0f%%)" % (chance * 100))

## Throw a rock to (tx, ty). Creates noise at the landing tile.
## The visual arc effect is handled by the controller via pending_effects.
func action_throw_rock(tx: int, ty: int, world: Array) -> void:
	var st := _state()
	if not st.is_action_ready("throw_rock"):
		return
	if st.rocks <= 0:
		return

	st.rocks -= 1
	st.trigger_cooldown("throw_rock")

	var ts      := Constants.TILE_SIZE
	var from_3d := Vector3(float(pos.x) * ts + ts * 0.5, 0.85, float(pos.y) * ts + ts * 0.5)
	var to_3d   := Vector3(float(tx) * ts + ts * 0.5, 0.15, float(ty) * ts + ts * 0.5)
	_queue_effect({"type": "rock_arc", "from": from_3d, "to": to_3d, "land_x": tx, "land_y": ty})

	# Noise at landing tile (tick-based: immediate; realtime: after arc animation).
	for msg in NoiseSystem.emit(tx, ty, "throw_rock", world, GameWorld.patrols):
		GameWorld.log_event(msg)
	_log("Rock thrown to (%d,%d)" % [tx, ty])

## Throw a grenade toward (tx, ty), dealing AoE damage to the nearest guard within 3 tiles.
func action_throw_grenade(tx: int, ty: int, world: Array) -> void:
	var st := _state()
	if not st.is_action_ready("grenade"):
		return
	if st.grenades <= 0:
		return

	st.grenades -= 1
	st.trigger_cooldown("grenade")

	NoiseSystem.emit(pos.x, pos.y, "grenade", world, GameWorld.patrols)
	_queue_effect({"type": "noise_ring", "x": pos.x, "y": pos.y, "noise_key": "explosion"})

	var target := _nearest_guard_near(tx, ty, 3)
	if target != null:
		var dmg := randi_range(25, 55)
		target.take_damage(dmg)
		if not target.is_alive():
			_log("Grenade — guard %d eliminated" % target.id)
			GameWorld.log_event("[AI] Op%d grenade eliminated guard %d." % [operative_id, target.id])
			GameWorld.record_kill(target)
			GameWorld.patrols.erase(target)
			for i in range(known_guards.size()):
				if int((known_guards[i] as Dictionary)["id"]) == target.id:
					known_guards.remove_at(i)
					break
		else:
			_log("Grenade — guard %d hit (%d HP)" % [target.id, target.hp])
	else:
		_log("Grenade — no target near (%d,%d)" % [tx, ty])

## Use medicine to heal the operative.
func action_heal() -> void:
	var st := _state()
	if not st.is_action_ready("heal"):
		return
	if st.medicine_supply <= 0:
		return
	st.medicine_supply -= 1
	st.trigger_cooldown("heal")
	var amount := 20 + st.medicine * 3
	st.heal(amount)
	_log("Healed %d HP → %d/%d" % [amount, st.hp, st.max_hp])
	GameWorld.log_event("[AI] Op%d healed %d HP." % [operative_id, amount])

# =============================================================================
# Combat helpers
# =============================================================================

## Nearest alive guard within OPERATIVE_VISION_RADIUS that has clear LOS to us.
## Optional `max_range` caps engagement distance — pass weapon engage_range here.
## Defaults to OPERATIVE_VISION_RADIUS when not specified.
func _nearest_guard_in_los(world: Array, max_range: int = -1) -> PatrolAgent:
	var range_cap: int = max_range if max_range > 0 else OPERATIVE_VISION_RADIUS
	var best:      PatrolAgent = null
	var best_dist: int         = range_cap + 1
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
		if dist >= best_dist:
			continue
		if not LosSystem.has_los(pos.x, pos.y, p.x, p.y, world):
			continue
		best_dist = dist
		best      = p
	return best

## Nearest alive guard within `radius` tiles of (tx, ty).
func _nearest_guard_near(tx: int, ty: int, radius: int) -> PatrolAgent:
	var best:      PatrolAgent = null
	var best_dist: int         = radius + 1
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(p.x - tx) + abs(p.y - ty)
		if dist < best_dist:
			best_dist = dist
			best      = p
	return best

## Queue a visual effect for the controller to spawn after this tick.
func _queue_effect(effect: Dictionary) -> void:
	pending_effects.append(effect)

## Called by ResistanceMissionAIController._process() each frame in realtime mode
## so that the private agent_state cooldowns are decremented correctly.
func update_cooldowns_realtime(delta: float) -> void:
	if not proxies_player and agent_state != null:
		agent_state.update_cooldowns(delta)

## Choose a tile to throw a rock toward as a distraction when the primary path
## is blocked.  Picks a tile ~7 tiles behind the operative (away from objective)
## so guards investigating the noise move away from the intended approach.
func _pick_distraction_tile(world: Array) -> Vector2i:
	var target := extraction_pos if objective_complete else objective_pos
	if target == Vector2i(-1, -1):
		return Vector2i(-1, -1)
	# Direction away from objective → behind the operative.
	var to_obj := Vector2(float(target.x - pos.x), float(target.y - pos.y))
	if to_obj.length_squared() < 0.001:
		to_obj = Vector2(1.0, 0.0)   # arbitrary fallback
	var away   := (-to_obj).normalized() * 7.0
	var tile   := Vector2i(
		clampi(pos.x + roundi(away.x), 0, Constants.GRID_W - 1),
		clampi(pos.y + roundi(away.y), 0, Constants.GRID_H - 1))
	if _tile_passable(tile.x, tile.y, world):
		return tile
	# Try the 8 neighbours if the exact tile is impassable.
	for dx in [-1, 0, 1]:
		for dy in [-1, 0, 1]:
			if dx == 0 and dy == 0:
				continue
			var t2 := Vector2i(
				clampi(tile.x + dx, 0, Constants.GRID_W - 1),
				clampi(tile.y + dy, 0, Constants.GRID_H - 1))
			if _tile_passable(t2.x, t2.y, world):
				return t2
	return Vector2i(-1, -1)

# =============================================================================
# A* pathfinding with danger-weighted tile costs
# =============================================================================

# =============================================================================
# Min-heap helpers for A* open set (items: {"pos": Vector2i, "f": float})
# O(log n) push/pop vs the previous O(n) linear scan — meaningful speedup
# during bulk simulation where many operatives replan each tick.
# =============================================================================

func _heap_push(heap: Array, item: Dictionary) -> void:
	heap.append(item)
	var i := heap.size() - 1
	while i > 0:
		var parent := (i - 1) >> 1
		if (heap[parent] as Dictionary)["f"] <= (heap[i] as Dictionary)["f"]:
			break
		var tmp: Dictionary = heap[parent]
		heap[parent] = heap[i]
		heap[i] = tmp
		i = parent

func _heap_pop(heap: Array) -> Dictionary:
	var result: Dictionary = heap[0]
	var last: Dictionary   = heap.pop_back()
	if not heap.is_empty():
		heap[0] = last
		var i := 0
		var n  := heap.size()
		while true:
			var l       := 2 * i + 1
			var r       := 2 * i + 2
			var smallest := i
			if l < n and (heap[l] as Dictionary)["f"] < (heap[smallest] as Dictionary)["f"]:
				smallest = l
			if r < n and (heap[r] as Dictionary)["f"] < (heap[smallest] as Dictionary)["f"]:
				smallest = r
			if smallest == i:
				break
			var tmp: Dictionary = heap[i]
			heap[i] = heap[smallest]
			heap[smallest] = tmp
			i = smallest
	return result

func _astar(from_pos: Vector2i, to_pos: Vector2i, world: Array,
		danger_weight: float = 1.5, route_jitter: float = 0.0) -> Array:
	if from_pos == to_pos:
		return []

	# Node records stored in the open set (min-heap keyed on f-score).
	var open_set:   Array      = []
	var closed:     Dictionary = {}   # Vector2i → true
	var came_from:  Dictionary = {}   # Vector2i → Vector2i
	var g_score:    Dictionary = {}   # Vector2i → float

	g_score[from_pos] = 0.0
	_heap_push(open_set, {"pos": from_pos, "f": _h(from_pos, to_pos)})

	# Iteration cap scales with grid area so a long cross-region path (192²) doesn't
	# bail out early. On the old 48² maps this was 1500; 192² needs up to ~12000.
	var MAX_ITER: int = Constants.GRID_W * Constants.GRID_H * 0.45 as int
	var iter: int       = 0

	while not open_set.is_empty() and iter < MAX_ITER:
		iter += 1

		var current: Vector2i = (_heap_pop(open_set) as Dictionary)["pos"]

		if current == to_pos:
			# Reconstruct path (excludes the start tile, includes destination).
			var result: Array = []
			var node:   Vector2i = to_pos
			while node != from_pos:
				result.append(node)
				node = came_from[node] as Vector2i
			result.reverse()
			return result

		if closed.has(current):
			continue
		closed[current] = true

		# Expand cardinal neighbours only (matches guard movement).
		var dirs: Array[Vector2i] = [
			Vector2i(1, 0), Vector2i(-1, 0),
			Vector2i(0, 1), Vector2i(0, -1),
		]
		for d in dirs:
			var nb: Vector2i = current + d
			if nb.x < 0 or nb.x >= Constants.GRID_W \
					or nb.y < 0 or nb.y >= Constants.GRID_H:
				continue
			if closed.has(nb):
				continue
			if not _tile_passable(nb.x, nb.y, world):
				continue

			var d_cost: float = _danger_score(nb.x, nb.y, world) \
				* danger_weight
			# Exposure penalty: open-ground tiles cost more when confidence is low.
			# At confidence=0.10, a fully exposed tile costs +0.72 extra per step.
			# At confidence=1.00 the penalty disappears — confident operatives move directly.
			var exposure_cost: float = _tile_exposure(nb.x, nb.y, world) \
				* (1.0 - confidence) * EXPOSURE_WEIGHT
			var jitter_cost: float = randf() * route_jitter
			var new_g: float = g_score.get(current, 0.0) + 1.0 \
				+ d_cost + exposure_cost + jitter_cost

			if new_g < g_score.get(nb, 999999.0):
				came_from[nb] = current
				g_score[nb]   = new_g
				var f: float  = new_g + _h(nb, to_pos)
				_heap_push(open_set, {"pos": nb, "f": f})

	return []   # no path found within iteration limit

func _h(a: Vector2i, b: Vector2i) -> float:
	return float(abs(a.x - b.x) + abs(a.y - b.y))

func _tile_passable(gx: int, gy: int, world: Array) -> bool:
	if gy < 0 or gy >= world.size():
		return false
	var row := world[gy] as Array
	if gx < 0 or gx >= row.size():
		return false
	return (row[gx] as Tile).is_passable()

# =============================================================================
# Real-time movement helper
# =============================================================================

# Called every frame by ResistanceMissionAIController._process() in ai_view mode.
# Returns a world-space wish direction (y=0, unit length) toward the current
# path waypoint, advancing _path_step when the body is close enough.
func get_wish_dir_3d(player_pos: Vector3) -> Vector3:
	if path.is_empty() or _path_step >= path.size():
		return Vector3.ZERO
	var ts := Constants.TILE_SIZE
	var waypoint := path[_path_step] as Vector2i
	var target_3d := Vector3(
		float(waypoint.x) * ts + ts * 0.5,
		player_pos.y,
		float(waypoint.y) * ts + ts * 0.5)
	var to_target := target_3d - player_pos
	to_target.y = 0.0
	var dist := to_target.length()

	# Advance to the next waypoint when close enough.
	if dist < RT_WAYPOINT_REACH_DIST:
		route_length += 1   # count each waypoint reached as a movement step
		_path_step += 1
		if _path_step >= path.size():
			return Vector3.ZERO
		waypoint  = path[_path_step] as Vector2i
		target_3d = Vector3(
			float(waypoint.x) * ts + ts * 0.5,
			player_pos.y,
			float(waypoint.y) * ts + ts * 0.5)
		to_target = target_3d - player_pos
		to_target.y = 0.0
		dist = to_target.length()

	if dist < 0.05:
		return Vector3.ZERO
	return to_target.normalized()

# =============================================================================
# Confidence + exposure helpers
# =============================================================================

# Update the operative's confidence in their situational picture.
# Called every tick after perception so the value is always current.
#
# Confidence = how well the operative knows where threats are right now.
#   • Rises toward a target set by known guard count (capped at CONF_MAX).
#   • Decays slowly each tick as positions age — guards move, intel goes stale.
#   • CONF_SCAN_BONUS is added directly when a recon cycle completes (_do_recon).
func _update_confidence() -> void:
	# Target based on known guards: more confirmed positions = higher confidence.
	var target := clampf(CONF_MIN + float(known_guards.size()) * CONF_PER_GUARD,
		CONF_MIN, CONF_MAX)

	# Belief spread penalty: when guard position distributions are wide (high spread),
	# the operative genuinely doesn't know where guards are — cap confidence accordingly.
	# spread = 0 (tight/known) → no cap; spread ≥ 6 (very uncertain) → cap at ~0.40.
	if belief_system != null and belief_system.tracked_count() > 0:
		var ms: float = belief_system.mean_spread()
		# Each unit of spread reduces the confidence ceiling by 0.08 (capped at 0.5 reduction).
		var spread_penalty: float = clampf(ms * 0.08, 0.0, 0.50)
		target = clampf(target - spread_penalty, CONF_MIN, CONF_MAX)

	if target > confidence:
		# Ramp up quickly when guards become visible.
		confidence = minf(target, confidence + CONF_RAMP)
	else:
		# Decay slowly toward target when guards leave sight / memory expires.
		confidence = maxf(target, confidence - CONF_DECAY)

# Returns 0.0–1.0 indicating how exposed a tile is.
# 0.0 = well-covered on all sides (adjacent to building/forest in every direction)
# 1.0 = fully open (no cover adjacent in any cardinal direction)
# Used to add an open-ground penalty to A* and to decide when to pause before moving.
func _tile_exposure(gx: int, gy: int, world: Array) -> float:
	var open_sides := 0
	var dirs: Array[Vector2i] = [
		Vector2i(1, 0), Vector2i(-1, 0),
		Vector2i(0, 1), Vector2i(0, -1),
	]
	for d in dirs:
		var nx := gx + d.x
		var ny := gy + d.y
		if nx < 0 or nx >= Constants.GRID_W or ny < 0 or ny >= Constants.GRID_H:
			open_sides += 1
			continue
		var t := (world[ny] as Array)[nx] as Tile
		if t.terrain not in ["building", "forest"]:
			open_sides += 1
	return float(open_sides) / 4.0

# Public accessor used by the controller to pause the physics body during cautious steps.
func is_move_paused() -> bool:
	return _move_pause > 0

## Probabilistic version of DangerMapSystem.safest_adjacent().
## Uses _danger_score() so it benefits from the belief system when available.
func _safest_adjacent(gx: int, gy: int, world: Array) -> Vector2i:
	var dirs: Array[Vector2i] = [
		Vector2i(1, 0), Vector2i(-1, 0),
		Vector2i(0, 1), Vector2i(0, -1),
	]
	var best_pos:    Vector2i = Vector2i(gx, gy)
	var best_danger: float    = _danger_score(gx, gy, world)
	for d in dirs:
		var nx: int = gx + d.x
		var ny: int = gy + d.y
		if nx < 0 or nx >= Constants.GRID_W or ny < 0 or ny >= Constants.GRID_H:
			continue
		if not _tile_passable(nx, ny, world):
			continue
		var ds := _danger_score(nx, ny, world)
		if ds < best_danger:
			best_danger = ds
			best_pos    = Vector2i(nx, ny)
	return best_pos

# =============================================================================
# Probabilistic danger wrapper
# =============================================================================

## Primary danger query for all planning and movement decisions.
##
## When the belief system has a valid precomputed grid, returns the expected
## danger integrated over each guard's position distribution — much more
## accurate than the classic point-estimate when guard positions are uncertain.
##
## Falls back to DangerMapSystem.danger_at() when:
##   • belief_system is null (not initialised)
##   • the cache is not yet built (first tick, or just invalidated)
##   • known_guards is non-empty but beliefs are all empty (bootstrap race)
# Scale [0,1] belief_map danger into the DangerMapSystem / GuardBeliefSystem
# range.  At certainty=1.0 on the operative's tile → 6.0, between
# danger_tolerance (4.0) and danger_path_limit (9.0) so report-sourced
# threats trigger hiding without mimicking a guard with confirmed direct LOS.
const BELIEF_MAP_DANGER_SCALE: float = 6.0

func _danger_score(gx: int, gy: int, world: Array) -> float:
	# Primary source: GuardBeliefSystem when its probabilistic cache is ready.
	# Falls back to DangerMapSystem (ground-truth known_guards positions).
	var base: float
	if belief_system != null and belief_system.is_grid_valid():
		base = belief_system.cached_danger_at(gx, gy)
	else:
		base = danger.danger_at(gx, gy, world, known_guards)

	# Augment with the unified belief map — catches threats that belief_system
	# doesn't track: intel received via BeliefReport from squad mates, and
	# negative evidence that reduces fear of tiles confirmed clear.
	# max() rather than sum to avoid double-counting direct sightings
	# (both systems see the same guard; take the louder signal).
	if belief_map != null and belief_map.is_initialized():
		var scale := action_params.belief_map_danger_scale \
			if action_params != null else BELIEF_MAP_DANGER_SCALE
		var bm_d := belief_map.cached_danger_at(gx, gy) * scale
		base = maxf(base, bm_d)

	return base

## Query the learned action model for a movement recommendation.
## Returns "move" | "hide" | "evade" | "recon" | "" (model not available).
## Called at the start of movement state handlers before any heuristic checks.
func _query_action_model(world: Array) -> Dictionary:
	if _shared_action_model == null or not _shared_action_model.is_loaded():
		return {"action": "", "prob": 0.0}
	var features := _shared_action_model.build_features(self, world)
	return _shared_action_model.predict_conf(features)


## Query the outcome model for predicted failure probability [0..1].
## Returns 0.5 (neutral) when model unavailable.
## Conservative: only acts on predictions above a high threshold (>= 0.80)
## because the outcome tree has modest accuracy (~0.6 AUC at decision-tree depth).
func _query_outcome_failure_prob(world: Array) -> float:
	if _shared_outcome_model == null or not _shared_outcome_model.is_loaded():
		return 0.5
	var features := _shared_outcome_model.build_features(self, world)
	return 1.0 - _shared_outcome_model.predict_success_prob(features)

# =============================================================================
# Evasion helpers
# =============================================================================

# Returns true if any hunting or sweeping guard currently has direct LOS to us.
# Uses actual patrol positions (not just known_guards) because if they're hunting
# with LOS the operative can see and hear them — this is not hidden knowledge.
func _is_being_actively_hunted(world: Array) -> bool:
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		if p.alert_state not in ["hunting", "sweeping"]:
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
		if dist > OPERATIVE_VISION_RADIUS + 3:
			continue
		if LosSystem.has_los(pos.x, pos.y, p.x, p.y, world):
			return true
	return false

# Returns true if a hunter the operative KNOWS ABOUT would have LOS to the given
# tile. Uses believed hunting/sweeping guards (known_guards, populated only by the
# operative's own sight/sound), NOT the full true patrol list — the operative can
# only plan its escape around threats it has actually perceived. A hunter it has
# never seen can still catch it (an honest surprise), which is the point.
func _is_visible_to_hunter(gx: int, gy: int, world: Array) -> bool:
	for entry in known_guards:
		if String((entry as Dictionary).get("alert", "")) not in ["hunting", "sweeping"]:
			continue
		if LosSystem.has_los(gx, gy, int(entry["x"]), int(entry["y"]), world):
			return true
	return false

# BFS up to `lookahead` tiles from current position.
# Scores each reachable tile by safety; tiles that break all hunter LOS get a large
# bonus so the operative actively tries to get around cover rather than just backing up.
func _find_evade_target(world: Array, lookahead: int) -> Vector2i:
	var best_tile  := pos
	var best_score := -_danger_score(pos.x, pos.y, world)
	if not _is_visible_to_hunter(pos.x, pos.y, world):
		best_score += 25.0   # current tile already safe — only leave if something is better

	var visited: Dictionary = {}
	var queue: Array = [{"pos": pos, "depth": 0}]
	visited[pos] = true

	while not queue.is_empty():
		var entry := queue.pop_front() as Dictionary
		var cur   := entry["pos"]   as Vector2i
		var depth := int(entry["depth"])
		if depth >= lookahead:
			continue

		var dirs: Array[Vector2i] = [
			Vector2i(1, 0), Vector2i(-1, 0),
			Vector2i(0, 1), Vector2i(0, -1),
		]
		for d in dirs:
			var nb := cur + d
			if visited.has(nb):
				continue
			if nb.x < 0 or nb.x >= Constants.GRID_W \
					or nb.y < 0 or nb.y >= Constants.GRID_H:
				continue
			if not _tile_passable(nb.x, nb.y, world):
				continue
			visited[nb] = true
			queue.append({"pos": nb, "depth": depth + 1})

			var d_val    := _danger_score(nb.x, nb.y, world)
			var los_free := not _is_visible_to_hunter(nb.x, nb.y, world)
			# LOS-free tiles get a heavy bonus — breaking visual contact is priority #1.
			var score    := -d_val + (25.0 if los_free else 0.0)

			if score > best_score:
				best_score = score
				best_tile  = nb

	return best_tile

# =============================================================================
# Resistance command integration
# =============================================================================

## True while the operative is actively running (not yet succeeded or failed).
## Used by ResistanceCommandSystem to skip dead/done operatives.
func is_alive_state() -> bool:
	return state not in [STATE_SUCCESS, STATE_FAILED]

## Called by ResistanceCommandSystem each tick so guard observations are
## recorded into the shared intel map and can be passed to squad-mates on contact.
func observe_guards_into_knowledge(world: Array) -> void:
	if res_knowledge == null:
		return
	for p_obj in GameWorld.patrols:
		var p := p_obj as PatrolAgent
		if not p.is_alive():
			continue
		var dist: int = abs(pos.x - p.x) + abs(pos.y - p.y)
		if dist > OPERATIVE_VISION_RADIUS:
			continue
		if not LosSystem.has_los(pos.x, pos.y, p.x, p.y, world):
			continue
		var dist_frac := clampf(float(dist) / float(OPERATIVE_VISION_RADIUS), 0.0, 1.0)
		var conf      := lerpf(1.0, 0.65, dist_frac)
		res_knowledge.observe_guard(p.id, p.x, p.y, _sim_tick, conf, p.alert_state)

## Called by ResistanceCommandSystem when the commander issues an order.
## Commander orders always override any pending order regardless of type.
func receive_order(order: Dictionary, tick: int) -> void:
	if order.is_empty():
		return
	_active_order        = order.duplicate()
	_order_received_tick = tick
	_log("Order: %s  tgt:%s" % [
		order.get("type", "?"), str(order.get("target", "—"))])

## Process the active commander order — redirect the state machine if needed.
## Runs once per tick BEFORE the state machine so it controls entry into states.
## The survival-instinct block runs AFTER this and can override it.
func _apply_active_order(world: Array) -> void:
	if _active_order.is_empty():
		return
	# Expire stale orders.
	if _sim_tick - _order_received_tick > ORDER_EXPIRY_TICKS:
		_log("Order '%s' expired" % _active_order.get("type", "?"))
		_active_order = {}
		return

	var otype: String = _active_order.get("type", "")

	match otype:
		# Movement orders — enter STATE_FOLLOW_ORDER which handles path-following.
		"scout_area", "cover_point", "track_guard", "regroup", "interact_building":
			if state not in [STATE_FOLLOW_ORDER, STATE_HIDE, STATE_EVADE,
							 STATE_RECON, STATE_SUCCESS, STATE_FAILED]:
				path       = []   # _do_follow_order replans on first call
				_path_step = 0
				state      = STATE_FOLLOW_ORDER

		"go_objective":
			# Ensure operative heads for the real mission objective.
			if not objective_complete and state not in [
					STATE_PLAN_OBJ, STATE_MOVE_OBJ, STATE_DO_OBJ,
					STATE_HIDE, STATE_EVADE, STATE_SUCCESS, STATE_FAILED]:
				state = STATE_PLAN_OBJ

		"evade":
			if state not in [STATE_EVADE, STATE_HIDE, STATE_SUCCESS, STATE_FAILED]:
				_evade_clear_ticks = 0
				path       = []
				_path_step = 0
				state      = STATE_EVADE

		"hold":
			if state not in [STATE_HIDE, STATE_RECON,
							 STATE_SUCCESS, STATE_FAILED]:
				hide_timer = 0
				state      = STATE_HIDE

## State handler for STATE_FOLLOW_ORDER — follow a commander-issued waypoint.
## Mirrors _do_move_to_objective logic but toward the order's target tile.
func _do_follow_order(world: Array) -> void:
	# Order gone (cleared or expired) — fall through to autonomous behaviour.
	if _active_order.is_empty():
		state = STATE_PLAN_OBJ if not objective_complete else STATE_PLAN_EXT
		return

	var target: Vector2i = _active_order.get("target", Vector2i(-1, -1))
	if target == Vector2i(-1, -1):
		_active_order = {}
		state = STATE_PLAN_OBJ if not objective_complete else STATE_PLAN_EXT
		return

	# Arrived (within 1 tile).
	if abs(pos.x - target.x) + abs(pos.y - target.y) <= 1:
		_log("Reached ordered waypoint (%d,%d)" % [target.x, target.y])

		# interact_building: attempt to complete a secondary mission objective.
		if _active_order.get("type", "") == "interact_building":
			var bobj: String = _active_order.get("building_obj", "")
			if bobj != "" and GameWorld.mission_manager != null:
				var ok: bool = GameWorld.mission_manager.complete_building_objective(
					bobj, pos, _sim_tick)
				if ok:
					GameWorld.log_event("[AI] Op%d: %s complete." % [operative_id, bobj])
					GameWorld.on_secondary_objective_completed(bobj, pos, _sim_tick)
					if GameWorld.readiness != null:
						GameWorld.readiness.add(
							EnemyReadinessSystem.GAIN_OBJECTIVE_DESTROYED,
							bobj + "_completed", _sim_tick)

		_active_order = {}
		state = STATE_PLAN_OBJ if not objective_complete else STATE_PLAN_EXT
		return

	if _move_pause > 0:
		_move_pause -= 1
		return

	var cur_d := _danger_score(pos.x, pos.y, world)
	peak_danger = maxf(peak_danger, cur_d)

	if _should_hide(cur_d):
		times_hid  += 1
		hide_timer  = 0
		state       = STATE_HIDE
		return

	# Replan path when empty or exhausted.
	if path.is_empty() or _path_step >= path.size():
		if belief_system != null:
			belief_system.precompute_danger_grid(world)
		path       = _astar(pos, target, world, lerpf(4.0, 1.5, confidence))
		_path_step = 0
		if path.is_empty():
			_log("Follow order: no path to (%d,%d) — hiding" % [target.x, target.y])
			hide_timer = 0
			state      = STATE_HIDE
			return

	var next_tile := path[_path_step] as Vector2i
	var next_d    := _danger_score(next_tile.x, next_tile.y, world)
	if next_d > danger_path_limit * personality_risk:
		path       = []   # force replan next tick with fresh jitter
		_path_step = 0
		return

	if pos == _prev_pos:
		stuck_timer += 1
		if stuck_timer >= max_stuck_ticks:
			stuck_timer = 0
			path        = []
			_path_step  = 0
			return
	else:
		stuck_timer = 0

	_prev_pos = pos
	if not realtime_mode:
		_step_to(next_tile, world)
		_path_step += 1

## Apply role-specific default behaviour when no commander order is active.
## Called after _apply_active_order when _active_order is empty.
func _apply_role_defaults(world: Array) -> void:
	match res_role:
		"scout":    _role_defaults_scout(world)
		"guardian": _role_defaults_guardian()
		# "commander", "saboteur", "operative" — autonomous state machine, no override.

## Scout: perform additional recon passes before advancing on the objective.
## A scout who hasn't built up enough situational awareness yet will pause to
## scan rather than charge into unknown territory.
func _role_defaults_scout(_world: Array) -> void:
	# After 3 completed scans the scout has a thorough picture — proceed normally.
	if _recon_scans_done >= 3:
		return
	if state == STATE_PLAN_OBJ:
		_recon_ticks = 0
		_log("Scout: extended recon (scans done: %d/3)" % _recon_scans_done)
		state = STATE_RECON

## Guardian: self-issue a regroup order when drifted more than 6 tiles from
## the commander.  The order is picked up by _apply_active_order next tick.
func _role_defaults_guardian() -> void:
	if proxies_player:
		return   # the commander doesn't need to follow themselves
	var cmd_x: int = GameWorld.player.x
	var cmd_y: int = GameWorld.player.y
	var dist:  int = abs(pos.x - cmd_x) + abs(pos.y - cmd_y)
	if dist > 6 and state not in [STATE_EVADE, STATE_HIDE, STATE_RECON,
								  STATE_FOLLOW_ORDER, STATE_SUCCESS, STATE_FAILED]:
		receive_order({"type": "regroup", "target": Vector2i(cmd_x, cmd_y)}, _sim_tick)

# =============================================================================
# Reporting
# =============================================================================

func _fail(reason: String) -> void:
	state      = STATE_FAILED
	fail_reason = reason
	_log("FAILED — " + reason)

func _log(msg: String) -> void:
	var entry := "[T%d][%s] %s" % [_sim_tick, state.left(8), msg]
	decision_log.append(entry)
	if decision_log.size() > 20:
		decision_log = decision_log.slice(decision_log.size() - 20)

func get_stats() -> Dictionary:
	return {
		"state":                state,
		"turns_elapsed":        turns_elapsed,
		"objective_complete":   objective_complete,
		"times_seen":           times_seen,
		"times_hid":            times_hid,
		"route_length":         route_length,
		"fail_reason":          fail_reason,
		"takedowns_attempted":  takedowns_attempted,
		"takedowns_succeeded":  takedowns_succeeded,
		"path_replans":         path_replans,
		"guard_contacts_close": guard_contacts_close,
		"peak_danger":          peak_danger,
		"states_visited":       states_visited.duplicate(),
		"decisions":            get_recent_decisions(30),
		"personality_risk":     personality_risk,
		"confidence":           confidence,
		"recon_scans_done":     _recon_scans_done,
		"operative_id":        operative_id,
		"proxies_player":      proxies_player,
		"res_role":            res_role,
		"active_order":        _active_order.get("type", ""),
		"known_guard_count":   res_knowledge.tracked_guard_count() if res_knowledge != null else 0,
		"belief_tracked":      belief_system.tracked_count() if belief_system != null else 0,
		"belief_mean_spread":  belief_system.mean_spread() if belief_system != null else 0.0,
		"belief_cache_valid":  belief_system.is_grid_valid() if belief_system != null else false,
		"hp":                  _state().hp if _state() != null else -1,
		"ammo":                _state().ammo if _state() != null else -1,
		"grenades":            _state().grenades if _state() != null else -1,
		"rocks":               _state().rocks if _state() != null else -1,
		"medicine":            _state().medicine_supply if _state() != null else -1,
	}

func get_recent_decisions(n: int = 5) -> Array:
	return decision_log.slice(maxi(0, decision_log.size() - n))
