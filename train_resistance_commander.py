#!/usr/bin/env python3
"""
train_resistance_commander.py — Resistance C2 strategy models.

What this trains
----------------
Two complementary models for the resistance command hierarchy:

  Model 1 — Commander strategy selection
    Source:  rcmd_*.csv   (one row per commander evaluation tick)
    Features: world-model state (knowledge of enemy, friendlies, objectives)
    Target:  strategy_chosen
    Weighted: success-outcome rows 3×, failed 0.5×

    The commander already uses a hand-crafted scoring function
    (ResistanceCommanderAI).  This model learns directly from simulation
    outcomes whether the scoring function's choice was the right one in
    each world-state configuration.  It can later be loaded as a bias/
    override layer without replacing the existing scoring.

  Model 2 — Squad task assignment
    Source:  rsquad_*.csv  (one row per squad planning event)
    Features: strategic objective + squad state
    Target:  op0_squad_objective  (primary operative's task)
    Weighted: rows where objective_completed=1 get 3× weight

Information boundary
--------------------
Commander features come ONLY from ResistanceWorldModel (what the commander
can actually observe).  The raw score_* columns in rcmd_*.csv are the
hand-crafted model's internal outputs — they are intentionally excluded as
features to avoid circular training.  The trained model should learn a fresh
world-state → strategy mapping, not just imitate the existing scoring.

Output (datasets/models/)
------
  resistance_strategy_tree.json
  resistance_squad_tree.json
  resistance_cmd_importance.json
  resistance_cmd_encoders.json
  resistance_cmd_meta.json

Usage
-----
    python train_resistance_commander.py
    python train_resistance_commander.py --data datasets --max-depth 5
    python train_resistance_commander.py --cmd-pattern "rcmd_overtake_*.csv"
"""

import argparse
import csv
import json
import math
import os
import sys
from collections import Counter, defaultdict
from glob import glob

try:
    import numpy as np
    from sklearn.ensemble import GradientBoostingClassifier
    from sklearn.metrics import classification_report, confusion_matrix
    from sklearn.model_selection import StratifiedKFold, cross_val_score
    from sklearn.preprocessing import LabelEncoder
    from sklearn.tree import DecisionTreeClassifier
except ImportError:
    sys.exit("scikit-learn not found.  Run:  pip install scikit-learn numpy")


# =============================================================================
# Paths
# =============================================================================
HERE         = os.path.dirname(os.path.abspath(__file__))
DATASETS_DIR = os.path.join(HERE, "datasets")
MODELS_DIR   = os.path.join(DATASETS_DIR, "models")
os.makedirs(MODELS_DIR, exist_ok=True)


# =============================================================================
# Model 1 — Commander strategy
# =============================================================================

# Categorical features for the commander model.
CMD_CATEGORICAL = [
    "mission_type",
]

# Numeric world-state features the commander can observe.
# NOTE: score_* columns are intentionally excluded — those are the existing
# hand-crafted scoring function's own output and would make training circular.
CMD_NUMERIC = [
    "known_guards",
    "suspected_guards",
    "objectives_complete",
    "objectives_found",
    "discovered_objectives",       # count of buildings found (drives combo multiplier)
    "extraction_known",            # 0/1 binary
    "extraction_blocked",          # 0/1 binary
    "estimated_enemy_strength",
    "enemy_readiness",
    "friendly_alive",
    "casualties",
    "wounded",
    "enemy_alerted",               # 0/1 binary
    # Completed secondary objective flags (binary, 0/1).
    # These are the key causal features for strategy diversity:
    # "barracks blown → assault now viable" is the pattern the model should learn.
    "secondary_barracks_done",
    "secondary_armory_sabotaged",
    "secondary_armory_captured",
    "secondary_prisoners_rescued",
    # Recon quality: how many secondaries are known-but-unlocated this tick.
    # The primary driver of recon_sector choice — high value means go find them.
    "known_unlocated_objectives",
]

# Log1p features for the commander model (count fields with heavy right tail).
CMD_LOG1P = {
    "known_guards",
    "suspected_guards",
    "estimated_enemy_strength",
    "casualties",
    "discovered_objectives",
}


# =============================================================================
# Model 2 — Squad task assignment
# =============================================================================

SQUAD_CATEGORICAL = [
    "mission_type",
    "strategic_objective",
]

