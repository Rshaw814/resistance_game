extends SceneTree

# Headless map dumper.  Run with:
#   Godot --headless --path <project> -s tools/dump_map.gd -- <archetype>
# Prints a downsampled ASCII map of the generated world to stdout.

const GLYPH := {
	"open": ".", "field": ",", "forest": "T", "dirt": "-",
	"road": "#", "alley": ":", "market": "m", "concrete": "+",
	"building": "B", "warehouse": "W", "armory": "A", "barracks": "K",
	"prison": "P", "container": "c", "fence": "f", "watchtower": "t",
	"sandbag": "s", "silo": "O", "radio_mast": "I", "wall": "X", "rubble": "r",
	"town_hall": "H", "church": "†", "police": "Q", "clinic": "Y",
	"avenue": "=",
}

func _init() -> void:
	# Let autoloads finish registering before we touch them.
	await process_frame
	var args := OS.get_cmdline_user_args()
	var archetype: String = args[0] if args.size() > 0 else "region"

	var GameWorld = root.get_node("/root/GameWorld")

	GameWorld.world_archetype = archetype
	GameWorld.generate()

	var w: int = GameWorld.width
	var h: int = GameWorld.height
	print("=== %s  (%dx%d)  buildings=%d  patrols=%d  civilians=%d ===" % [
		archetype, w, h, GameWorld.buildings.size(), GameWorld.patrols.size(),
		GameWorld.civilians.size()])

	# Downsample to fit ~96 cols wide max (each cell = most common glyph in block)
	var step: int = maxi(1, int(ceil(float(w) / 96.0)))
	var hmin: float = INF
	var hmax: float = -INF

	for by in range(0, h, step):
		var line := ""
		for bx in range(0, w, step):
			var counts := {}
			for dy in range(step):
				for dx in range(step):
					var tx: int = bx + dx
					var ty: int = by + dy
					if tx >= w or ty >= h:
						continue
					var t = GameWorld.world[ty][tx] as Tile
					var g: String = GLYPH.get(t.terrain, "?")
					counts[g] = int(counts.get(g, 0)) + 1
					hmin = minf(hmin, t.height)
					hmax = maxf(hmax, t.height)
			# pick most common non-open glyph if present, else most common
			var best_g := "."
			var best_n := -1
			for g in counts:
				var n: int = counts[g]
				# bias toward structures over ground
				var score: int = n + (100 if g not in [".", ",", "-", "+", ":"] else 0)
				if score > best_n:
					best_n = score
					best_g = g
			line += best_g
		print(line)

	print("--- terrain height range: %.2f .. %.2f units ---" % [hmin, hmax])

	# Phase A developed-footprint mask (region only).
	if archetype == "region":
		var rg = root.get_node("/root/WorldGenRegion")
		if rg != null and rg._developed.size() == h:
			print("--- developed footprint (# = city/suburb, . = rural) ---")
			for by in range(0, h, step):
				var ml := ""
				for bx in range(0, w, step):
					var dev_n := 0; var tot := 0
					for dy in range(step):
						for dx in range(step):
							var tx: int = bx + dx; var ty: int = by + dy
							if tx >= w or ty >= h: continue
							tot += 1
							if rg._developed[ty][tx]: dev_n += 1
					ml += "#" if dev_n * 2 >= tot else "."
				print(ml)

	# Building manifest
	print("--- buildings ---")
	for b_obj in GameWorld.buildings:
		var b := b_obj as Dictionary
		print("  %s @ %s" % [b.get("type", "?"), str(b.get("center", Vector2i()))])

	quit()
