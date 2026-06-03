class_name WeaponDef
extends RefCounted

## Describes all gameplay stats for one weapon type.
## Accessed by name through WeaponDef.WEAPONS["rifle"] etc.

var id:             String
var display_name:   String
var damage_min:     int
var damage_max:     int
var shoot_cooldown: float  # seconds between shots
var range_tiles:    float  # effective range; damage falls off beyond this
var pellets:        int    # simultaneous raycasts per shot (shotgun = 5)
var spread_rad:     float  # half-angle cone for each pellet (radians)
var move_acc_mult:  float  # multiplied onto movement accuracy (>1 = forgives moving)
var move_speed_mult: float  # multiplied onto player move_speed() when equipped
var ads_acc_mult:   float  # accuracy multiplier while ADS
var ads_speed_mult: float  # movement speed multiplier while ADS


# ---- Weapon table ------------------------------------------------------------

static var WEAPONS: Dictionary = {
	"pistol":  _make("pistol",  "Pistol",
		10, 18,         # damage
		0.10,           # cooldown — fires twice as fast as rifle
		12.0,           # effective range (tiles)
		1, 0.0,         # pellets, spread
		1.20,           # move_acc_mult — forgiving to shoot on the move
		1.08,           # move_speed_mult — lighter, faster
		1.30,           # ads_acc_mult
		0.60),          # ads_speed_mult — less slowdown when aiming

	"rifle":   _make("rifle",   "Rifle",
		15, 30,         # damage
		0.20,           # cooldown
		40.0,           # long effective range
		1, 0.0,         # single pellet, no spread
		1.00,           # standard movement accuracy
		1.00,           # standard speed
		1.50,           # best ADS accuracy bonus
		0.40),          # standard ADS slowdown

	"shotgun": _make("shotgun", "Shotgun",
		12, 22,         # damage per pellet (× 5 pellets = 60–110 total at close range)
		0.65,           # slow cooldown
		8.0,            # very short effective range
		5, 0.12,        # 5 pellets, wide spread cone (≈7°)
		0.85,           # harder to aim while moving
		0.93,           # heavier weapon — slightly slower
		1.10,           # minimal ADS benefit (it's a shotgun)
		0.50),          # moderate ADS slowdown
}


static func _make(
		p_id: String, p_name: String,
		p_dmin: int, p_dmax: int,
		p_cd: float, p_range: float,
		p_pellets: int, p_spread: float,
		p_move_acc: float, p_move_spd: float,
		p_ads_acc: float, p_ads_spd: float) -> WeaponDef:
	var w                := WeaponDef.new()
	w.id                 = p_id
	w.display_name       = p_name
	w.damage_min         = p_dmin
	w.damage_max         = p_dmax
	w.shoot_cooldown     = p_cd
	w.range_tiles        = p_range
	w.pellets            = p_pellets
	w.spread_rad         = p_spread
	w.move_acc_mult      = p_move_acc
	w.move_speed_mult    = p_move_spd
	w.ads_acc_mult       = p_ads_acc
	w.ads_speed_mult     = p_ads_spd
	return w
