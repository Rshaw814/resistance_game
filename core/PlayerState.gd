class_name PlayerState
extends RefCounted

# Position
var x: int = 1
var y: int = 1

# Health
var hp: int = Constants.PLAYER_MAX_HP
var max_hp: int = Constants.PLAYER_MAX_HP
var wound_level: int = 0  # 0=none 1=light 2=serious 3=critical

# Real-time stamina (replaces 2D AP)
var stamina: float = Constants.PLAYER_MAX_STAMINA
var max_stamina: float = Constants.PLAYER_MAX_STAMINA

# Cooldowns: action_name -> seconds_remaining (decremented by delta each frame)
var cooldowns: Dictionary = {}

# Resources
var ammo: int = Constants.BASE_AMMO
var grenades: int = Constants.BASE_GRENADES
var medicine_supply: int = Constants.BASE_MEDICINE
var rocks: int = 4
var resources: int = 0

# Skills (1–10)
var stealth: int = 1
var combat: int = 1
var medicine: int = 1
var command_skill: int = 1
var skill_xp: Dictionary = {
	"stealth": 0, "combat": 0, "medicine": 0, "command_skill": 0
}

# Intel
var knowledge: KnowledgeBase = KnowledgeBase.new()

# State flags
var has_intel: bool = false
var is_in_combat: bool = false
var is_sprinting: bool = false
var is_crouching: bool = false
var is_aiming: bool = false   # ADS (aim-down-sights) — set by Player3D each frame
var current_patrol_target = null  # PatrolAgent ref when in combat

# Weapon — set by Main.gd when the player switches; drives cooldown, damage, HUD.
var equipped_weapon:   String = "rifle"
var weapon_speed_mult: float  = 1.0   # set from WeaponDef.move_speed_mult

# Cover state — set by Main.gd
var is_in_cover: bool = false           # hugging an adjacent solid wall
var cover_wall_pos: Vector2i = Vector2i(-1, -1)  # absolute tile of the wall
var is_peeking: bool = false            # leaning out from cover (visible but partial cover)

# Fog-of-war: like a civilian, an operative (including the player) BLENDS IN by
# default — merely being seen doesn't mark them as a threat. Overt acts (firing,
# a takedown seen, entering a restricted zone) set this true. Applies identically
# to every operative; there is no privileged "main character".
var is_suspect: bool = false

func move_speed() -> float:
	var base = Constants.PLAYER_MOVE_SPEED
	var mult = Constants.WOUND_SPEED_MULT[clampi(wound_level, 0, 3)]
	if is_sprinting:
		mult *= 1.6
	return base * mult * weapon_speed_mult

func is_action_ready(action: String) -> bool:
	return not cooldowns.has(action) or cooldowns[action] <= 0.0

func trigger_cooldown(action: String) -> void:
	var cd = Constants.ACTION_COOLDOWNS.get(action, 1.0)
	cooldowns[action] = cd

func update_cooldowns(delta: float) -> void:
	for key in cooldowns.keys():
		cooldowns[key] = maxf(0.0, cooldowns[key] - delta)

func regen_stamina(delta: float) -> void:
	var rate = Constants.PLAYER_STAMINA_REGEN_MOVE if is_sprinting else Constants.PLAYER_STAMINA_REGEN
	if is_sprinting:
		stamina = maxf(0.0, stamina - Constants.STAMINA_COSTS["sprint"] * delta)
	else:
		stamina = minf(max_stamina, stamina + rate * delta)

func take_damage(amount: int) -> void:
	hp = maxi(0, hp - amount)
	_update_wound_level()

func heal(amount: int) -> void:
	hp = mini(max_hp, hp + amount)
	_update_wound_level()

func _update_wound_level() -> void:
	var pct = float(hp) / float(max_hp)
	if pct > 0.75:
		wound_level = 0
	elif pct > 0.50:
		wound_level = 1
	elif pct > 0.25:
		wound_level = 2
	else:
		wound_level = 3

func is_alive() -> bool:
	return hp > 0

func award_xp(skill: String, amount: int) -> void:
	if not skill_xp.has(skill):
		return
	skill_xp[skill] += amount
	while skill_xp[skill] >= Constants.SKILL_XP_PER_LEVEL:
		var current_level = get(skill)
		if current_level < 10:
			set(skill, current_level + 1)
			skill_xp[skill] -= Constants.SKILL_XP_PER_LEVEL
		else:
			skill_xp[skill] = 0
			break
