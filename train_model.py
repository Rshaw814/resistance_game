#!/usr/bin/env python3
"""
train_model.py  —  Phase 3: Learn from bulk simulation data.

Reads every CSV from resistance_3d/datasets/, trains two models, prints
diagnostics, and exports both as JSON decision trees that GDScript can
load and traverse without any external libraries.

Models
------
outcome_model  — Predict whether the current run will succeed (binary).
                 Trained on all rows; target: result (success/failed).
                 Used by the operative to gauge whether its strategy is on track.

action_model   — Predict the right state given current conditions.
                 Trained on rows from *successful* runs only at movement
                 decision points; target: state_after.
                 Used to sharpen hide/evade/move thresholds beyond the
                 current hand-crafted values.

Output
------
datasets/models/outcome_tree.json   — shallow tree (depth 5)
datasets/models/action_tree.json    — shallow tree (depth 5)
datasets/models/feature_importance.json
"""

import csv
import json
import glob
import os
import sys
import math
from typing import Optional

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------
try:
    import numpy as np
    from sklearn.tree import DecisionTreeClassifier
    from sklearn.ensemble import GradientBoostingClassifier
    from sklearn.preprocessing import LabelEncoder
    from sklearn.model_selection import StratifiedKFold, cross_val_score
    from sklearn.metrics import classification_report
except ImportError:
    sys.exit("scikit-learn not found.  Run:  pip3 install scikit-learn numpy")

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
HERE         = os.path.dirname(os.path.abspath(__file__))
DATASETS_DIR = os.path.join(HERE, "datasets")
MODELS_DIR   = os.path.join(DATASETS_DIR, "models")
os.makedirs(MODELS_DIR, exist_ok=True)

# ---------------------------------------------------------------------------
# Feature configuration
# ---------------------------------------------------------------------------
CATEGORICAL_FEATURES = ["mission_type", "res_role", "active_order", "state_before"]

NUMERIC_FEATURES = [
    "danger_cur", "next_tile_danger",
    "confidence", "known_guards_n", "alerted_n",
    "belief_tracked", "belief_spread",
    "obj_complete", "hp_frac",
    "turns_elapsed", "personality_risk",
    "alive_guards", "obj_dist", "ext_dist", "path_len",
]

# Columns to never use as features (identifiers, leakage, targets)
DROP_COLS = {"run", "tick", "op_id", "pos_x", "pos_y",
             "state_after", "result", "turns_remaining", "fail_reason"}

# Movement states where an actual hide/evade decision can be made.
# Used to filter rows for the action model.
MOVEMENT_STATES = {
    "move_to_objective", "move_to_extract", "follow_order",
    "hide_or_wait", "evade_contact",
}

# =============================================================================
# 1. Load data
# =============================================================================

def load_datasets(directory: str) -> list[dict]:
    rows = []
    csv_files = sorted(glob.glob(os.path.join(directory, "bulk_*.csv")))
    if not csv_files:
        sys.exit(f"No CSV files found in {directory}")
    for path in csv_files:
        with open(path, newline="") as f:
            reader = csv.DictReader(f)
            batch = list(reader)
            print(f"  Loaded {len(batch):>6} rows  ←  {os.path.basename(path)}")
            rows.extend(batch)
    print(f"  Total: {len(rows)} rows\n")
    return rows


def safe_float(val, default=0.0):
    try:
        return float(val)
    except (ValueError, TypeError):
        return default


# =============================================================================
# 2. Feature engineering
# =============================================================================

def build_feature_matrix(rows, encoders=None, fit_encoders=True):
    """
    Returns (X, feature_names, encoders).
    If fit_encoders=False the passed encoders dict is used as-is (inference mode).
    """
    if encoders is None:
        encoders = {}

    # Fit label encoders on all unique values.
    if fit_encoders:
        for col in CATEGORICAL_FEATURES:
            vals = [r.get(col, "") for r in rows]
            le = LabelEncoder()
            le.fit(vals)
            encoders[col] = le

    feature_names = []
    X_rows = []

    for row in rows:
        vec = []

        # Categorical → integer code
        for col in CATEGORICAL_FEATURES:
            le = encoders[col]
            v = row.get(col, "")
            try:
                code = le.transform([v])[0]
            except ValueError:
                code = -1   # unseen label during inference
            vec.append(float(code))

        # Numeric with log1p scaling for the danger scores (heavy right tail)
        for col in NUMERIC_FEATURES:
            val = safe_float(row.get(col, 0))
            if col in ("danger_cur", "next_tile_danger", "belief_spread"):
                val = math.log1p(val)
            vec.append(val)

        X_rows.append(vec)

    if not feature_names:
        feature_names = CATEGORICAL_FEATURES + NUMERIC_FEATURES

    return np.array(X_rows, dtype=np.float32), feature_names, encoders


