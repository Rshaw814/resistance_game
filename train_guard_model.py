#!/usr/bin/env python3
"""
train_guard_model.py  —  Phase 2: Learn occupier (guard) behaviour from bulk data.

Reads every guard_*.csv from resistance_3d/datasets/, trains two models, prints
diagnostics, and exports both as JSON decision trees that GDScript can load and
traverse without any external libraries — matching the format used by the
resistance-side train_model.py.

Models
------
outcome_model  — Binary: will this guard win (stop the operative)?
                 Trained on all rows; target: outcome → guard_win(1) vs other(0).
                 Used in Phase 3 to bias guard scoring toward winning situations
                 (e.g. "should I pursue hard or hold position?").

action_model   — Multi-class: what action should the guard take next?
                 Trained on guard_win rows at non-trivial decision points
                 (rows where the guard is not simply patrolling in both before
                 and after columns, capturing all escalation/de-escalation choices).
                 Target: action_after  →  patrol / investigate / pursue / engage /
                                          sweep / return.
                 Used to sharpen guard escalation thresholds beyond hand-crafted
                 Boltzmann scoring.

Output  (datasets/models/)
------
  guard_outcome_tree.json     — shallow tree (depth 5)
  guard_action_tree.json      — shallow tree (depth 6, one extra for 6-class problem)
  guard_feature_importance.json
  guard_encoders.json         — label-encoder vocab for GDScript inference
  guard_meta.json             — feature order, log-scale flags

Command/objective features
--------------------------
The guard CSV now includes commander-assigned objective fields.  We include
objective_type as a categorical feature and objective_priority/objective_age/
objective_score_so_far as numeric features.  objective_id is intentionally not
used as a feature because it is a high-cardinality identifier and would promote
overfitting to individual orders rather than learning objective semantics.
"""

import csv
import json
import glob
import os
import sys
import math
from collections import Counter, defaultdict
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

# Categorical columns → integer-encoded before training.
#
# NOTE: alert_state is intentionally EXCLUDED here.  It is a direct derivative
# of current_action via PatrolAgent.ACTION_TO_STATE:
#   patrol → patrol, investigate → curious, pursue/engage → hunting,
#   sweep → sweeping, return → cautious_return
# Including it gives the model a 99.6%-accurate shortcut that matches
# action_after trivially (sweeping→sweep 100%, hunting→pursue 89%, etc.).
# The action model would just learn to stay in the same state — the hand-
# crafted scoring already does that.  What we want the model to learn is
# WHEN to transition, which requires belief quality and suspicion signals.
CATEGORICAL_FEATURES = [
    "mission_type",
    "guard_type",
    "rank",
    "action_before",   # what state the guard IS IN  (before this tick)
    "objective_type",  # commander-assigned objective semantic label
]

# Numeric columns used directly (some log-scaled, see LOG1P_FEATURES).
NUMERIC_FEATURES = [
    "alert_tier",
    "suspicion",
    "belief_conf",
    "belief_eff_conf",
    "belief_radius",
    "cleared_zones_n",
    "belief_active",
    "in_cover",
    "is_peeking",
    "dist_to_belief",
    "pers_aggression",
    "pers_caution",
    "pers_alertness",
    "alive_guards_n",
    "operative_hp_frac",
    "ticks_remaining",
    "objective_priority",
    "objective_age",
    "objective_score_so_far",
    "objective_completion_fraction",
    "objective_distance",
    "objective_recent_progress",
    "objective_failed_attempts",
    "objective_reassignments",
]

# Heavy right-tail columns that benefit from log compression.
LOG1P_FEATURES = {
    "dist_to_belief", "ticks_remaining", "objective_age",
    "objective_distance", "objective_failed_attempts", "objective_reassignments",
}