SQUAD_NUMERIC = [
    "strategic_priority",
    "squad_size",
    "operative_slot",        # 0=leader, 1=second, 2=third — key for overwatch splits
    "casualties",
    "wounded",
    "known_guards_nearby",
    "extraction_reachable",  # 0/1 binary
]

# Target column for the squad model.
# op0 is the primary operative (squad leader / first assigned slot).
# Target column for the squad model.
# Rows are expanded to one per operative slot so that op1/op2 overwatch
# assignments (which depend on world state) appear in the training data.
SQUAD_TARGET = "squad_objective"   # synthetic column added during expansion
SQUAD_OP_COLS = [
    ("op0_squad_objective", "op0_target_x", "op0_target_y"),
    ("op1_squad_objective", "op1_target_x", "op1_target_y"),
    ("op2_squad_objective", "op2_target_x", "op2_target_y"),
]

# Squad tasks that represent actual planning decisions.
# Empty or unconfigured slots are excluded.
SKIP_SQUAD_TASK_VALUES = {"", "-1", None}


# =============================================================================
# Utilities
# =============================================================================

def safe_float(val, default=0.0):
    try:
        f = float(val)
        return default if (math.isnan(f) or math.isinf(f)) else f
    except (ValueError, TypeError):
        return default


def fmt_pct(n, denom):
    return f"{100.0 * n / max(1, denom):.1f}%"


def mean_vals(values):
    return sum(values) / len(values) if values else 0.0


def min_class_count(y):
    c = Counter(y)
    return min(c.values()) if c else 1


# =============================================================================
# 1. Loading
# =============================================================================