# =============================================================================
# 3. Decision tree → JSON serialisation
# =============================================================================

def tree_to_dict(clf: DecisionTreeClassifier, feature_names: list[str]) -> dict:
    """
    Recursively serialise a sklearn DecisionTree to a plain nested dict.

    Leaf nodes:  {"leaf": "class_name", "prob": 0.75, "samples": 120}
    Split nodes: {"feature": "danger_cur", "threshold": 1.234,
                  "left": {...}, "right": {...}}

    GDScript traversal:
        if node.has("leaf"): return node["leaf"]
        if features[node["feature"]] <= node["threshold"]:
            return traverse(node["left"], features)
        else:
            return traverse(node["right"], features)
    """
    tree    = clf.tree_
    classes = [str(c) for c in clf.classes_]

    def _node(idx):
        is_leaf = tree.children_left[idx] == -1
        if is_leaf:
            counts  = tree.value[idx][0]
            total   = float(counts.sum())
            best_i  = int(np.argmax(counts))
            prob    = float(counts[best_i] / total) if total > 0 else 0.0
            return {
                "leaf":    classes[best_i],
                "prob":    round(prob, 3),
                "samples": int(tree.n_node_samples[idx]),
            }
        fname     = feature_names[tree.feature[idx]]
        threshold = float(tree.threshold[idx])
        # Undo log1p for danger/spread features so GDScript uses raw values
        if fname in ("danger_cur", "next_tile_danger", "belief_spread"):
            threshold = math.expm1(threshold)
        return {
            "feature":   fname,
            "threshold": round(threshold, 4),
            "left":      _node(tree.children_left[idx]),
            "right":     _node(tree.children_right[idx]),
        }

    return _node(0)


# =============================================================================
# 4. Train & evaluate
# =============================================================================

def train_outcome_model(rows, X, feature_names, encoders):
    print("=" * 60)
    print("MODEL 1 — Outcome predictor  (predict success vs failed)")
    print("=" * 60)

    y = np.array([1 if r["result"] == "success" else 0 for r in rows])
    pos_rate = y.mean()
    print(f"  Samples: {len(y)}   success rate: {pos_rate:.1%}\n")

    # --- Gradient Boosting for accurate feature importances ---
    print("  Training GradientBoostingClassifier (diagnosis only)…")
    gb = GradientBoostingClassifier(n_estimators=200, max_depth=4,
                                    learning_rate=0.05, subsample=0.8,
                                    random_state=42)
    cv_gb = cross_val_score(gb, X, y, cv=5, scoring="roc_auc")
    print(f"  5-fold ROC-AUC: {cv_gb.mean():.3f} ± {cv_gb.std():.3f}")
    gb.fit(X, y)

    # Feature importances from GBM
    imp = sorted(zip(feature_names, gb.feature_importances_),
                 key=lambda t: t[1], reverse=True)
    print("\n  Feature importances (GBM):")
    for fname, score in imp[:12]:
        bar = "█" * int(score * 200)
        print(f"    {fname:<25}  {score:.4f}  {bar}")

    # --- Shallow decision tree for export ---
    print("\n  Training shallow DecisionTree (depth=5) for export…")
    dt = DecisionTreeClassifier(max_depth=5, min_samples_leaf=30,
                                class_weight="balanced", random_state=42)
    cv_dt = cross_val_score(dt, X, y, cv=5, scoring="roc_auc")
    print(f"  5-fold ROC-AUC: {cv_dt.mean():.3f} ± {cv_dt.std():.3f}")
    dt.fit(X, y)

    # Evaluation on full set (for inspection only — not held-out)
    y_pred = dt.predict(X)
    print("\n  Classification report (train set — inspect distributions):")
    print(classification_report(y, y_pred, target_names=["failed", "success"],
                                zero_division=0))

    return dt, gb, imp


