class_name Tile
extends RefCounted

var x: int
var y: int
var terrain: String = "open"
var height:  float  = 0.0   # world-gen terrain height (0 = flat); scaled to metres by Constants.HILL_SCALE
var base_level: int = 0         # 0=none 1=hideout 2+=base
var stories: int = 1            # building height (1=single-story, 2=two-story, etc.)
var occupied_by_patrol: bool = false
var resistance_contact: bool = false
var contact_looted: bool = false
var noise_level: int = 0        # current tick noise accumulation

func _init(gx: int, gy: int, t: String = "open") -> void:
	x = gx
	y = gy
	terrain = t

func is_passable() -> bool:
	return terrain not in ["building", "wall", "armory", "barracks", "prison",
		"fence", "watchtower", "warehouse", "container",
		"radio_mast", "silo",
		"town_hall", "church", "police", "clinic", "bar"]

func los_opacity() -> float:
	return Constants.LOS_OPACITY.get(terrain, 0.0)

func cover_value() -> float:
	return Constants.COVER_VALUES.get(terrain, 0.0)
