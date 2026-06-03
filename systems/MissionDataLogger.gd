class_name MissionDataLogger
extends RefCounted

# ============================================================================
# MissionDataLogger — per-tick mission state logging for ML training.
#
# One row is written per simulation tick during a bulk run.
# Reads TRUE state from MissionManager and EnemyReadinessSystem — it is
# intentionally allowed to bypass the information-boundary constraint that
# applies to ResistanceCommanderAI.
#
# Output: mission_<label>_<timestamp>.csv
# Columns: see COLUMNS constant below.
# ============================================================================

const COLUMNS: Array = [
	"run_id", "tick", "mission_type", "mission_phase",
	# Enemy readiness (true state)
	"readiness", "readiness_tier", "readiness_last_reason",
	# Objective outcomes (true state)
	"command_center_captured", "barracks_destroyed", "reinforcement_disabled",
	"prison_rescued", "operatives_freed", "armory_destroyed", "armory_captured",
	"enemy_weapon_modifier", "resistance_weapon_modifier",
	# Objective counts
	"completed_objectives_n", "discovered_objectives_n", "active_objectives_n",
	# Force sizes (alive counts from true game state)
	"guards_alive", "resistance_alive",
	# Retroactive
	"result",
]

const MAX_RECORDS: int = 400_000

# ---- Buffer -----------------------------------------------------------------
var _buffer:   Array = []
var _run_start: int  = 0
var _dropped:  int   = 0

# ---- Run metadata -----------------------------------------------------------
var _current_run:  int    = 0
var _mission_type: String = ""


# =============================================================================
# Run lifecycle
# =============================================================================

func begin_run(run_id: int, mission_type: String) -> void:
	_current_run  = run_id
	_mission_type = mission_type
	_run_start    = _buffer.size()


## Retroactively fill the result column for every row in this run.
func end_run(result: String) -> void:
	for i in range(_run_start, _buffer.size()):
		(_buffer[i] as Dictionary)["result"] = result


# =============================================================================
# Per-tick capture
# =============================================================================

## Capture one tick of mission state.
## mm and rs may be null (for missions that don't have MissionManager or
## EnemyReadinessSystem set up — rows are still written with defaults).
func capture_tick(tick: int,
		mm: MissionManager,
		rs: EnemyReadinessSystem,
		alive_guards: int,
		alive_operatives: int) -> void:
	if _buffer.size() >= MAX_RECORDS:
		_dropped += 1
		return

	var ms := mm.get_log_state() if mm != null else {}
	var rs_state := rs.get_log_state() if rs != null else {}

	_buffer.append({
		"run_id":                   _current_run,
		"tick":                     tick,
		"mission_type":             _mission_type,
		"mission_phase":            ms.get("phase", ""),
		"readiness":                rs_state.get("readiness", 0.0),
		"readiness_tier":           rs_state.get("tier", "relaxed"),
		"readiness_last_reason":    rs_state.get("last_reason", ""),
		"command_center_captured":  ms.get("command_center_captured",  0),
		"barracks_destroyed":       ms.get("barracks_destroyed",       0),
		"reinforcement_disabled":   ms.get("reinforcement_disabled",   0),
		"prison_rescued":           ms.get("prison_rescued",           0),
		"operatives_freed":         ms.get("operatives_freed",         0),
		"armory_destroyed":         ms.get("armory_destroyed",         0),
		"armory_captured":          ms.get("armory_captured",          0),
		"enemy_weapon_modifier":    ms.get("enemy_weapon_modifier",    1.0),
		"resistance_weapon_modifier": ms.get("resistance_weapon_modifier", 1.0),
		"completed_objectives_n":   ms.get("completed_objectives_n",   0),
		"discovered_objectives_n":  ms.get("discovered_objectives_n",  0),
		"active_objectives_n":      ms.get("active_objectives_n",      0),
		"guards_alive":             alive_guards,
		"resistance_alive":         alive_operatives,
		"result":                   "",   # filled by end_run
	})


# =============================================================================
# Dataset output
# =============================================================================

## Records accumulated since the last flush.
func record_count() -> int:
	return _buffer.size()


## Write buffered rows to a timestamped CSV.
## Returns the path written (or "" on failure / empty buffer).
func flush_dataset(label: String = "") -> String:
	if _buffer.is_empty():
		return ""

	if _dropped > 0:
		push_warning("MissionDataLogger: %d records dropped" % _dropped)

	var dir_path := ProjectSettings.globalize_path("res://datasets")
	DirAccess.make_dir_recursive_absolute(dir_path)

	var dt     := Time.get_datetime_dict_from_system()
	var ts_str := "%04d%02d%02d_%02d%02d%02d" % [
		dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]
	var tag    := ("_" + label.replace(" ", "_")) if label != "" else ""
	var path   := "%s/mission%s_%s.csv" % [dir_path, tag, ts_str]

	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("MissionDataLogger: cannot write %s" % path)
		return ""

	file.store_line(",".join(COLUMNS))
	for row in _buffer:
		var vals: Array = []
		for col in COLUMNS:
			vals.append(str((row as Dictionary).get(col, "")))
		file.store_line(",".join(vals))
	file.close()

	print("MissionDataLogger: %d rows → %s" % [_buffer.size(), path])
	_buffer.clear()
	_dropped = 0
	return path