def train_action_model(rows, feature_names, encoders):
    print("=" * 60)
    print("MODEL 2 — Action model  (what should a winning operative do?)")
    print("=" * 60)

    # Filter: successful runs only, at movement decision points
    good_rows = [
        r for r in rows
        if r["result"] == "success"
        and r["state_before"] in MOVEMENT_STATES
    ]
    print(f"  Rows after filter: {len(good_rows)} "
          f"(from {len(rows)} total, successful runs × movement states)\n")
    if len(good_rows) < 200:
        print("  ⚠  Not enough data for a reliable action model. "
              "Run more bulk simulations.\n")
        return None

    X_good, _, _ = build_feature_matrix(good_rows, encoders, fit_encoders=False)
    y_good = np.array([r["state_after"] for r in good_rows])

    # Collapse rare states to keep the classifier clean
    ACTION_MAP = {
        "move_to_objective": "move",
        "move_to_extract":   "move",
        "follow_order":      "move",
        "hide_or_wait":      "hide",
        "evade_contact":     "evade",
        "recon_scan":        "recon",
        "plan_to_objective": "recon",   # replanning ≈ pausing to think
        "plan_to_extract":   "recon",
    }
    y_mapped = np.array([ACTION_MAP.get(s, "other") for s in y_good])

    from collections import Counter
    dist = Counter(y_mapped)
    print("  Action distribution (after mapping):")
    for action, n in dist.most_common():
        print(f"    {action:<8}  {n:>5}  ({100*n/len(y_mapped):.1f}%)")
    print()

    # Exclude 'other' — too sparse
    mask = y_mapped != "other"
    X_filt = X_good[mask]
    y_filt = y_mapped[mask]

    # Custom class weights instead of "balanced":
    # "balanced" gave hide a 44× multiplier (62% move / 1.4% hide) which caused 9
    # hide-leaf nodes and a precision of only 0.32 — model fires hide far too often.
    # These weights still up-weight rare classes but cap hide at 8× so it doesn't
    # dominate the tree.  evade×3 and recon×2 keep minority-class recall healthy.
    ACTION_WEIGHTS = {"evade": 3, "hide": 8, "move": 1, "recon": 2}

    dt = DecisionTreeClassifier(max_depth=5, min_samples_leaf=20,
                                class_weight=ACTION_WEIGHTS, random_state=42)
    cv = cross_val_score(dt, X_filt, y_filt, cv=5, scoring="f1_macro")
    print(f"  5-fold macro-F1: {cv.mean():.3f} ± {cv.std():.3f}")
    dt.fit(X_filt, y_filt)

    y_pred = dt.predict(X_filt)
    print("\n  Classification report (train set):")
    print(classification_report(y_filt, y_pred, zero_division=0))

    return dt


# =============================================================================
# 5. Main
# =============================================================================

def main():
    print("\n── Loading datasets ─────────────────────────────────────────\n")
    rows = load_datasets(DATASETS_DIR)

    print("── Building feature matrix ──────────────────────────────────\n")
    X, feature_names, encoders = build_feature_matrix(rows, fit_encoders=True)
    print(f"  Features: {len(feature_names)}")
    print(f"  Feature names: {feature_names}\n")

    # --- Train ---
    outcome_dt, outcome_gb, importances = train_outcome_model(
        rows, X, feature_names, encoders)
    print()
    action_dt = train_action_model(rows, feature_names, encoders)

    # --- Export ---
    print("\n── Exporting models ─────────────────────────────────────────\n")

    outcome_tree = tree_to_dict(outcome_dt, feature_names)
    outcome_path = os.path.join(MODELS_DIR, "outcome_tree.json")
    with open(outcome_path, "w") as f:
        json.dump(outcome_tree, f, indent=2)
    print(f"  outcome_tree.json  →  {outcome_path}")

    if action_dt is not None:
        action_tree = tree_to_dict(action_dt, feature_names)
        action_path = os.path.join(MODELS_DIR, "action_tree.json")
        with open(action_path, "w") as f:
            json.dump(action_tree, f, indent=2)
        print(f"  action_tree.json   →  {action_path}")

    # Feature importance summary
    imp_path = os.path.join(MODELS_DIR, "feature_importance.json")
    with open(imp_path, "w") as f:
        json.dump([{"feature": n, "importance": round(float(s), 5)}
                   for n, s in importances], f, indent=2)
    print(f"  feature_importance.json  →  {imp_path}")

    # Encoder vocab (needed for GDScript inference)
    vocab = {}
    for col, le in encoders.items():
        vocab[col] = {v: int(i) for i, v in enumerate(le.classes_)}
    vocab_path = os.path.join(MODELS_DIR, "encoders.json")
    with open(vocab_path, "w") as f:
        json.dump(vocab, f, indent=2)
    print(f"  encoders.json            →  {vocab_path}")

    # Log-scaling flags (GDScript needs to know which features to log1p)
    meta = {
        "log1p_features": ["danger_cur", "next_tile_danger", "belief_spread"],
        "feature_order":  feature_names,
        "categorical_features": CATEGORICAL_FEATURES,
        "numeric_features": NUMERIC_FEATURES,
    }
    meta_path = os.path.join(MODELS_DIR, "meta.json")
    with open(meta_path, "w") as f:
        json.dump(meta, f, indent=2)
    print(f"  meta.json                →  {meta_path}")

    print("\n── Done ─────────────────────────────────────────────────────\n")
    print("Next step: load outcome_tree.json + action_tree.json in GDScript")
    print("and wire them into ResistanceOperativeAgent._should_hide() and")
    print("the state machine to replace the hand-crafted thresholds.\n")


if __name__ == "__main__":
    main()
