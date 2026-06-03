"""
balance_sweep.py — parameter sweep harness for Resistance 3D game balance.

Usage:
  python3 balance_sweep.py --apply=N      # patch game files with config N (0-3)
  python3 balance_sweep.py --restore      # restore original game files
  python3 balance_sweep.py --show         # print all configs
  python3 balance_sweep.py --analyze      # compare CSVs by config label
  python3 balance_sweep.py --combat-math  # print kill-time estimates for each config

Workflow:
  1. Run --apply=0  → gather bulk sim data → rename CSVs with label "cfg0_..."
  2. Run --apply=1  → gather bulk sim data → rename CSVs with label "cfg1_..."
  3. ...repeat for configs 2, 3...
  4. Run --restore  → back to original
  5. Run --analyze  → compare win rates per config

The script patches TWO files:
  • autoloads/Constants.gd      — HP, vision radius, hit chance, medicine supply
  • core/PatrolAgent.gd         — guard damage output in try_shoot()
  • core/ResistanceOperativeAgent.gd — takedown success rates
"""

import sys, re, shutil, os, csv, collections
from pathlib import Path

# ── Paths ─────────────────────────────────────────────────────────────────────

ROOT        = Path(__file__).parent
CONSTANTS   = ROOT / "autoloads/Constants.gd"
PATROL      = ROOT / "core/PatrolAgent.gd"
OPERATIVE   = ROOT / "core/ResistanceOperativeAgent.gd"
DATASET_DIR = ROOT / "datasets"

BAK_CONSTANTS  = ROOT / "autoloads/Constants.gd.balance_bak"
BAK_PATROL     = ROOT / "core/PatrolAgent.gd.balance_bak"
BAK_OPERATIVE  = ROOT / "core/ResistanceOperativeAgent.gd.balance_bak"

# ── Config definitions ─────────────────────────────────────────────────────────
# Rationale for each field:
#   player_max_hp         — operative HP pool (200 is very tanky vs 60 HP guards)
#   patrol_base_hp        — guard HP (assassin commander always 2×)
#   patrol_vision_radius  — guard normal-state detection range (tiles)
#   base_medicine         — number of heals the operative carries
#   combat_hit_chance     — operative base accuracy vs guards
#   guard_dmg_lo/hi       — guard damage per shot (try_shoot randi_range)
#   takedown_patrol       — silent kill success rate vs calm guard
#   takedown_curious      — vs investigating guard
#   takedown_return       — vs cautious-return guard
#
# Config 0 = exact current values (baseline).
# Config 1 = moderate rebalance (recommended starting point).
# Config 2 = hard — guards are a serious threat.
# Config 3 = very-hard — guard dominance test / upper bound.

CONFIGS = {
    0: {
        "label":                "baseline",
        "description":          "Current values — operatives heavily favoured (24% guard win)",
        "player_max_hp":        200,
        "patrol_base_hp":       60,
        "patrol_vision_radius": 5,
        "base_medicine":        3,
        "combat_hit_chance":    0.65,
        "guard_dmg_lo":         8,
        "guard_dmg_hi":         22,
        "takedown_patrol":      0.88,
        "takedown_curious":     0.70,
        "takedown_return":      0.65,
    },
    1: {
        "label":                "moderate",
        "description":          "Target ~35-40% guard win — reduced op HP, stronger guards",
        "player_max_hp":        150,
        "patrol_base_hp":       90,
        "patrol_vision_radius": 6,
        "base_medicine":        2,
        "combat_hit_chance":    0.60,
        "guard_dmg_lo":         12,
        "guard_dmg_hi":         28,
        "takedown_patrol":      0.75,
        "takedown_curious":     0.55,
        "takedown_return":      0.50,
    },
    2: {
        "label":                "hard",
        "description":          "Target ~45% guard win — guards are a real threat",
        "player_max_hp":        120,
        "patrol_base_hp":       100,
        "patrol_vision_radius": 7,
        "base_medicine":        2,
        "combat_hit_chance":    0.55,
        "guard_dmg_lo":         14,
        "guard_dmg_hi":         32,
        "takedown_patrol":      0.65,
        "takedown_curious":     0.45,
        "takedown_return":      0.38,
    },
    3: {
        "label":                "very-hard",
        "description":          "Upper bound — guard near-parity, operative very vulnerable",
        "player_max_hp":        100,
        "patrol_base_hp":       110,
        "patrol_vision_radius": 7,
        "base_medicine":        1,
        "combat_hit_chance":    0.50,
        "guard_dmg_lo":         16,
        "guard_dmg_hi":         36,
        "takedown_patrol":      0.55,
        "takedown_curious":     0.35,
        "takedown_return":      0.28,
    },
}