# Columns present in the CSV that are NOT fed into the feature matrix.
# (Documentation only — build_feature_matrix pulls from CATEGORICAL/NUMERIC lists
#  directly and never references this set.)
DROP_COLS = {
    "run", "tick", "tick_in_run", "guard_id", "group_id",
    "last_saw_msec_ago",  # wall-clock ms — unreliable/meaningless in bulk mode
    "action_after",       # target variable, not a feature
    "outcome",            # target variable, not a feature
    "op_result",          # duplicate / target-adjacent
    "objective_id",       # high-cardinality identifier; use objective_type/priority/age/score instead
}

# Action model filter: keep ONLY rows where the guard changed action.
#
# Self-loop rows (action_before == action_after) make up ~93% of data.
# Including them would teach the model "stay in your current state" — the
# hand-crafted scoring already handles that.  The interesting signal is
# WHEN and WHY guards transition, so we train on transitions only.
# As a bonus, filtering to transitions also removes the action_before leakage
# that would otherwise let the model copy the self-loop by learning
# "if action_before=sweep → sweep" (97.6% of sweep rows self-loop).
def is_decision_point(row: dict) -> bool:
    return row.get("action_before", "") != row.get("action_after", "")


# =============================================================================
# 1. Load data
# =============================================================================

def load_guard_datasets(directory: str) -> list:
    rows = []
    csv_files = sorted(glob.glob(os.path.join(directory, "guard_*.csv")))
    if not csv_files:
        sys.exit(
            f"No guard CSV files found in {directory}\n"
            f"Run the game in bulk (B key) first to generate guard_*.csv data."
        )
    for path in csv_files:
        with open(path, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            batch = list(reader)
            print(f"  Loaded {len(batch):>7} rows  ←  {os.path.basename(path)}")
            rows.extend(batch)
    print(f"  Total rows:  {len(rows)}")
    _print_data_summary(rows)
    return rows


def _print_data_summary(rows: list) -> None:
    if not rows:
        return
    outcomes = Counter(r.get("outcome", "?") for r in rows)
    actions  = Counter(r.get("action_after", "?") for r in rows)
    missions = Counter(r.get("mission_type", "?") for r in rows)
    n_runs   = len(set(r.get("run", "?") for r in rows))
    n_guards = len(set(r.get("guard_id", "?") for r in rows))
    print(f"\n  Runs: {n_runs}   Unique guard IDs seen: {n_guards}")
    print("  Outcome distribution:")
    for k, v in outcomes.most_common():
        print(f"    {k:<15}  {v:>7}  ({100*v/len(rows):.1f}%)")
    print("  Action_after distribution:")
    for k, v in actions.most_common():
        print(f"    {k:<15}  {v:>7}  ({100*v/len(rows):.1f}%)")
    print("  Mission types:")
    for k, v in missions.most_common():
        print(f"    {k:<20}  {v:>7}")
    print()


def safe_float(val, default=0.0):
    try:
        f = float(val)
        return default if (math.isnan(f) or math.isinf(f)) else f
    except (ValueError, TypeError):
        return default


def safe_int(val, default=0):
    try:
        f = float(val)
        if math.isnan(f) or math.isinf(f):
            return default
        return int(f)
    except (ValueError, TypeError):
        return default


def _fmt_pct(n: int, denom: int) -> str:
    if denom <= 0:
        return "0.0%"
    return f"{100.0 * n / denom:.1f}%"


def _mean(values: list) -> float:
    return sum(values) / len(values) if values else 0.0


# =============================================================================
# 2. Feature engineering
# =============================================================================

def build_feature_matrix(rows: list, encoders: Optional[dict] = None,
                         fit_encoders: bool = True):
    """
    Returns (X: np.ndarray, feature_names: list[str], encoders: dict).
    fit_encoders=False uses the passed encoders as-is (inference mode).
    """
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

        # Categorical → integer code (unknown label → -1)
        for col in CATEGORICAL_FEATURES:
            le = encoders[col]
            v = row.get(col, "")
            try:
                code = int(le.transform([v])[0])
            except ValueError:
                code = -1
            vec.append(float(code))

        # Numeric, with optional log1p compression.
        # Some fields use -1 as a sentinel for "not active / not assigned".
        # log1p(-1) or lower is invalid, so clamp log-scaled features to 0.
        for col in NUMERIC_FEATURES:
            val = safe_float(row.get(col, 0))
            if col in LOG1P_FEATURES:
                val = max(val, 0.0)
                val = math.log1p(val)
            vec.append(val)

        X_rows.append(vec)

    feature_names = CATEGORICAL_FEATURES + NUMERIC_FEATURES
    return np.array(X_rows, dtype=np.float32), feature_names, encoders


# =============================================================================
# 2b. Commander/objective diagnostics
# =============================================================================

def print_commander_strategy_diagnostics(rows: list) -> None:
    """
    Print interpretable summaries of what commander objectives are doing.

    These diagnostics are intentionally separate from model metrics.  The goal is
    to answer design questions like:
      • Are different objective types actually producing different guard actions?
      • Which objectives correlate with guard wins vs losses/timeouts?
      • Do objective progress/distance/reassignment fields contain useful signal?
    """
    print("=" * 62)
    print("COMMANDER / OBJECTIVE STRATEGY DIAGNOSTICS")
    print("=" * 62)

    objective_rows = [r for r in rows if r.get("objective_type", "") not in ("", "none", "None", "null")]
    if not objective_rows:
        print("  No objective_type values found.  Commander objective logging is not active.\n")
        return

    print(f"  Rows with objective_type: {len(objective_rows)} / {len(rows)} "
          f"({_fmt_pct(len(objective_rows), len(rows))})\n")

    _print_objective_action_table(objective_rows)
    _print_objective_outcome_table(objective_rows)
    _print_objective_numeric_summary(objective_rows)
    _print_objective_transition_table(objective_rows)


def _print_objective_action_table(rows: list) -> None:
    by_obj = defaultdict(Counter)
    totals = Counter()
    for r in rows:
        obj = r.get("objective_type", "unknown") or "unknown"
        act = r.get("action_after", "unknown") or "unknown"
        by_obj[obj][act] += 1
        totals[obj] += 1

    print("  Action mix by objective_type:")
    for obj, total in totals.most_common():
        action_counts = by_obj[obj]
        top = action_counts.most_common(4)
        desc = ", ".join(f"{a}:{_fmt_pct(n, total)}" for a, n in top)
        print(f"    {obj:<22} n={total:>7}  {desc}")
    print()


def _print_objective_outcome_table(rows: list) -> None:
    by_obj = defaultdict(Counter)
    totals = Counter()
    for r in rows:
        obj = r.get("objective_type", "unknown") or "unknown"
        outcome = r.get("outcome", "unknown") or "unknown"
        by_obj[obj][outcome] += 1
        totals[obj] += 1

    print("  Outcome mix by objective_type:")
    for obj, total in totals.most_common():
        c = by_obj[obj]
        win = c.get("guard_win", 0)
        loss = c.get("guard_loss", 0)
        timeout = c.get("timeout", 0)
        print(f"    {obj:<22} n={total:>7}  guard_win:{_fmt_pct(win, total)}  "
              f"guard_loss:{_fmt_pct(loss, total)}  timeout:{_fmt_pct(timeout, total)}")
    print()


def _print_objective_numeric_summary(rows: list) -> None:
    fields = [
        "objective_priority",
        "objective_age",
        "objective_score_so_far",
        "objective_completion_fraction",
        "objective_distance",
        "objective_recent_progress",
        "objective_failed_attempts",
        "objective_reassignments",
    ]

    by_obj = defaultdict(list)
    for r in rows:
        by_obj[r.get("objective_type", "unknown") or "unknown"].append(r)

    print("  Objective numeric summary by objective_type:")
    header = (
        "    objective_type         n      comp    dist   progress  failed  reassign  score"
    )
    print(header)
    for obj, obj_rows in sorted(by_obj.items(), key=lambda kv: len(kv[1]), reverse=True):
        comp = _mean([safe_float(r.get("objective_completion_fraction", 0)) for r in obj_rows])
        dist_vals = [safe_float(r.get("objective_distance", -1), -1) for r in obj_rows]
        dist_vals = [v for v in dist_vals if v >= 0]
        dist = _mean(dist_vals)
        prog = _mean([safe_float(r.get("objective_recent_progress", 0)) for r in obj_rows])
        fail = _mean([safe_float(r.get("objective_failed_attempts", 0)) for r in obj_rows])
        reas = _mean([safe_float(r.get("objective_reassignments", 0)) for r in obj_rows])
        score = _mean([safe_float(r.get("objective_score_so_far", 0)) for r in obj_rows])
        print(f"    {obj:<20} {len(obj_rows):>7}  {comp:>7.3f} {dist:>7.2f} "
              f"{prog:>9.3f} {fail:>7.2f} {reas:>8.2f} {score:>7.2f}")
    print()


def _print_objective_transition_table(rows: list) -> None:
    trans_rows = [r for r in rows if is_decision_point(r)]
    if not trans_rows:
        print("  No action transitions found for objective transition diagnostics.\n")
        return

    by_obj = defaultdict(Counter)
    totals = Counter()
    for r in trans_rows:
        obj = r.get("objective_type", "unknown") or "unknown"
        before = r.get("action_before", "unknown") or "unknown"
        after = r.get("action_after", "unknown") or "unknown"
        by_obj[obj][f"{before}->{after}"] += 1
        totals[obj] += 1

    print("  Top action transitions by objective_type:")
    for obj, total in totals.most_common():
        top = by_obj[obj].most_common(5)
        desc = ", ".join(f"{k}:{_fmt_pct(v, total)}" for k, v in top)
        print(f"    {obj:<22} transitions={total:>6}  {desc}")
    print()


def print_feature_group_importance(importances: list) -> None:
    """Group GBM importances into interpretable commander/tactical buckets."""
    if not importances:
        return

    groups = {
        "mission_context": {"mission_type", "ticks_remaining"},
        "guard_identity": {"guard_type", "rank", "pers_aggression", "pers_caution", "pers_alertness"},
        "local_tactical_state": {"action_before", "alert_tier", "suspicion", "belief_conf",
                                 "belief_eff_conf", "belief_radius", "cleared_zones_n",
                                 "belief_active", "in_cover", "is_peeking", "dist_to_belief"},
        "force_balance": {"alive_guards_n", "operative_hp_frac"},
        "commander_objective": {"objective_type", "objective_priority", "objective_age",
                                "objective_score_so_far", "objective_completion_fraction",
                                "objective_distance", "objective_recent_progress",
                                "objective_failed_attempts", "objective_reassignments"},
    }

    scores = {name: 0.0 for name in groups}
    other = 0.0
    for fname, score in importances:
        placed = False
        for group_name, members in groups.items():
            if fname in members:
                scores[group_name] += float(score)
                placed = True
                break
        if not placed:
            other += float(score)

    print("  Feature importance grouped by model concept:")
    ranked = sorted(scores.items(), key=lambda kv: kv[1], reverse=True)
    for name, score in ranked:
        bar = "█" * int(score * 80)
        print(f"    {name:<24} {score:.4f}  {bar}")
    if other > 0:
        print(f"    {'other':<24} {other:.4f}")
    print()


# =============================================================================
# 3. Decision tree → JSON serialisation  (identical format to train_model.py)
# =============================================================================

def tree_to_dict(clf: DecisionTreeClassifier, feature_names: list) -> dict:
    """
    Recursively serialise a sklearn DecisionTree to a plain nested dict.

    Leaf:  {"leaf": "class_name", "prob": 0.75, "samples": 120}
    Split: {"feature": "suspicion", "threshold": 0.42,
            "left": {...}, "right": {...}}

    GDScript traversal (same as LearnedActionModel):
        if node.has("leaf"): return node["leaf"]
        if features[node["feature"]] <= node["threshold"]:
            return traverse(node["left"], features)
        else:
            return traverse(node["right"], features)
    """
    tree    = clf.tree_
    classes = [str(c) for c in clf.classes_]

    def _node(idx: int) -> dict:
        if tree.children_left[idx] == -1:   # leaf
            counts = tree.value[idx][0]
            total  = float(counts.sum())
            best_i = int(np.argmax(counts))
            prob   = float(counts[best_i] / total) if total > 0 else 0.0
            return {
                "leaf":    classes[best_i],
                "prob":    round(prob, 3),
                "samples": int(tree.n_node_samples[idx]),
            }
        fname     = feature_names[tree.feature[idx]]
        threshold = float(tree.threshold[idx])
        # Undo log1p so GDScript can compare against raw values
        if fname in LOG1P_FEATURES:
            threshold = math.expm1(threshold)
        return {
            "feature":   fname,
            "threshold": round(threshold, 4),
            "left":      _node(tree.children_left[idx]),
            "right":     _node(tree.children_right[idx]),
        }

    return _node(0)


# =============================================================================
# 4. Model training
# =============================================================================

def train_outcome_model(rows: list, X: np.ndarray, feature_names: list,
                        encoders: dict):
    """
    Binary classifier: guard_win (1) vs guard_loss / timeout (0).

    Returns (decision_tree, gradient_boosting, importances_list).
    """
    print("=" * 62)
    print("MODEL 1 — Outcome predictor  (guard_win vs other)")
    print("=" * 62)

    y = np.array([1 if r.get("outcome") == "guard_win" else 0 for r in rows])
    win_rate = y.mean()
    print(f"  Samples: {len(y)}   guard_win rate: {win_rate:.1%}\n")

    if win_rate == 0.0 or win_rate == 1.0:
        print("  ⚠  All samples have the same outcome — cannot train outcome model.\n")
        return None, None, []

    # GradientBoosting for feature importances
    print("  Training GradientBoostingClassifier (diagnosis)…")
    gb = GradientBoostingClassifier(n_estimators=200, max_depth=4,
                                    learning_rate=0.05, subsample=0.8,
                                    random_state=42)
    cv_gb = cross_val_score(gb, X, y, cv=min(5, _min_class_count(y)),
                            scoring="roc_auc")
    print(f"  5-fold ROC-AUC: {cv_gb.mean():.3f} ± {cv_gb.std():.3f}")
    gb.fit(X, y)

    imp = sorted(zip(feature_names, gb.feature_importances_),
                 key=lambda t: t[1], reverse=True)
    print("\n  Feature importances (GBM, top 14):")
    for fname, score in imp[:14]:
        bar = "█" * int(score * 200)
        print(f"    {fname:<28}  {score:.4f}  {bar}")

    print()
    print_feature_group_importance(imp)

    print("\n  Training shallow DecisionTree (depth=5) for export…")
    dt = DecisionTreeClassifier(max_depth=5, min_samples_leaf=30,
                                class_weight="balanced", random_state=42)
    cv_dt = cross_val_score(dt, X, y, cv=min(5, _min_class_count(y)),
                            scoring="roc_auc")
    print(f"  5-fold ROC-AUC: {cv_dt.mean():.3f} ± {cv_dt.std():.3f}")
    dt.fit(X, y)

    y_pred = dt.predict(X)
    print("\n  Classification report (train set — inspect distributions):")
    print(classification_report(y, y_pred,
                                target_names=["guard_loss/timeout", "guard_win"],
                                zero_division=0))
    return dt, gb, imp


def train_action_model(rows: list, feature_names: list, encoders: dict):
    """
    Multi-class: predict action_after ∈ {patrol, investigate, pursue, engage,
                                          sweep, return}.

    Filtered to:
      • guard_win runs only  (learn what winning guards do)
      • non-trivial decision points  (exclude pure patrol→patrol ticks)
    """
    print("=" * 62)
    print("MODEL 2 — Action model  (what should a winning guard do?)")
    print("=" * 62)

    good_rows = [
        r for r in rows
        if r.get("outcome") == "guard_win" and is_decision_point(r)
    ]
    total_win  = sum(1 for r in rows if r.get("outcome") == "guard_win")
    total_trans = sum(1 for r in rows if is_decision_point(r))
    print(f"  Total rows:         {len(rows)}")
    print(f"  guard_win rows:     {total_win}  ({100*total_win/max(len(rows),1):.1f}%)")
    print(f"  Transition rows:    {total_trans}  ({100*total_trans/max(len(rows),1):.1f}%)")
    print(f"  win + transition:   {len(good_rows)} rows kept for training\n")

    if len(good_rows) < 80:
        print("  ⚠  Not enough data for a reliable action model "
              f"(need ≥80 transition rows, have {len(good_rows)}).\n"
              "     Run more bulk simulations (try B key for 50+ runs).\n")
        return None

    X_good, _, _ = build_feature_matrix(good_rows, encoders, fit_encoders=False)
    y_good = np.array([r.get("action_after", "") for r in good_rows])

    dist = Counter(y_good)
    print("  Action distribution (decision-point rows, guard_win):")
    for action, n in dist.most_common():
        print(f"    {action:<15}  {n:>5}  ({100*n/len(y_good):.1f}%)")
    print()

    # Remove any empty / unexpected labels
    valid_actions = {"patrol", "investigate", "pursue", "engage", "sweep", "return"}
    mask   = np.array([a in valid_actions for a in y_good])
    X_filt = X_good[mask]
    y_filt = y_good[mask]

    if len(y_filt) < 50:
        print("  ⚠  Too few rows after filtering invalid labels.\n")
        return None

    # Class weights for the transition-only dataset.
    # After filtering to action_before != action_after the distribution
    # is much more balanced.  Mild up-weighting for rarer classes keeps
    # investigate/engage from being washed out by pursue/return.  Objective
    # features are now available to the tree, so future runs can learn whether
    # e.g. PROTECT_SITE should bias toward return/patrol while PURSUE_CONTACT
    # should bias toward pursue/engage.
    action_weights = {
        "patrol":      2,
        "investigate": 4,
        "pursue":      2,
        "engage":      3,
        "sweep":       2,
        "return":      2,
    }
    # Only keep weights for classes present in the filtered data
    present = set(y_filt)
    cw = {a: w for a, w in action_weights.items() if a in present}

    dt = DecisionTreeClassifier(max_depth=6, min_samples_leaf=15,
                                class_weight=cw, random_state=42)
    n_splits = min(5, _min_class_count(y_filt))
    if n_splits < 2:
        print("  ⚠  Not enough samples per class for cross-validation; "
              "fitting without CV.\n")
        dt.fit(X_filt, y_filt)
    else:
        cv = cross_val_score(dt, X_filt, y_filt, cv=n_splits, scoring="f1_macro")
        print(f"  {n_splits}-fold macro-F1: {cv.mean():.3f} ± {cv.std():.3f}")
        dt.fit(X_filt, y_filt)

    y_pred = dt.predict(X_filt)
    print("\n  Classification report (train set):")
    print(classification_report(y_filt, y_pred, zero_division=0))

    # Show which features the tree actually uses
    used = [(feature_names[i], round(float(imp), 4))
            for i, imp in enumerate(dt.feature_importances_) if imp > 0.0]
    used.sort(key=lambda t: t[1], reverse=True)
    print("  Features used by action tree:")
    for fname, score in used:
        bar = "▪" * int(score * 100)
        print(f"    {fname:<28}  {score:.4f}  {bar}")
    print()

    if used:
        print("  Action-tree commander-objective feature usage:")
        objective_used = [(f, s) for f, s in used if f.startswith("objective_")]
        if objective_used:
            for fname, score in objective_used:
                bar = "▪" * int(score * 100)
                print(f"    {fname:<28}  {score:.4f}  {bar}")
        else:
            print("    No objective_* features used by the exported action tree.")
            print("    Interpretation: local tactical state is still dominating immediate guard actions.")
            print("    If commander strategy should matter more, collect more post-objective-bias data")
            print("    or train a separate commander-order model instead of one per-guard action tree.")
        print()

    return dt


# =============================================================================
# Helpers
# =============================================================================

def _min_class_count(y) -> int:
    """Minimum samples per class — caps CV folds to avoid empty test splits."""
    c = Counter(y)
    return min(c.values()) if c else 1


# =============================================================================
# 5. Main
# =============================================================================

def main():
    print("\n── Loading guard datasets ───────────────────────────────────\n")
    rows = load_guard_datasets(DATASETS_DIR)

    print_commander_strategy_diagnostics(rows)

    print("── Building feature matrix ──────────────────────────────────\n")
    X, feature_names, encoders = build_feature_matrix(rows, fit_encoders=True)
    print(f"  Features ({len(feature_names)}): {feature_names}\n")

    # --- Train ---
    outcome_dt, outcome_gb, importances = train_outcome_model(
        rows, X, feature_names, encoders)
    print()
    action_dt = train_action_model(rows, feature_names, encoders)

    # --- Export ---
    print("\n── Exporting models ─────────────────────────────────────────\n")

    if outcome_dt is not None:
        outcome_tree = tree_to_dict(outcome_dt, feature_names)
        out_path = os.path.join(MODELS_DIR, "guard_outcome_tree.json")
        with open(out_path, "w") as f:
            json.dump(outcome_tree, f, indent=2)
        print(f"  guard_outcome_tree.json   →  {out_path}")

    if action_dt is not None:
        action_tree = tree_to_dict(action_dt, feature_names)
        act_path = os.path.join(MODELS_DIR, "guard_action_tree.json")
        with open(act_path, "w") as f:
            json.dump(action_tree, f, indent=2)
        print(f"  guard_action_tree.json    →  {act_path}")

    if importances:
        imp_path = os.path.join(MODELS_DIR, "guard_feature_importance.json")
        with open(imp_path, "w") as f:
            json.dump([{"feature": n, "importance": round(float(s), 5)}
                       for n, s in importances], f, indent=2)
        print(f"  guard_feature_importance.json  →  {imp_path}")

    # Encoder vocab (needed for GDScript inference in Phase 3)
    vocab = {}
    for col, le in encoders.items():
        vocab[col] = {v: int(i) for i, v in enumerate(le.classes_)}
    vocab_path = os.path.join(MODELS_DIR, "guard_encoders.json")
    with open(vocab_path, "w") as f:
        json.dump(vocab, f, indent=2)
    print(f"  guard_encoders.json       →  {vocab_path}")

    # Meta: feature order + scaling flags (GDScript needs these for inference)
    meta = {
        "log1p_features":      sorted(LOG1P_FEATURES),
        "feature_order":       feature_names,
        "categorical_features": CATEGORICAL_FEATURES,
        "numeric_features":    NUMERIC_FEATURES,
        "action_classes":      ["patrol", "investigate", "pursue",
                                "engage", "sweep", "return"],
        "objective_features":  ["objective_type", "objective_priority",
                                "objective_age", "objective_score_so_far",
                                "objective_completion_fraction", "objective_distance",
                                "objective_recent_progress", "objective_failed_attempts",
                                "objective_reassignments"],
    }
    meta_path = os.path.join(MODELS_DIR, "guard_meta.json")
    with open(meta_path, "w") as f:
        json.dump(meta, f, indent=2)
    print(f"  guard_meta.json           →  {meta_path}")

    print("\n── Done ─────────────────────────────────────────────────────\n")
    print("Next step (Phase 3): load guard_action_tree.json in GDScript")
    print("and inject additive biases into PatrolAgent._score_actions().")
    print("Make sure LearnedGuardModel.gd supplies the same objective")
    print("features listed in guard_meta.json during inference.\n")


if __name__ == "__main__":
    main()