def load_csvs(data_dir, pattern, label):
    paths = sorted(glob(os.path.join(data_dir, pattern)))
    if not paths:
        print(f"  ⚠  No {label} files matched: {os.path.join(data_dir, pattern)}")
        return [], []

    rows = []
    for path in paths:
        with open(path, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            batch = list(reader)
            rows.extend(batch)
        print(f"  Loaded {len(batch):>7} rows  ←  {os.path.basename(path)}")
    print(f"  Total {label}: {len(rows):>7}\n")
    return rows, paths


# =============================================================================
# 2. Commander: filter, weight, feature matrix
# =============================================================================

def filter_cmd_rows(rows):
    """Keep rows with a valid strategy_chosen field."""
    out = [r for r in rows if r.get("strategy_chosen", "") not in ("", None)]
    if not out:
        print("  ⚠  No rows with strategy_chosen. Check rcmd_*.csv logging.")
    return out


def cmd_row_weight(row):
    """
    Weight commander rows by run outcome AND objectives completed.
    With equal-priority scoring the goal is to maximise total completed
    objectives, so rows from multi-objective runs carry more signal.
    """
    outcome    = row.get("outcome", "")
    n_complete = safe_float(row.get("objectives_complete", 0))
    if outcome == "success":
        # Bonus for each additional objective completed on top of the primary.
        return 3.0 + n_complete * 0.5
    elif outcome == "failed":
        # Partial credit — a failed run that still cleared secondaries is useful.
        return 0.5 + n_complete * 0.4
    return 1.0  # unknown / in-progress


def build_cmd_feature_matrix(rows, encoders=None, fit_encoders=True):
    if encoders is None:
        encoders = {}

    if fit_encoders:
        for col in CMD_CATEGORICAL:
            le = LabelEncoder()
            le.fit([r.get(col, "") for r in rows])
            encoders[col] = le

    X_rows = []
    for row in rows:
        vec = []
        for col in CMD_CATEGORICAL:
            le = encoders[col]
            v  = row.get(col, "")
            try:
                code = int(le.transform([v])[0])
            except ValueError:
                code = -1
            vec.append(float(code))
        for col in CMD_NUMERIC:
            val = safe_float(row.get(col, 0.0))
            if col in CMD_LOG1P:
                val = math.log1p(max(0.0, val))
            vec.append(val)
        X_rows.append(vec)

    feature_names = CMD_CATEGORICAL + CMD_NUMERIC
    return np.array(X_rows, dtype=np.float32), feature_names, encoders


def build_labels(rows, target_col):
    labels  = [r.get(target_col, "unknown") for r in rows]
    classes = sorted(set(labels))
    c2i = {c: i for i, c in enumerate(classes)}
    i2c = {i: c for c, i in c2i.items()}
    y   = np.array([c2i[lbl] for lbl in labels], dtype=np.int64)
    return y, c2i, i2c


# =============================================================================
# 3. Squad: filter, weight, feature matrix
# =============================================================================

def filter_squad_rows(rows):
    """
    Expand each squad-planning row into one row per operative slot.
    op1 and op2 carry the situational overwatch assignments (depend on
    enemy_alerted + guards_nearby) that make the squad model non-trivial.
    Adds synthetic column "squad_objective" and "operative_slot".
    """
    out = []
    for r in rows:
        for slot_idx, (obj_col, _tx, _ty) in enumerate(SQUAD_OP_COLS):
            obj = r.get(obj_col, "")
            if obj in SKIP_SQUAD_TASK_VALUES:
                continue
            expanded = dict(r)
            expanded["squad_objective"] = obj
            expanded["operative_slot"]  = slot_idx
            out.append(expanded)
    if not out:
        print(f"  ⚠  No rows with valid squad objectives. Check rsquad_*.csv logging.")
    return out


def squad_row_weight(row):
    """
    Weight squad rows by objective completion and outcome.
    Equal-priority design: completing any objective is the goal, so
    completing a secondary on a failed run carries more weight than
    succeeding without completing the assigned task.
    """
    completed = safe_float(row.get("objective_completed", 0))
    outcome   = row.get("outcome", "")
    ticks     = safe_float(row.get("ticks_to_complete", -1))

    if completed >= 1 and outcome == "success":
        # Gold standard: assigned objective done AND mission succeeded.
        speed_bonus = 0.5 if (0 < ticks <= 30) else 0.0
        return 4.0 + speed_bonus
    elif completed >= 1:
        # Objective completed even though mission failed — still strong signal.
        return 2.5
    elif outcome == "success":
        # Mission won but squad never completed its assigned task (weak signal).
        return 1.0
    return 0.3  # neither completed nor succeeded


def build_squad_feature_matrix(rows, encoders=None, fit_encoders=True):
    if encoders is None:
        encoders = {}

    if fit_encoders:
        for col in SQUAD_CATEGORICAL:
            le = LabelEncoder()
            le.fit([r.get(col, "") for r in rows])
            encoders[col] = le

    X_rows = []
    for row in rows:
        vec = []
        for col in SQUAD_CATEGORICAL:
            le = encoders[col]
            v  = row.get(col, "")
            try:
                code = int(le.transform([v])[0])
            except ValueError:
                code = -1
            vec.append(float(code))
        for col in SQUAD_NUMERIC:
            vec.append(safe_float(row.get(col, 0.0)))
        X_rows.append(vec)

    feature_names = SQUAD_CATEGORICAL + SQUAD_NUMERIC
    return np.array(X_rows, dtype=np.float32), feature_names, encoders


# =============================================================================
# 4. Diagnostics
# =============================================================================

def print_cmd_summary(all_rows, train_rows):
    print("── Commander dataset summary ─────────────────────────────────\n")
    print(f"  Total rcmd rows:       {len(all_rows):>7}")
    print(f"  With strategy_chosen:  {len(train_rows):>7}  ({fmt_pct(len(train_rows), len(all_rows))})")

    print("\n  Strategy distribution:")
    for strat, n in Counter(r.get("strategy_chosen") for r in train_rows).most_common():
        print(f"    {strat or '(empty)':<30} {n:>7}  ({fmt_pct(n, len(train_rows))})")

    print("\n  Outcome distribution:")
    for outcome, n in Counter(r.get("outcome", "?") for r in train_rows).most_common():
        print(f"    {outcome:<30} {n:>7}  ({fmt_pct(n, len(train_rows))})")
    print()


def print_strategy_by_outcome(rows):
    print("── Strategy × outcome ────────────────────────────────────────\n")
    by_strat = defaultdict(Counter)
    totals   = Counter()
    for r in rows:
        strat   = r.get("strategy_chosen", "unknown") or "unknown"
        outcome = r.get("outcome", "unknown") or "unknown"
        by_strat[strat][outcome] += 1
        totals[strat] += 1

    print(f"  {'strategy':<30} {'n':>6}  success%  failed%")
    for strat, total in totals.most_common():
        c   = by_strat[strat]
        suc = c.get("success", 0)
        fai = c.get("failed", 0)
        print(f"  {strat:<30} {total:>6}  {fmt_pct(suc,total):>8}  {fmt_pct(fai,total):>7}")
    print()


def print_strategy_by_mission(rows):
    print("── Strategy distribution by mission type ─────────────────────\n")
    by_mission = defaultdict(Counter)
    totals     = Counter()
    for r in rows:
        mt    = r.get("mission_type", "unknown") or "unknown"
        strat = r.get("strategy_chosen", "unknown") or "unknown"
        by_mission[mt][strat] += 1
        totals[mt] += 1

    for mt, total in totals.most_common():
        top  = by_mission[mt].most_common(4)
        desc = ", ".join(f"{s}:{fmt_pct(n, total)}" for s, n in top)
        print(f"  {mt:<20} n={total:>7}  {desc}")
    print()


def print_squad_summary(all_rows, train_rows):
    print("── Squad dataset summary ─────────────────────────────────────\n")
    print(f"  Total rsquad rows:     {len(all_rows):>7}")
    print(f"  With valid op0 task:   {len(train_rows):>7}  ({fmt_pct(len(train_rows), len(all_rows))})")

    print("\n  op0 squad objective distribution:")
    for task, n in Counter(r.get(SQUAD_TARGET) for r in train_rows).most_common():
        print(f"    {task or '(empty)':<30} {n:>7}  ({fmt_pct(n, len(train_rows))})")

    print("\n  Outcome distribution:")
    for outcome, n in Counter(r.get("outcome", "?") for r in train_rows).most_common():
        print(f"    {outcome:<30} {n:>7}  ({fmt_pct(n, len(train_rows))})")
    print()


def print_squad_task_by_strategy(rows):
    print("── Squad task by strategic objective ─────────────────────────\n")
    by_strat = defaultdict(Counter)
    totals   = Counter()
    for r in rows:
        strat = r.get("strategic_objective", "unknown") or "unknown"
        task  = r.get(SQUAD_TARGET, "unknown") or "unknown"
        by_strat[strat][task] += 1
        totals[strat] += 1

    for strat, total in totals.most_common():
        top  = by_strat[strat].most_common(4)
        desc = ", ".join(f"{t}:{fmt_pct(n, total)}" for t, n in top)
        print(f"  {strat:<30} n={total:>6}  {desc}")
    print()


def print_score_correlation(rows):
    """
    Show correlation between the hand-crafted scores and actual strategy outcome.
    This is diagnostic only — it tells us if the existing scoring function
    is well-calibrated before we replace/augment it with the trained model.
    """
    score_cols = [
        "score_assault_command", "score_destroy_barracks",
        "score_sabotage_armory", "score_capture_armory",
        "score_rescue_prisoners", "score_disable_comms",
        "score_disable_power", "score_secure_extraction",
        "score_recon_sector", "score_avoid_contact",
        "score_regroup", "score_extract",
    ]

    # Check a sample row has these columns
    if not rows or score_cols[0] not in rows[0]:
        return

    print("── Hand-crafted score vs outcome (diagnosis only) ────────────\n")
    success_rows = [r for r in rows if r.get("outcome") == "success"]
    failed_rows  = [r for r in rows if r.get("outcome") == "failed"]
    if not success_rows or not failed_rows:
        print("  Not enough success/failed data for score diagnostics.\n")
        return

    print(f"  {'score_column':<30} {'success_mean':>13} {'failed_mean':>12} {'delta':>8}")
    for col in score_cols:
        s_vals = [safe_float(r.get(col, 0)) for r in success_rows]
        f_vals = [safe_float(r.get(col, 0)) for r in failed_rows]
        s_mean = mean_vals(s_vals)
        f_mean = mean_vals(f_vals)
        delta  = s_mean - f_mean
        bar    = "↑" * int(abs(delta)) if delta > 0 else "↓" * int(abs(delta))
        print(f"  {col:<30} {s_mean:>13.3f} {f_mean:>12.3f} {delta:>+8.3f}  {bar}")
    print()


# =============================================================================
# 5. Tree export  (same format as train_model.py / train_guard_model.py)
# =============================================================================

def tree_to_dict(clf, feature_names, class_names, log1p_set):
    """
    Serialise a DecisionTree to a nested dict for GDScript traversal.

    Leaf:  {"leaf": "class_name", "prob": 0.75, "samples": 120}
    Split: {"feature": "known_guards", "threshold": 3.1,
            "left": {...}, "right": {...}}

    Thresholds for log1p-scaled features are undone (expm1) so GDScript
    can compare raw values without any preprocessing.
    """
    tree    = clf.tree_
    classes = class_names

    def recurse(node_id):
        left  = tree.children_left[node_id]
        right = tree.children_right[node_id]
        if left == right:   # leaf
            values   = tree.value[node_id][0]
            total    = float(np.sum(values))
            best_idx = int(np.argmax(values))
            return {
                "leaf":    classes[best_idx],
                "prob":    round(float(values[best_idx] / total) if total > 0 else 0.0, 3),
                "samples": int(tree.n_node_samples[node_id]),
            }
        fname     = feature_names[int(tree.feature[node_id])]
        threshold = float(tree.threshold[node_id])
        if fname in log1p_set:
            threshold = math.expm1(threshold)
        return {
            "feature":   fname,
            "threshold": round(threshold, 4),
            "left":      recurse(left),
            "right":     recurse(right),
        }

    return recurse(0)


# =============================================================================
# 6. Training
# =============================================================================

def train_model(X, y, weights, feature_names, class_names,
                log1p_set, max_depth, seed, label):
    """
    Train a GBM (diagnostic) + shallow DT (export) for one target.
    Returns (decision_tree, importances_list).
    """
    print("=" * 62)
    print(f"MODEL — {label}")
    print("=" * 62)
    print(f"  Samples:  {len(y)}")
    print(f"  Classes ({len(class_names)}):  {class_names}\n")

    class_counts = Counter(y)
    n_splits     = min(5, min(class_counts.values()))
    importances  = []

    if n_splits >= 2:
        cv = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)

        print("  Training GradientBoostingClassifier (diagnosis)…")
        gb = GradientBoostingClassifier(
            n_estimators=200, max_depth=4,
            learning_rate=0.05, subsample=0.8,
            random_state=seed,
        )
        scores = cross_val_score(gb, X, y, scoring="f1_macro", cv=cv)
        print(f"  {n_splits}-fold macro-F1: {scores.mean():.3f} ± {scores.std():.3f}\n")
        gb.fit(X, y, sample_weight=weights)

        importances = sorted(
            zip(feature_names, gb.feature_importances_),
            key=lambda kv: kv[1], reverse=True
        )
        print(f"  Feature importances (GBM, all {len(importances)}):")
        for fname, score in importances:
            bar = "█" * int(score * 120)
            print(f"    {fname:<34} {score:.4f}  {bar}")
        print()
    else:
        min_n = min(class_counts.values())
        print(f"  ⚠  Not enough samples per class for CV "
              f"(min class count = {min_n}, need ≥ 2).\n"
              "     Run more bulk simulations, then re-train.\n")

    print(f"  Training shallow DecisionTree (depth={max_depth}) for export…")
    # Adapt min_samples_leaf so rare classes (as few as 2 samples) can form
    # a pure leaf.  Without this, classes with < min_samples_leaf rows are
    # absorbed into majority-class leaves and get 0 recall.
    min_leaf = max(2, min(15, min(class_counts.values()) // 2))
    print(f"  min_samples_leaf: {min_leaf} (smallest class: {min(class_counts.values())} samples)")
    dt = DecisionTreeClassifier(
        max_depth=max_depth,
        min_samples_leaf=min_leaf,
        class_weight="balanced",
        random_state=seed,
    )

    if n_splits >= 2:
        cv       = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)
        cv_score = cross_val_score(dt, X, y, scoring="f1_macro", cv=cv)
        print(f"  {n_splits}-fold macro-F1 (tree): {cv_score.mean():.3f} ± {cv_score.std():.3f}\n")

    dt.fit(X, y, sample_weight=weights)
    preds = dt.predict(X)

    print("  Classification report (train set — inspect distributions):")
    print(classification_report(y, preds, target_names=class_names, zero_division=0))

    print("  Confusion matrix (rows=true, cols=predicted):")
    cm = confusion_matrix(y, preds)
    print(f"    classes: {class_names}")
    for row in cm:
        print(f"    {row.tolist()}")
    print()

    used = [(feature_names[i], round(float(v), 4))
            for i, v in enumerate(dt.feature_importances_) if v > 0]
    used.sort(key=lambda kv: kv[1], reverse=True)
    print(f"  Features used by exported {label} tree:")
    for fname, score in used:
        bar = "▪" * int(score * 100)
        print(f"    {fname:<34} {score:.4f}  {bar}")
    print()

    return dt, importances


# =============================================================================
# 7. Main
# =============================================================================

def main():
    parser = argparse.ArgumentParser(
        description="Train resistance commander strategy + squad task models."
    )
    parser.add_argument("--data", default=DATASETS_DIR,
                        help="Directory containing rcmd_*.csv and rsquad_*.csv files.")
    parser.add_argument("--cmd-pattern",   default="rcmd_*.csv",
                        help="Glob pattern for commander CSV files.")
    parser.add_argument("--squad-pattern", default="rsquad_*.csv",
                        help="Glob pattern for squad planning CSV files.")
    parser.add_argument("--out", default=MODELS_DIR,
                        help="Output directory for model JSON files.")
    parser.add_argument("--max-depth", type=int, default=7,
                        help="Max depth for exported decision trees.")
    parser.add_argument("--seed", type=int, default=7, help="Random seed.")
    args = parser.parse_args()

    os.makedirs(args.out, exist_ok=True)

    # -------------------------------------------------------------------------
    # MODEL 1: Commander strategy
    # -------------------------------------------------------------------------
    print("\n── Loading commander data ────────────────────────────────────\n")
    cmd_rows, cmd_paths = load_csvs(args.data, args.cmd_pattern, "rcmd rows")

    strategy_dt = None
    cmd_importances = []
    cmd_encoders    = {}

    if cmd_rows:
        train_cmd = filter_cmd_rows(cmd_rows)
        if train_cmd:
            print_cmd_summary(cmd_rows, train_cmd)
            print_strategy_by_outcome(train_cmd)
            print_strategy_by_mission(train_cmd)
            print_score_correlation(train_cmd)

            print("── Building commander feature matrix ─────────────────────\n")
            X_cmd, cmd_feat, cmd_encoders = build_cmd_feature_matrix(
                train_cmd, fit_encoders=True)
            y_cmd, c2i_cmd, i2c_cmd = build_labels(train_cmd, "strategy_chosen")
            cmd_classes  = [i2c_cmd[i] for i in range(len(i2c_cmd))]
            cmd_weights  = np.array(
                [cmd_row_weight(r) for r in train_cmd], dtype=np.float32)
            print(f"  Features ({len(cmd_feat)}): {cmd_feat}\n")

            strategy_dt, cmd_importances = train_model(
                X=X_cmd, y=y_cmd, weights=cmd_weights,
                feature_names=cmd_feat, class_names=cmd_classes,
                log1p_set=CMD_LOG1P, max_depth=args.max_depth,
                seed=args.seed, label="Resistance strategy selection",
            )

            # Export strategy model
            strat_tree_json = {
                "model_type":    "resistance_strategy_tree",
                "version":       1,
                "feature_names": cmd_feat,
                "classes":       cmd_classes,
                "log1p_features": sorted(CMD_LOG1P),
                "tree":          tree_to_dict(strategy_dt, cmd_feat, cmd_classes, CMD_LOG1P),
            }
            strat_path = os.path.join(args.out, "resistance_strategy_tree.json")
            with open(strat_path, "w") as f:
                json.dump(strat_tree_json, f, indent=2)
            print(f"  resistance_strategy_tree.json   →  {strat_path}")

    # -------------------------------------------------------------------------
    # MODEL 2: Squad task assignment
    # -------------------------------------------------------------------------
    print("\n── Loading squad data ────────────────────────────────────────\n")
    squad_rows, squad_paths = load_csvs(args.data, args.squad_pattern, "rsquad rows")

    squad_dt       = None
    squad_importances = []
    squad_encoders = {}

    if squad_rows:
        train_squad = filter_squad_rows(squad_rows)
        if train_squad:
            print_squad_summary(squad_rows, train_squad)
            print_squad_task_by_strategy(train_squad)

            print("── Building squad feature matrix ─────────────────────────\n")
            X_sq, sq_feat, squad_encoders = build_squad_feature_matrix(
                train_squad, fit_encoders=True)
            y_sq, c2i_sq, i2c_sq = build_labels(train_squad, SQUAD_TARGET)
            sq_classes  = [i2c_sq[i] for i in range(len(i2c_sq))]
            sq_weights  = np.array(
                [squad_row_weight(r) for r in train_squad], dtype=np.float32)
            print(f"  Features ({len(sq_feat)}): {sq_feat}\n")

            squad_dt, squad_importances = train_model(
                X=X_sq, y=y_sq, weights=sq_weights,
                feature_names=sq_feat, class_names=sq_classes,
                log1p_set=set(),  # no log1p features in squad model
                max_depth=args.max_depth, seed=args.seed,
                label="Resistance squad task assignment",
            )

            squad_tree_json = {
                "model_type":    "resistance_squad_tree",
                "version":       1,
                "feature_names": sq_feat,
                "classes":       sq_classes,
                "log1p_features": [],
                "tree":          tree_to_dict(squad_dt, sq_feat, sq_classes, set()),
            }
            squad_path = os.path.join(args.out, "resistance_squad_tree.json")
            with open(squad_path, "w") as f:
                json.dump(squad_tree_json, f, indent=2)
            print(f"  resistance_squad_tree.json      →  {squad_path}")

    # -------------------------------------------------------------------------
    # Shared exports: encoders, importance, meta
    # -------------------------------------------------------------------------
    print("\n── Exporting shared metadata ────────────────────────────────\n")

    # Merge encoders from both models
    all_encoders = {}
    for col, le in cmd_encoders.items():
        all_encoders[f"cmd_{col}"] = {v: int(i) for i, v in enumerate(le.classes_)}
    for col, le in squad_encoders.items():
        all_encoders[f"squad_{col}"] = {v: int(i) for i, v in enumerate(le.classes_)}

    enc_path = os.path.join(args.out, "resistance_cmd_encoders.json")
    with open(enc_path, "w") as f:
        json.dump(all_encoders, f, indent=2)
    print(f"  resistance_cmd_encoders.json    →  {enc_path}")

    # Feature importance (commander side; squad importance inside squad model JSON)
    imp_path = os.path.join(args.out, "resistance_cmd_importance.json")
    with open(imp_path, "w") as f:
        json.dump(
            {"commander": [{"feature": fn, "importance": round(float(s), 5)}
                            for fn, s in cmd_importances],
             "squad":     [{"feature": fn, "importance": round(float(s), 5)}
                            for fn, s in squad_importances]},
            f, indent=2)
    print(f"  resistance_cmd_importance.json  →  {imp_path}")

    # Meta
    meta = {
        "source_cmd_files":   [os.path.basename(p) for p in cmd_paths],
        "source_squad_files": [os.path.basename(p) for p in squad_paths],
        "commander_model": {
            "categorical_features": CMD_CATEGORICAL,
            "numeric_features":     CMD_NUMERIC,
            "log1p_features":       sorted(CMD_LOG1P),
            "target":               "strategy_chosen",
            "weighting":            "success=3.0, failed=0.5",
        },
        "squad_model": {
            "categorical_features": SQUAD_CATEGORICAL,
            "numeric_features":     SQUAD_NUMERIC,
            "log1p_features":       [],
            "target":               SQUAD_TARGET,
            "weighting":            "completed+success=3.0+, success_only=1.5, completed_only=1.0, else=0.4",
        },
        "notes": [
            "score_* columns excluded from features — see module docstring.",
            "Resistance commander model; for enemy commander see train_commander.py.",
            "Load resistance_strategy_tree.json in ResistanceCommanderAI to bias or",
            "override score_objectives() / pick_strategy() in ResistanceCommanderAI.gd.",
            "Load resistance_squad_tree.json in ResistanceSquadLeaderAI to bias or",
            "override _strategic_to_squad_tasks() in ResistanceSquadLeaderAI.gd.",
        ],
    }
    meta_path = os.path.join(args.out, "resistance_cmd_meta.json")
    with open(meta_path, "w") as f:
        json.dump(meta, f, indent=2)
    print(f"  resistance_cmd_meta.json        →  {meta_path}")

    # Activate: copy all resistance model files to active_models/ so the game
    # loads the freshly-trained trees on next launch.
    import shutil
    active_dir = os.path.join(HERE, "active_models")
    os.makedirs(active_dir, exist_ok=True)
    files_to_activate = [
        "resistance_strategy_tree.json",
        "resistance_squad_tree.json",
        "resistance_cmd_encoders.json",
        "resistance_cmd_meta.json",
        "resistance_cmd_importance.json",
    ]
    print("── Activating ───────────────────────────────────────────────\n")
    for fname in files_to_activate:
        src = os.path.join(args.out, fname)
        dst = os.path.join(active_dir, fname)
        if os.path.exists(src):
            shutil.copy(src, dst)
            print(f"  Activated: {fname}")
    print("\n  Restart Godot to load the updated resistance commander model.")
    print("\n── Done ──────────────────────────────────────────────────────\n")


if __name__ == "__main__":
    main()