# ── Patch helpers ──────────────────────────────────────────────────────────────

def _patch_constants(cfg: dict) -> None:
    text = CONSTANTS.read_text()

    replacements = {
        r"(const PLAYER_MAX_HP\s*:\s*int\s*=\s*)\d+":
            lambda m: m.group(1) + str(cfg["player_max_hp"]),

        r"(const PATROL_BASE_HP\s*:\s*int\s*=\s*)\d+":
            lambda m: m.group(1) + str(cfg["patrol_base_hp"]),

        r"(const PATROL_VISION_RADIUS\s*:\s*int\s*=\s*)\d+":
            lambda m: m.group(1) + str(cfg["patrol_vision_radius"]),

        r"(const BASE_MEDICINE\s*:\s*int\s*=\s*)\d+":
            lambda m: m.group(1) + str(cfg["base_medicine"]),

        r"(const COMBAT_BASE_HIT_CHANCE\s*:\s*float\s*=\s*)[\d.]+":
            lambda m: m.group(1) + str(cfg["combat_hit_chance"]),
    }

    for pattern, repl in replacements.items():
        new_text = re.sub(pattern, repl, text)
        if new_text == text:
            print(f"  WARNING: pattern did not match — {pattern[:60]}")
        text = new_text

    CONSTANTS.write_text(text)


def _patch_patrol(cfg: dict) -> None:
    text = PATROL.read_text()

    # Guard damage: randi_range(8, 22) → randi_range(lo, hi)
    old = r"var dmg := randi_range\(\d+,\s*\d+\)"
    new = f"var dmg := randi_range({cfg['guard_dmg_lo']}, {cfg['guard_dmg_hi']})"
    new_text = re.sub(old, new, text)
    if new_text == text:
        print("  WARNING: guard damage pattern not matched in PatrolAgent.gd")
    PATROL.write_text(new_text)


def _patch_operative(cfg: dict) -> None:
    text = OPERATIVE.read_text()

    # Takedown chances by alert state — patch each named chance in the match block
    # The block looks like:
    #   "patrol":          chance = 0.88
    #   "curious":         chance = 0.70
    #   "cautious_return": chance = 0.65

    def _sub_chance(state: str, value: float, src: str) -> str:
        pattern = r'("' + re.escape(state) + r'"\s*:\s*chance\s*=\s*)[\d.]+'
        replacement = r'\g<1>' + str(value)
        result = re.sub(pattern, replacement, src)
        if result == src:
            print(f"  WARNING: takedown chance for '{state}' not matched in ResistanceOperativeAgent.gd")
        return result

    text = _sub_chance("patrol",          cfg["takedown_patrol"],  text)
    text = _sub_chance("curious",         cfg["takedown_curious"], text)
    text = _sub_chance("cautious_return", cfg["takedown_return"],  text)

    OPERATIVE.write_text(text)


