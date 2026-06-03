class_name OvertakeCommandCenter
extends RefCounted

# ============================================================================
# OvertakeCommandCenter — factory that builds the MissionManager for the
# "overtake" mission type.
#
# Building data format (from WorldGenSystem.generate out_buildings):
#   { "id": int, "type": String, "center": Vector2i,
#     "access_tile": Vector2i, "bw": int, "bh": int }
#
# Objective mapping:
#   "command_center" → TYPE_CAPTURE_COMMAND   (required, pre-discovered)
#   "barracks"       → TYPE_DESTROY_BARRACKS  (optional, undiscovered)
#   "prison"         → TYPE_RESCUE_PRISONERS  (optional, undiscovered)
#   "armory"         → TYPE_SABOTAGE_ARMORY + TYPE_CAPTURE_ARMORY (optional, undiscovered)
#
# The command center starts STATE_DISCOVERED so the commander always has a
# primary objective.  Secondaries are STATE_UNDISCOVERED until operatives
# come within vision range and ResistanceCommandSystem files a BUILDING_FOUND
# report.
# ============================================================================

## Per-building-type meta: objective_type, required, reward, risk, obj_id.
## All objectives carry the same score (8.0) — the AI optimises by maximising
## the total score across ALL completed objectives, not by chasing a primary first.
## Armory gets two objectives (sabotage + capture) sharing the same building.
const OBJECTIVE_META: Dictionary = {
	# --- Original sites ---
	"command_center": {
		"type": MissionObjective.TYPE_CAPTURE_COMMAND,
		"required": true, "reward": 10.0, "risk": 8.0, "id": 0,
		"interaction_radius": 4,
	},
	"barracks": {
		"type": MissionObjective.TYPE_DESTROY_BARRACKS,
		"required": false, "reward": 7.0, "risk": 5.0, "id": 3,
		"interaction_radius": 3,
	},
	"prison": {
		"type": MissionObjective.TYPE_RESCUE_PRISONERS,
		"required": false, "reward": 7.0, "risk": 4.0, "id": 2,
		"interaction_radius": 3,
	},
	"armory": {
		"type": MissionObjective.TYPE_SABOTAGE_ARMORY,
		"required": false, "reward": 7.0, "risk": 5.0, "id": 1,
		"interaction_radius": 3,
	},
	# --- Extended sites (OccupationPlanner) ---
	"radio_tower": {
		"type": MissionObjective.TYPE_DESTROY_RADIO_TOWER,
		"required": false, "reward": 6.0, "risk": 3.0, "id": 4,
		"interaction_radius": 2,
	},
	"fuel_depot": {
		"type": MissionObjective.TYPE_SABOTAGE_FUEL_DEPOT,
		"required": false, "reward": 5.0, "risk": 3.0, "id": 5,
		"interaction_radius": 2,
	},
	"grain_silo": {
		"type": MissionObjective.TYPE_CAPTURE_GRAIN_SILO,
		"required": false, "reward": 5.0, "risk": 2.0, "id": 6,
		"interaction_radius": 2,
	},
	"power_station": {
		"type": MissionObjective.TYPE_SABOTAGE_POWER,
		"required": false, "reward": 6.0, "risk": 4.0, "id": 7,
		"interaction_radius": 3,
	},
	"motor_pool": {
		"type": MissionObjective.TYPE_DESTROY_MOTOR_POOL,
		"required": false, "reward": 5.0, "risk": 3.0, "id": 8,
		"interaction_radius": 2,
	},
	"detention_facility": {
		"type": MissionObjective.TYPE_LIBERATE_DETENTION,
		"required": false, "reward": 7.0, "risk": 4.0, "id": 9,
		"interaction_radius": 3,
	},
	"supply_cache": {
		"type": MissionObjective.TYPE_RAID_SUPPLY_CACHE,
		"required": false, "reward": 4.0, "risk": 2.0, "id": 10,
		"interaction_radius": 2,
	},
	"watchtower_post": {
		"type": MissionObjective.TYPE_DESTROY_WATCHTOWER,
		"required": false, "reward": 4.0, "risk": 2.0, "id": 11,
		"interaction_radius": 2,
	},
	"checkpoint": {
		"type": MissionObjective.TYPE_CLEAR_CHECKPOINT,
		"required": false, "reward": 4.0, "risk": 3.0, "id": 12,
		"interaction_radius": 2,
	},
	"safe_house": {
		"type": MissionObjective.TYPE_SECURE_SAFE_HOUSE,
		"required": false, "reward": 3.0, "risk": 1.0, "id": 13,
		"interaction_radius": 2,
	},
}


## Create and return a fully initialised MissionManager for an overtake mission.
## building_data — Array of building dicts produced by WorldGenSystem.
static func create_mission(building_data: Array) -> MissionManager:
	var mm := MissionManager.new()

	for b_obj in building_data:
		var b := b_obj as Dictionary
		if b == null:
			continue
		var btype: String = b.get("type", "")
		if not OBJECTIVE_META.has(btype):
			continue

		var meta: Dictionary = OBJECTIVE_META[btype] as Dictionary
		var center: Vector2i  = b.get("center",      Vector2i(-1, -1))
		var access: Vector2i  = b.get("access_tile",  Vector2i(-1, -1))

		# Primary objective
		var obj := MissionObjective.new()
		obj.objective_id      = int(meta["id"])
		obj.objective_type    = String(meta["type"])
		obj.building_type     = btype
		obj.building_id       = int(b.get("id", -1))
		obj.position          = center
		obj.access_tile       = access
		obj.required          = bool(meta["required"])
		obj.reward_value      = float(meta["reward"])
		obj.risk_value        = float(meta["risk"])
		obj.interaction_radius = int(meta["interaction_radius"])

		# Command center: always pre-discovered — resistance knows the primary target.
		# Secondaries are randomly split across three discovery tiers so each run
		# feels different in terms of what intel is available from the start:
		#   40 % — make_known  (resistance heard about it; location unknown)
		#   35 % — discover    (rough location known; must still reach it)
		#   25 % — undiscovered (no intel; operatives must stumble upon it)
		if btype == "command_center":
			obj.discover(0)
		else:
			var roll: float = randf()
			if roll < 0.40:
				obj.make_known(0)
			elif roll < 0.75:
				obj.discover(0)
			# else: leave as STATE_UNDISCOVERED (default)

		mm.add_objective(obj)

		# Armory also gets a CAPTURE objective sharing the same building.
		if btype == "armory":
			var cap_obj := MissionObjective.new()
			cap_obj.objective_id      = 10   # unique id, secondary slot
			cap_obj.objective_type    = MissionObjective.TYPE_CAPTURE_ARMORY
			cap_obj.building_type     = btype
			cap_obj.building_id       = int(b.get("id", -1))
			cap_obj.position          = center
			cap_obj.access_tile       = access
			cap_obj.required          = false
			cap_obj.reward_value      = 8.0
			cap_obj.risk_value        = 5.0
			cap_obj.interaction_radius = int(meta["interaction_radius"])
			mm.add_objective(cap_obj)

	return mm
