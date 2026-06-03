#!/usr/bin/env python3
"""
apply_models.py — activate or revert trained models for the resistance_3d game.

Trained models live in  datasets/models/  (written by train_*.py scripts).
The game reads ML models from  active_models/  (committed-to separately).

Running this script copies chosen model files into active_models/ so the game
uses them on the next launch.  Use --revert to remove them and fall back to
the hand-crafted logic entirely.

Model groups
------------
  operative   action_tree + outcome_tree   → ResistanceOperativeAgent
  commander   resistance_strategy_tree     → ResistanceCommanderAI
  squad       resistance_squad_tree        → ResistanceSquadLeaderAI
  guard       guard_action_tree + guard_outcome_tree  → PatrolAgent

Usage
-----
    python apply_models.py                       # apply all 4 groups
    python apply_models.py operative             # apply only operative models
    python apply_models.py commander squad       # apply commander + squad
    python apply_models.py --revert              # remove all active models
    python apply_models.py --revert operative    # remove only operative models
    python apply_models.py --status              # show which models are active
    python apply_models.py --dry-run             # preview without changing anything
"""

import argparse
import os
import shutil
import sys

HERE       = os.path.dirname(os.path.abspath(__file__))
SOURCE_DIR = os.path.join(HERE, "datasets", "models")
ACTIVE_DIR = os.path.join(HERE, "active_models")

# ---------------------------------------------------------------------------
# Model group definitions
# Each entry lists exactly the files that group needs in active_models/.
# Shared files (e.g. resistance_cmd_encoders.json) appear in multiple groups
# and are only removed on revert when NO other group still needs them active.
# ---------------------------------------------------------------------------
MODEL_GROUPS = {
    "operative": {
        "files": [
            "action_tree.json",
            "outcome_tree.json",
            "encoders.json",
            "meta.json",
        ],
        "wires_into": "ResistanceOperativeAgent — action selection + outcome prediction",
    },
    "commander": {
        "files": [
            "resistance_strategy_tree.json",
            "resistance_cmd_encoders.json",
            "resistance_cmd_meta.json",
        ],
        "wires_into": "ResistanceCommanderAI — strategy score biasing",
    },
    "squad": {
        "files": [
            "resistance_squad_tree.json",
            "resistance_cmd_encoders.json",   # shared with commander
        ],
        "wires_into": "ResistanceSquadLeaderAI — task assignment per operative slot",
    },
    "guard": {
        "files": [
            "guard_action_tree.json",
            "guard_outcome_tree.json",
            "guard_encoders.json",
            "guard_meta.json",
        ],
        "wires_into": "PatrolAgent — guard action scoring",
    },
}

ALL_GROUPS = list(MODEL_GROUPS.keys())


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def ensure_active_dir() -> None:
    os.makedirs(ACTIVE_DIR, exist_ok=True)


def _file_status(fname: str) -> str:
    """Return a human-readable status string for one file."""
    src  = os.path.join(SOURCE_DIR, fname)
    dest = os.path.join(ACTIVE_DIR,  fname)
    src_exists  = os.path.exists(src)
    dest_exists = os.path.exists(dest)

    if not src_exists and not dest_exists:
        return "no source, not active"
    if not src_exists:
        return "ACTIVE (source removed — stale)"
    if not dest_exists:
        return "inactive"

    src_mt  = os.path.getmtime(src)
    dest_mt = os.path.getmtime(dest)
    if abs(src_mt - dest_mt) < 2:
        return "ACTIVE ✓ (up to date)"
    elif src_mt > dest_mt:
        return "ACTIVE ⚠  (source is newer — re-apply to update)"
    return "ACTIVE ✓"


def print_status() -> None:
    print("\n── Model status ─────────────────────────────────────────────────\n")
    for group, info in MODEL_GROUPS.items():
        print(f"  [{group}]  {info['wires_into']}")
        for fname in info["files"]:
            status = _file_status(fname)
            marker = "●" if status.startswith("ACTIVE") else "○"
            print(f"    {marker}  {fname:<44}  {status}")
        print()
    print(f"  Source :  {SOURCE_DIR}")
    print(f"  Active :  {ACTIVE_DIR}\n")


def apply_group(group: str, dry_run: bool = False) -> None:
    info = MODEL_GROUPS[group]
    print(f"\n  Applying [{group}]")
    any_missing = False
    for fname in info["files"]:
        src  = os.path.join(SOURCE_DIR, fname)
        dest = os.path.join(ACTIVE_DIR,  fname)
        if not os.path.exists(src):
            print(f"    ⚠  MISSING  {fname}  — run the training script first")
            any_missing = True
            continue
        size = os.path.getsize(src)
        if not dry_run:
            shutil.copy2(src, dest)
        print(f"    ✓  {fname}  ({size:,} bytes)")
    if any_missing:
        print(f"    Some files were missing — {group} may not be fully active.")


def revert_group(group: str, dry_run: bool = False) -> None:
    info = MODEL_GROUPS[group]
    # Collect files shared with OTHER groups that have active files
    protected: set = set()
    for g, inf in MODEL_GROUPS.items():
        if g == group:
            continue
        for f in inf["files"]:
            if os.path.exists(os.path.join(ACTIVE_DIR, f)):
                protected.add(f)

    print(f"\n  Reverting [{group}]")
    for fname in info["files"]:
        dest = os.path.join(ACTIVE_DIR, fname)
        if fname in protected:
            print(f"    ·  {fname}  (shared with another active group — kept)")
            continue
        if os.path.exists(dest):
            if not dry_run:
                os.remove(dest)
            print(f"    ✗  {fname}  removed")
        else:
            print(f"    ○  {fname}  not active")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> None:
    parser = argparse.ArgumentParser(
        description="Apply or revert trained ML models for resistance_3d.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument(
        "groups", nargs="*", default=ALL_GROUPS,
        metavar="GROUP",
        help=(f"Model group(s) to apply or revert "
              f"({', '.join(ALL_GROUPS)}). Default: all."),
    )
    parser.add_argument(
        "--revert", action="store_true",
        help="Remove active model files to fall back to hand-crafted logic.",
    )
    parser.add_argument(
        "--status", action="store_true",
        help="Show which models are currently active, then exit.",
    )
    parser.add_argument(
        "--dry-run", action="store_true",
        help="Preview what would change without touching any files.",
    )
    args = parser.parse_args()

    if args.status:
        print_status()
        return

    # Validate group names
    unknown = [g for g in args.groups if g not in MODEL_GROUPS]
    if unknown:
        sys.exit(f"Unknown group(s): {unknown}\nValid groups: {ALL_GROUPS}")

    ensure_active_dir()

    if args.dry_run:
        print("\n[DRY RUN — no files will be changed]")

    if args.revert:
        print("\n── Reverting models ─────────────────────────────────────────────")
        for g in args.groups:
            revert_group(g, dry_run=args.dry_run)
    else:
        print("\n── Applying models ──────────────────────────────────────────────")
        for g in args.groups:
            apply_group(g, dry_run=args.dry_run)

    print()
    print_status()

    if not args.revert and not args.dry_run:
        print("Restart Godot (or reload the scene) for changes to take effect.\n")


if __name__ == "__main__":
    main()
