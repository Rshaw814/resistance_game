extends SceneTree

## Headless gym runner.
##
## Usage:
##   godot --headless --path /path/to/resistance_3d --script gyms/run_gyms.gd
##   godot --headless --path /path/to/resistance_3d --script gyms/run_gyms.gd -- --gym HideGym --episodes 500
##   godot --headless --path /path/to/resistance_3d --script gyms/run_gyms.gd -- --gym all --episodes 200
##
## Available --gym values: HideGym, SearchGym, CoverTraversalGym,
##                         ObjectiveDiscoveryGym, RoomClearingGym, all

# ---------------------------------------------------------------------------
# Preload all gym scripts in dependency order.
# Required in headless mode: class_name registry is not auto-populated
# from the filesystem without a prior editor import pass.
# Loading in this order ensures each class is registered before any
# script that extends or references it is parsed.
# ---------------------------------------------------------------------------

const _BeliefMap     = preload("res://gyms/BeliefMap.gd")
const _GymWorld      = preload("res://gyms/GymWorld.gd")
const _GymActor      = preload("res://gyms/GymActor.gd")
const _GymBase       = preload("res://gyms/GymBase.gd")
const _BeliefLogger  = preload("res://gyms/BeliefLogger.gd")
const _Exporter      = preload("res://gyms/TrainingDatasetExporter.gd")
const _HideGym       = preload("res://gyms/HideGym.gd")
const _SearchGym     = preload("res://gyms/SearchGym.gd")
const _CoverGym      = preload("res://gyms/CoverTraversalGym.gd")
const _ObjGym        = preload("res://gyms/ObjectiveDiscoveryGym.gd")
const _RoomGym       = preload("res://gyms/RoomClearingGym.gd")

# ---------------------------------------------------------------------------
# Defaults (overridden by CLI args)
# ---------------------------------------------------------------------------

const DEFAULT_GYM      := "HideGym"
const DEFAULT_EPISODES := 300
const PRINT_EVERY      := 50

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

func _init() -> void:
	var args     := _parse_args()
	var gym_name : String = str(args.get("gym",      DEFAULT_GYM))
	var episodes : int    = int(args.get("episodes", str(DEFAULT_EPISODES)))

	print("=".repeat(60))
	print("Resistance 3D — Gym Runner")
	print("gym=%s  episodes=%d" % [gym_name, episodes])
	print("=".repeat(60))

	if gym_name == "all":
		_run_gym("HideGym",               episodes)
		_run_gym("SearchGym",             episodes)
		_run_gym("CoverTraversalGym",     episodes)
		_run_gym("ObjectiveDiscoveryGym", episodes)
		_run_gym("RoomClearingGym",       episodes)
	else:
		_run_gym(gym_name, episodes)

	print("\nDone. CSV files written to res://datasets/gyms/")
	quit()


# ---------------------------------------------------------------------------
# Run one gym type for N episodes
# ---------------------------------------------------------------------------

func _run_gym(gym_name: String, episodes: int) -> void:
	print("\n--- %s  (%d episodes) ---" % [gym_name, episodes])

	var gym = _make_gym(gym_name)
	if gym == null:
		push_error("Unknown gym: %s" % gym_name)
		return

	var logger   = _BeliefLogger.new()
	var exporter = _Exporter.new()

	exporter.gym_name      = gym_name
	exporter.output_format = _Exporter.Format.BEHAVIOR_CLONE
	exporter.success_only  = false
	exporter.min_episodes  = 1

	gym.attach_logger(logger)
	gym.attach_exporter(exporter)

	var successes   := 0
	var failures    := 0
	var timeouts    := 0
	var total_ticks := 0

	for i in range(episodes):
		logger.begin_episode(i, gym_name, i * 7919)
		gym.reset(i * 7919)

		while not gym.is_finished():
			gym.step()

		exporter.attach_belief_frames(logger.get_frames())
		logger.flush()

		match gym.result:
			"success": successes += 1
			"failed":  failures  += 1
			_:         timeouts  += 1
		total_ticks += gym.tick

		if (i + 1) % PRINT_EVERY == 0 or i == episodes - 1:
			var pct := 100.0 * float(successes) / float(i + 1)
			print("  ep %4d/%d  success=%.1f%%  fail=%d  timeout=%d  avg_ticks=%.0f" % [
				i + 1, episodes, pct, failures, timeouts,
				float(total_ticks) / float(i + 1)])

	var path = exporter.flush(gym_name.to_lower())
	if path != "":
		var stats = exporter.get_stats()
		print("  -> %s" % path)
		print("  success_rate=%.1f%%  total_ep=%d" % [
			float(stats.get("success_rate", 0.0)) * 100.0,
			int(stats.get("total_episodes", 0))])
	else:
		print("  WARNING: no output written (0 successful episodes?)")


# ---------------------------------------------------------------------------
# Factory — uses preloaded script consts, no bare class name refs
# ---------------------------------------------------------------------------

func _make_gym(name: String):
	match name:
		"HideGym":
			var g = _HideGym.new()
			g.max_ticks   = 200
			g.guard_count = 2
			return g
		"SearchGym":
			var g = _SearchGym.new()
			g.max_ticks   = 150
			g.guard_count = 3
			return g
		"CoverTraversalGym":
			var g = _CoverGym.new()
			g.max_ticks   = 250
			g.guard_count = 2
			return g
		"ObjectiveDiscoveryGym":
			var g = _ObjGym.new()
			g.max_ticks   = 300
			g.guard_count = 3
			return g
		"RoomClearingGym":
			var g = _RoomGym.new()
			g.max_ticks       = 250
			g.guard_count     = 2
			g.operative_count = 1
			return g
	return null


# ---------------------------------------------------------------------------
# CLI arg parser
# ---------------------------------------------------------------------------

func _parse_args() -> Dictionary:
	var out: Dictionary = {}
	var args := OS.get_cmdline_user_args()
	var i := 0
	while i < args.size():
		var token: String = args[i]
		if token.begins_with("--") and i + 1 < args.size():
			out[token.trim_prefix("--")] = args[i + 1]
			i += 2
		else:
			i += 1
	return out