def apply_config(n: int) -> None:
    if n not in CONFIGS:
        print(f"Unknown config {n}. Valid: {list(CONFIGS.keys())}")
        return

    cfg = CONFIGS[n]
    print(f"\nApplying config {n}: {cfg['label']}")
    print(f"  {cfg['description']}")

    # Back up originals only once (don't overwrite an existing backup)
    for src, bak in [(CONSTANTS, BAK_CONSTANTS), (PATROL, BAK_PATROL), (OPERATIVE, BAK_OPERATIVE)]:
        if not bak.exists():
            shutil.copy(src, bak)
            print(f"  Backed up {src.name} → {bak.name}")

    _patch_constants(cfg)
    print(f"  Constants.gd patched  (HP: op={cfg['player_max_hp']} guard={cfg['patrol_base_hp']}  "
          f"vision={cfg['patrol_vision_radius']}  medicine={cfg['base_medicine']}  "
          f"hit_chance={cfg['combat_hit_chance']})")

    _patch_patrol(cfg)
    print(f"  PatrolAgent.gd patched  (guard dmg: {cfg['guard_dmg_lo']}-{cfg['guard_dmg_hi']})")

    _patch_operative(cfg)
    print(f"  ResistanceOperativeAgent.gd patched  "
          f"(takedown: patrol={cfg['takedown_patrol']}  "
          f"curious={cfg['takedown_curious']}  return={cfg['takedown_return']})")

    print(f"\n  ✓ Config {n} active. Run bulk simulations in Godot.")
    print(f"  Label your output CSVs with 'cfg{n}_' prefix for --analyze to work.")
    print(f"  When done: python3 balance_sweep.py --apply={n+1}  (or --restore)")


def restore() -> None:
    restored = False
    for src, bak in [(CONSTANTS, BAK_CONSTANTS), (PATROL, BAK_PATROL), (OPERATIVE, BAK_OPERATIVE)]:
        if bak.exists():
            shutil.copy(bak, src)
            bak.unlink()
            print(f"  Restored {src.name}")
            restored = True
    if not restored:
        print("  No backups found — files unchanged.")
    else:
        print("\n  ✓ Original files restored.")


def show_configs() -> None:
    heal_hp = 20 + 1 * 3  # medicine=1 skill → 23 HP per heal (base operative skill level)
    print("\n── Balance config comparison ────────────────────────────────────────\n")
    header = f"{'N':<3} {'Label':<12} {'Op HP':>6} {'Eff HP':>7} {'Grd HP':>7} "
    header += f"{'Vision':>7} {'Med':>4} {'Hit%':>5} {'Grd Dmg':>8} {'TD%ptr':>7}"
    print(header)
    print("─" * len(header))
    for n, cfg in CONFIGS.items():
        eff_hp = cfg["player_max_hp"] + cfg["base_medicine"] * heal_hp
        mid_dmg = f"{cfg['guard_dmg_lo']}-{cfg['guard_dmg_hi']}"
        print(f"{n:<3} {cfg['label']:<12} "
              f"{cfg['player_max_hp']:>6} {eff_hp:>7} {cfg['patrol_base_hp']:>7} "
              f"{cfg['patrol_vision_radius']:>7} {cfg['base_medicine']:>4} "
              f"{cfg['combat_hit_chance']:>5.2f} {mid_dmg:>8} {cfg['takedown_patrol']:>7.0%}")
    print("\nEffective HP includes base medicine heals at skill-1 (23 HP each).")
    print("Grd HP for commander is always 2× PATROL_BASE_HP.")


