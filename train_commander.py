#!/usr/bin/env python3
"""
train_commander.py — Occupier (enemy) commander strategy models.

What this trains
----------------
Two complementary models for the enemy command hierarchy:

  Model 1 — Group strategy selection (PRIMARY)
    Source:  ecmd_*.csv  (one row per strategy decision in EnemyCommandSystem)
    Features: CommandPicture state + EnemyCommandGroup state
    Target:  strategy_chosen
    Weighted: guard_win 3×, timeout 0.8×, guard_loss 0.35×
    Output:  occupier_strategy_tree.json + occupier_cmd_encoders.json

    Loaded by LearnedOccupierCommanderModel.gd in EnemyCommanderAI.
    When picture evidence is weak the model may override the hand-crafted
    strategy selection.

  Model 2 — Per-guard objective assignment (SECONDARY)
    Source:  guard_*.csv rows that have a valid objective_type.
    Features: guard tactical state
    Target:  objective_type
    Weighted: same scheme
    Output:  occupier_objective_tree.json + occupier_strategy_encoders.json

    Used by a future LearnedOccupierObjectiveModel to bias _issue_contracts().

Usage
-----
    python train_commander.py
    python train_commander.py --data datasets --max-depth 5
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
# Feature configuration
# =============================================================================

# Categorical features → LabelEncoder integer codes.
CATEGORICAL_FEATURES = [
    "mission_type",
    "guard_type",
    "rank",
    "action_before",   # guard's current state; helps choose matching objective
]

# Numeric features fed directly to the model.
# Deliberately excludes objective_* progress fields because those are
# properties of the CURRENT objective and would leak the target.
NUMERIC_FEATURES = [
    "alert_tier",
    "suspicion",
    "belief_conf",
    "belief_eff_conf",
    "belief_radius",
    "cleared_zones_n",
    "belief_active",
    "dist_to_belief",
    "pers_aggression",
    "pers_caution",
    "pers_alertness",
    "alive_guards_n",
    "operative_hp_frac",
    "ticks_remaining",
    # Objective context at assignment time — excluded fields:
    # • objective_priority: assigned based on type → 99%+ trivial proxy for the label
    # • objective_reassignments / objective_failed_attempts: lifecycle history of the
    #   CURRENT contract, not tactical state.  Top importances in early training but
    #   they're leakage — guards with many reassignments have different objective mixes
    #   as an artifact of how contracts cycle, not because tactical state warrants them.
    "objective_age",
    "objective_score_so_far",
    "objective_completion_fraction",
    "objective_distance",
    "objective_recent_progress",
]

# Heavy right-tail fields: log1p before training, expm1 on thresholds when exporting.
LOG1P_FEATURES = {
    "belief_radius", "dist_to_belief", "ticks_remaining",
    "objective_age", "objective_distance",
}

# Rows with these objective_type values are noise / not meaningful objectives.
SKIP_OBJECTIVE_VALUES = {"", "none", "None", "null", None}

# ---------------------------------------------------------------------------
# ecmd_*.csv feature schema  (Model 1 — group strategy level)
# ---------------------------------------------------------------------------

ECMD_CATEGORICAL = [
    "mission_type",
    # prev_strategy EXCLUDED: in overtake the strategy almost never changes so
    # prev_strategy == strategy_chosen in ~97% of rows → pure tautological leakage
    # (1.000 GBM importance, all other features 0.000).  Re-add when mission type
    # diversity produces genuine strategy transitions.
]

ECMD_NUMERIC = [
    "organization_quality",
    "chaos_level",
    "group_size",
    "alive_count",
    "picture_has_contact",
    "picture_best_conf",
    "picture_best_urgency",
    "picture_contact_count",
    "picture_contact_age",
    "picture_uncertainty",
    "has_priority_obj",
]

ECMD_LOG1P = {"picture_contact_age"}

ECMD_TARGET = "strategy_chosen"
ECMD_SKIP_VALUES = {"", "none", "None", None}
ECMD_CLASSES = [
    "protect_priority_objective",
    "investigate_cautiously",
    "sweep_area",
    "aggressive_pursuit",
    "contain_and_block",
    "fallback_and_protect",
]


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

def load_csvs(data_dir, pattern, required=True):
    paths = sorted(glob(os.path.join(data_dir, pattern)))
    if not paths:
        if required:
            sys.exit(f"No files matched: {os.path.join(data_dir, pattern)}\n"
                     "Run bulk simulation first (B key in-game).")
        return [], []

    rows = []
    print(f"── Loading {pattern} ────────────────────────────────────────\n")
    for path in paths:
        with open(path, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            batch = list(reader)
            rows.extend(batch)
        print(f"  Loaded {len(batch):>7} rows  ←  {os.path.basename(path)}")
    print(f"\n  Total rows: {len(rows):>7}\n")
    return rows, paths


# =============================================================================
# ecmd strategy model helpers
# =============================================================================

def build_ecmd_feature_matrix(rows, encoders=None, fit_encoders=True):
    if encoders is None:
        encoders = {}
    if fit_encoders:
        for col in ECMD_CATEGORICAL:
            le = LabelEncoder()
            le.fit([r.get(col, "") for r in rows])
            encoders[col] = le

    X_rows = []
    for row in rows:
        vec = []
        for col in ECMD_CATEGORICAL:
            le = encoders[col]
            v = row.get(col, "")
            try:
                code = int(le.transform([v])[0])
            except ValueError:
                code = -1
            vec.append(float(code))
        for col in ECMD_NUMERIC:
            val = safe_float(row.get(col, 0.0))
            if col in ECMD_LOG1P:
                val = math.log1p(max(0.0, val))
            vec.append(val)
        X_rows.append(vec)

    feature_names = ECMD_CATEGORICAL + ECMD_NUMERIC
    return np.array(X_rows, dtype=np.float32), feature_names, encoders


def train_ecmd_strategy_model(data_dir, out_dir, max_depth, seed):
    """Train the group-level strategy model from ecmd_*.csv files."""
    print("=" * 62)
    print("MODEL 1 — Occupier group strategy  (ecmd_*.csv)")
    print("=" * 62)

    rows, paths = load_csvs(data_dir, "ecmd_*.csv", required=False)
    if not rows:
        print("  ⚠  No ecmd_*.csv files found — skipping strategy model.\n"
              "     Run bulk simulation to generate ecmd_*.csv data.\n")
        return

    # Filter to rows with a valid strategy_chosen.
    train_rows = [r for r in rows
                  if r.get(ECMD_TARGET) not in ECMD_SKIP_VALUES]
    print(f"  Strategy rows: {len(train_rows)} / {len(rows)} "
          f"({100 * len(train_rows) / max(1, len(rows)):.1f}%)")

    if len(train_rows) < 50:
        print("  ⚠  Too few rows for a reliable strategy model "
              f"(need ≥50, have {len(train_rows)}).\n")
        return

    outcomes = Counter(r.get("outcome", "?") for r in train_rows)
    print("  Outcome distribution:")
    for k, v in outcomes.most_common():
        print(f"    {k:<15}  {v:>7}  ({100*v/len(train_rows):.1f}%)")
    strategies = Counter(r.get(ECMD_TARGET, "?") for r in train_rows)
    print("  Strategy distribution:")
    for k, v in strategies.most_common():
        print(f"    {k:<32}  {v:>6}  ({100*v/len(train_rows):.1f}%)")
    print()

    X, feature_names, encoders = build_ecmd_feature_matrix(train_rows, fit_encoders=True)
    y = np.array([r.get(ECMD_TARGET, "") for r in train_rows])
    weights = np.array([row_weight(r) for r in train_rows], dtype=np.float32)

    class_counts = Counter(y)
    n_splits = min(5, min(class_counts.values()) if class_counts else 1)
    min_leaf = max(2, min(15, min(class_counts.values()) // 2)) if class_counts else 5

    # GBM for diagnosis
    if n_splits >= 2:
        cv = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)
        gb = GradientBoostingClassifier(random_state=seed)
        scores = cross_val_score(gb, X, y, scoring="f1_macro", cv=cv)
        print(f"  GBM {n_splits}-fold macro-F1: {scores.mean():.3f} ± {scores.std():.3f}")
        gb.fit(X, y, sample_weight=weights)
        importances = sorted(zip(feature_names, gb.feature_importances_),
                             key=lambda kv: kv[1], reverse=True)
        print("  Feature importances (top 12):")
        for fname, score in importances[:12]:
            bar = "█" * int(score * 120)
            print(f"    {fname:<30} {score:.4f}  {bar}")
        print()
    else:
        importances = []

    # Shallow tree for export
    print(f"  Training shallow DecisionTree (depth={max_depth}, min_leaf={min_leaf})…")
    dt = DecisionTreeClassifier(max_depth=max_depth, min_samples_leaf=min_leaf,
                                class_weight="balanced", random_state=seed)
    if n_splits >= 2:
        cv2 = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)
        cv_scores = cross_val_score(dt, X, y, scoring="f1_macro", cv=cv2)
        print(f"  Tree {n_splits}-fold macro-F1: {cv_scores.mean():.3f} ± {cv_scores.std():.3f}")
    dt.fit(X, y, sample_weight=weights)
    print(classification_report(y, dt.predict(X),
                                zero_division=0))

    class_names = list(dt.classes_)

    # Export tree
    tree_json = {
        "model_type":  "occupier_strategy_tree",
        "version":     2,
        "source":      "ecmd_*.csv",
        "feature_names": feature_names,
        "classes":     class_names,
        "log1p_features": sorted(ECMD_LOG1P),
        "tree": tree_to_dict(dt, feature_names, class_names),
    }
    tree_path = os.path.join(out_dir, "occupier_strategy_tree.json")
    with open(tree_path, "w") as f:
        json.dump(tree_json, f, indent=2)
    print(f"  occupier_strategy_tree.json  →  {tree_path}")

    # Export encoders (occupier_cmd_encoders.json — matches LearnedOccupierCommanderModel)
    vocab = {col: {v: int(i) for i, v in enumerate(le.classes_)}
             for col, le in encoders.items()}
    enc_path = os.path.join(out_dir, "occupier_cmd_encoders.json")
    with open(enc_path, "w") as f:
        json.dump(vocab, f, indent=2)
    print(f"  occupier_cmd_encoders.json   →  {enc_path}")

    # Importance
    if importances:
        imp_path = os.path.join(out_dir, "occupier_strategy_importance.json")
        with open(imp_path, "w") as f:
            json.dump([{"feature": fn, "importance": round(float(s), 5)}
                       for fn, s in importances], f, indent=2)

    # Activate
    import shutil
    active_dir = os.path.join(HERE, "active_models")
    os.makedirs(active_dir, exist_ok=True)
    shutil.copy(tree_path, os.path.join(active_dir, "occupier_strategy_tree.json"))
    shutil.copy(enc_path,  os.path.join(active_dir, "occupier_cmd_encoders.json"))
    print(f"  Activated → active_models/\n")


# =============================================================================
# 2. Filter & weight
# =============================================================================

def filter_objective_rows(rows):
    """Keep only rows where objective_type is a meaningful, non-empty value."""
    out = [r for r in rows if r.get("objective_type") not in SKIP_OBJECTIVE_VALUES]
    if not out:
        sys.exit(
            "No rows with a valid objective_type found.\n"
            "Check that guard CSV files include commander objective fields.\n"
            "objective_type must be populated by OccupierCommandSystem."
        )
    return out


def row_weight(row):
    """
    Weight training examples by game outcome.

    guard_win      → 3.0   (positive signal — this objective+state won)
    timeout        → 0.8   (weak signal — neither side clearly won)
    guard_loss     → 0.35  (negative but useful — keep for contrast)

    Modifiers:
    • objective_completion_fraction boosts weight when the objective was
      progressing well (mission-aligned behaviour, not just luck)
    • Penalty when objective required many retries (may have been a bad fit)
    """
    outcome    = row.get("outcome", "")
    completion = safe_float(row.get("objective_completion_fraction", 0.0))
    failed     = safe_float(row.get("objective_failed_attempts", 0.0))

    if outcome == "guard_win":
        base = 3.0
    elif outcome == "timeout":
        base = 0.8
    else:
        base = 0.35

    w = base + 0.4 * min(1.0, completion) - 0.15 * min(2.0, math.log1p(max(0.0, failed)))
    return max(0.05, w)


# =============================================================================
# 3. Feature engineering
# =============================================================================

def build_feature_matrix(rows, encoders=None, fit_encoders=True):
    if encoders is None:
        encoders = {}

    if fit_encoders:
        for col in CATEGORICAL_FEATURES:
            vals = [r.get(col, "") for r in rows]
            le = LabelEncoder()
            le.fit(vals)
            encoders[col] = le

    X_rows = []
    for row in rows:
        vec = []
        for col in CATEGORICAL_FEATURES:
            le = encoders[col]
            v = row.get(col, "")
            try:
                code = int(le.transform([v])[0])
            except ValueError:
                code = -1
            vec.append(float(code))
        for col in NUMERIC_FEATURES:
            val = safe_float(row.get(col, 0.0))
            if col in LOG1P_FEATURES:
                val = math.log1p(max(0.0, val))
            vec.append(val)
        X_rows.append(vec)

    feature_names = CATEGORICAL_FEATURES + NUMERIC_FEATURES
    return np.array(X_rows, dtype=np.float32), feature_names, encoders


def build_labels(rows):
    labels = [r.get("objective_type", "unknown") for r in rows]
    classes = sorted(set(labels))
    c2i = {c: i for i, c in enumerate(classes)}
    i2c = {i: c for c, i in c2i.items()}
    y = np.array([c2i[lbl] for lbl in labels], dtype=np.int64)
    return y, c2i, i2c


# =============================================================================
# 4. Diagnostics
# =============================================================================

def print_dataset_summary(all_rows, train_rows):
    print("── Occupier dataset summary ──────────────────────────────────\n")
    print(f"  All rows:              {len(all_rows):>7}")
    print(f"  With objective_type:   {len(train_rows):>7}  ({fmt_pct(len(train_rows), len(all_rows))})")

    print("\n  Objective distribution:")
    for obj, n in Counter(r.get("objective_type") for r in train_rows).most_common():
        print(f"    {obj or '(empty)':<26} {n:>7}  ({fmt_pct(n, len(train_rows))})")

    print("\n  Outcome distribution within objective rows:")
    for outcome, n in Counter(r.get("outcome", "unknown") for r in train_rows).most_common():
        print(f"    {outcome:<26} {n:>7}  ({fmt_pct(n, len(train_rows))})")

    print("\n  Mission type distribution:")
    for mt, n in Counter(r.get("mission_type", "unknown") for r in train_rows).most_common():
        print(f"    {mt:<26} {n:>7}  ({fmt_pct(n, len(train_rows))})")
    print()


def print_objective_by_outcome(rows):
    print("── Objective type × outcome ──────────────────────────────────\n")
    by_obj = defaultdict(Counter)
    totals = Counter()
    for r in rows:
        obj     = r.get("objective_type", "unknown") or "unknown"
        outcome = r.get("outcome", "unknown") or "unknown"
        by_obj[obj][outcome] += 1
        totals[obj] += 1

    header = f"  {'objective_type':<26} {'n':>7}  guard_win%  timeout%  loss%"
    print(header)
    for obj, total in totals.most_common():
        c   = by_obj[obj]
        win = c.get("guard_win", 0)
        tmo = c.get("timeout", 0)
        los = c.get("guard_loss", 0)
        print(f"  {obj:<26} {total:>7}  {fmt_pct(win,total):>9}  "
              f"{fmt_pct(tmo,total):>8}  {fmt_pct(los,total):>5}")
    print()


def print_objective_by_mission(rows):
    print("── Objective distribution by mission type ────────────────────\n")
    by_mission = defaultdict(Counter)
    totals = Counter()
    for r in rows:
        mission = r.get("mission_type", "unknown") or "unknown"
        obj     = r.get("objective_type", "unknown") or "unknown"
        by_mission[mission][obj] += 1
        totals[mission] += 1

    for mission, total in totals.most_common():
        top  = by_mission[mission].most_common(5)
        desc = ", ".join(f"{obj}:{fmt_pct(n, total)}" for obj, n in top)
        print(f"  {mission:<22} n={total:>7}  {desc}")
    print()


# =============================================================================
# 5. Tree export
# =============================================================================

def tree_to_dict(clf, feature_names, class_names):
    tree = clf.tree_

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
        # Undo log1p so GDScript thresholds compare against raw values
        if fname in LOG1P_FEATURES:
            threshold = math.expm1(threshold)
        return {
            "feature":   fname,
            "threshold": round(threshold, 4),
            "left":      recurse(left),
            "right":     recurse(right),
        }

    classes = class_names
    return recurse(0)


# =============================================================================
# 6. Training
# =============================================================================

def train_strategy_model(X, y, weights, feature_names, class_names, max_depth, seed):
    print("=" * 62)
    print("MODEL — Occupier commander: objective type selection")
    print("=" * 62)
    print(f"  Samples:  {len(y)}")
    print(f"  Classes:  {class_names}\n")

    class_counts = Counter(y)
    n_splits = min(5, min(class_counts.values()))

    importances = []
    gb = None

    if n_splits >= 2:
        cv = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)

        print("  Training GradientBoostingClassifier (diagnosis)…")
        gb = GradientBoostingClassifier(random_state=seed)
        scores = cross_val_score(gb, X, y, scoring="f1_macro", cv=cv)
        print(f"  {n_splits}-fold macro-F1: {scores.mean():.3f} ± {scores.std():.3f}\n")
        gb.fit(X, y, sample_weight=weights)

        importances = sorted(
            zip(feature_names, gb.feature_importances_),
            key=lambda kv: kv[1], reverse=True
        )
        print("  Feature importances (GBM, top 16):")
        for fname, score in importances[:16]:
            bar = "█" * int(score * 120)
            print(f"    {fname:<34} {score:.4f}  {bar}")
        print()
    else:
        print(f"  ⚠  Not enough samples per class for cross-validation "
              f"(min class count={min(class_counts.values())}).\n"
              "     Run more bulk simulations, then re-train.\n")

    print(f"  Training shallow DecisionTree (depth={max_depth}) for export…")
    dt = DecisionTreeClassifier(
        max_depth=max_depth,
        min_samples_leaf=20,
        class_weight="balanced",
        random_state=seed,
    )

    if n_splits >= 2:
        cv = StratifiedKFold(n_splits=n_splits, shuffle=True, random_state=seed)
        cv_scores = cross_val_score(dt, X, y, scoring="f1_macro", cv=cv)
        print(f"  {n_splits}-fold macro-F1 (tree): {cv_scores.mean():.3f} ± {cv_scores.std():.3f}\n")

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
    print("  Features used by exported occupier strategy tree:")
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
        description="Train occupier/enemy commander strategy and objective models."
    )
    parser.add_argument("--data", default=DATASETS_DIR,
                        help="Directory containing ecmd_*.csv and guard_*.csv logs.")
    parser.add_argument("--pattern", default="guard_*.csv",
                        help="Glob pattern for per-guard CSV files (Model 2).")
    parser.add_argument("--out", default=MODELS_DIR,
                        help="Output directory for exported model files.")
    parser.add_argument("--max-depth", type=int, default=7,
                        help="Max depth for exported decision tree.")
    parser.add_argument("--seed", type=int, default=7, help="Random seed.")
    args = parser.parse_args()

    # ── Model 1: group strategy (ecmd_*.csv) ─────────────────────────────────
    train_ecmd_strategy_model(args.data, args.out, args.max_depth, args.seed)

    # ── Model 2: per-guard objective type (guard_*.csv) ───────────────────────
    rows, paths = load_csvs(args.data, args.pattern, required=False)
    if not rows:
        print("No guard_*.csv files found — skipping objective model.\n")
        return
    train_rows  = filter_objective_rows(rows)

    print_dataset_summary(rows, train_rows)
    print_objective_by_outcome(train_rows)
    print_objective_by_mission(train_rows)

    print("── Building feature matrix ───────────────────────────────────\n")
    X, feature_names, encoders = build_feature_matrix(train_rows, fit_encoders=True)
    y, c2i, i2c = build_labels(train_rows)
    class_names = [i2c[i] for i in range(len(i2c))]
    weights     = np.array([row_weight(r) for r in train_rows], dtype=np.float32)
    print(f"  Features ({len(feature_names)}): {feature_names}\n")

    dt, importances = train_strategy_model(
        X=X, y=y, weights=weights,
        feature_names=feature_names,
        class_names=class_names,
        max_depth=args.max_depth,
        seed=args.seed,
    )

    os.makedirs(args.out, exist_ok=True)

    # --- Tree JSON ---
    tree_json = {
        "model_type": "occupier_strategy_tree",
        "version":    1,
        "feature_names": feature_names,
        "classes":    class_names,
        "log1p_features": sorted(LOG1P_FEATURES),
        "tree":       tree_to_dict(dt, feature_names, class_names),
    }
    # Model 2 output uses "objective" prefix to distinguish from Model 1's "strategy" files.
    tree_path = os.path.join(args.out, "occupier_objective_tree.json")
    with open(tree_path, "w") as f:
        json.dump(tree_json, f, indent=2)

    # --- Encoders ---
    vocab = {}
    for col, le in encoders.items():
        vocab[col] = {v: int(i) for i, v in enumerate(le.classes_)}
    enc_path = os.path.join(args.out, "occupier_strategy_encoders.json")
    with open(enc_path, "w") as f:
        json.dump(vocab, f, indent=2)

    # --- Feature importance ---
    imp_path = os.path.join(args.out, "occupier_strategy_importance.json")
    with open(imp_path, "w") as f:
        json.dump([{"feature": fn, "importance": round(float(s), 5)}
                   for fn, s in importances], f, indent=2)

    # --- Meta ---
    meta = {
        "source_files":        [os.path.basename(p) for p in paths],
        "n_rows_total":        len(rows),
        "n_rows_train":        len(train_rows),
        "feature_names":       feature_names,
        "categorical_features": CATEGORICAL_FEATURES,
        "numeric_features":    NUMERIC_FEATURES,
        "log1p_features":      sorted(LOG1P_FEATURES),
        "class_to_int":        c2i,
        "notes": [
            "Occupier/enemy commander model — predicts objective_type for guards.",
            "Rows weighted: guard_win=3.0, timeout=0.8, guard_loss=0.35.",
            "Trained on guard_*.csv files; see train_resistance_commander.py for the"
            " resistance-side equivalent.",
        ],
    }
    meta_path = os.path.join(args.out, "occupier_strategy_meta.json")
    with open(meta_path, "w") as f:
        json.dump(meta, f, indent=2)

    print("── Exporting Model 2 (per-guard objective) ───────────────────\n")
    print(f"  occupier_objective_tree.json     →  {tree_path}")
    print(f"  occupier_strategy_encoders.json  →  {enc_path}")
    print(f"  occupier_strategy_importance.json→  {imp_path}")
    print(f"  occupier_strategy_meta.json      →  {meta_path}")
    print("\n── Done ──────────────────────────────────────────────────────\n")


if __name__ == "__main__":
    main()