def combat_math() -> None:
    """Print estimated shots-to-kill for each config."""
    print("\n── Combat math estimates ─────────────────────────────────────────────\n")
    heal_hp = 23   # approximate per-heal at skill 1
    for n, cfg in CONFIGS.items():
        op_hp   = cfg["player_max_hp"] + cfg["base_medicine"] * heal_hp
        grd_hp  = cfg["patrol_base_hp"]
        grd_avg_dmg = (cfg["guard_dmg_lo"] + cfg["guard_dmg_hi"]) / 2.0
        op_avg_dmg  = (15 + 30) / 2.0  # operative shoot: randi_range(15, 30)

        # Shots to kill (using average damage × hit chance)
        # Guard kills operative: guard_avg_dmg * guard_hit_chance ≈ avg_dmg * 0.45 (range 4 tile, no cover)
        guard_eff_dmg = grd_avg_dmg * 0.45   # approximate at medium range
        op_eff_dmg    = op_avg_dmg * cfg["combat_hit_chance"]

        shots_to_kill_op  = op_hp / guard_eff_dmg if guard_eff_dmg > 0 else 999
        shots_to_kill_grd = grd_hp / op_eff_dmg  if op_eff_dmg > 0 else 999

        # HP ratio
        hp_ratio = op_hp / grd_hp

        print(f"Config {n} ({cfg['label']}):")
        print(f"  Operative effective HP: {op_hp}  Guard HP: {grd_hp}  Ratio: {hp_ratio:.1f}:1")
        print(f"  Guard effective DPS vs op: {guard_eff_dmg:.1f}/shot  "
              f"→ ~{shots_to_kill_op:.1f} guard shots to kill operative")
        print(f"  Operative effective DPS vs guard: {op_eff_dmg:.1f}/shot  "
              f"→ ~{shots_to_kill_grd:.1f} op shots to kill guard")
        print()


def analyze() -> None:
    """Read all CSVs in datasets/, group by cfg prefix, compute win rates."""
    all_files = list(DATASET_DIR.glob("*.csv"))
    if not all_files:
        print("No CSV files found in datasets/")
        return

    # Separate cfg-labeled files from unlabeled ones
    labeled   = [f for f in all_files if re.match(r"cfg\d+_", f.name)]
    unlabeled = [f for f in all_files if f not in labeled]

    groups: dict = collections.defaultdict(list)
    for f in labeled:
        m = re.match(r"(cfg\d+)_", f.name)
        if m:
            groups[m.group(1)].append(f)
    if unlabeled:
        groups["(unlabeled)"].extend(unlabeled)

    print("\n── Balance sweep analysis ────────────────────────────────────────────\n")

    for grp_key in sorted(groups.keys()):
        files = groups[grp_key]
        rows: list = []
        for f in files:
            # Only load guard_*.csv
            if not f.name.startswith("guard_") and "guard" not in f.name:
                continue
            with open(f) as fh:
                rows.extend(list(csv.DictReader(fh)))

        if not rows:
            continue

        total = len(rows)
        outcomes = collections.Counter(r["outcome"] for r in rows)
        gw  = outcomes.get("guard_win",  0)
        gl  = outcomes.get("guard_loss", 0)
        to  = outcomes.get("timeout",    0)

        print(f"  Config group: {grp_key}  ({len(files)} files, {total} rows)")
        print(f"    guard_win:  {gw:>7} ({100*gw/total:.1f}%)")
        print(f"    guard_loss: {gl:>7} ({100*gl/total:.1f}%)")
        print(f"    timeout:    {to:>7} ({100*to/total:.1f}%)")

        # Per-mission breakdown
        missions = collections.Counter(r["mission_type"] for r in rows)
        for m in sorted(missions.keys()):
            sub  = [r for r in rows if r["mission_type"] == m]
            wins = sum(1 for r in sub if r["outcome"] == "guard_win")
            print(f"      {m:<14}: {100*wins/len(sub):>5.1f}% guard_win  (n={len(sub)})")
        print()


# ── CLI ────────────────────────────────────────────────────────────────────────

if __name__ == "__main__":
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        sys.exit(0)

    for arg in args:
        if arg.startswith("--apply="):
            n = int(arg.split("=", 1)[1])
            apply_config(n)
        elif arg == "--restore":
            restore()
        elif arg == "--show":
            show_configs()
        elif arg == "--analyze":
            analyze()
        elif arg == "--combat-math":
            combat_math()
        else:
            print(f"Unknown argument: {arg}")
            print("Run without arguments for usage.")
