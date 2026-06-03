#!/usr/bin/env python3
"""
train_action_params.py  —  Learn behavioral parameters from simulation data.

Reads every CSV from resistance_3d/datasets/, fits one regression tree per
behavioral parameter, and exports param_trees.json that GDScript's
LearnedParamModel can load and query.

Approach
--------
Each parameter (danger_tolerance, max_hide_ticks, etc.) is treated as a
regression target.  We train only on records from *successful* runs so the
model learns "what parameter values did operatives that succeeded use, in
each situational context?"

This is behavioral cloning from successful trajectories.  The key insight:
because bulk-sim runs use ActionParamSet.randomize_for_exploration(), each
run samples different param values.  Successful runs with particular param
values in particular contexts provide the training signal.

Output
------
datasets/models/param_trees.json   — one regression tree per parameter
datasets/models/param_importance.json
"""

import csv
import json
import glob
import os
import sys
import math
from collections import defaultdict

try:
    import numpy as np
    from sklearn.tree import DecisionTreeRegressor
    from sklearn.ensemble import RandomForestRegressor, ExtraTreesRegressor, GradientBoostingRegressor
    from sklearn.preprocessing import StandardScaler
    from sklearn.model_selection import cross_val_score, KFold
    from sklearn.metrics import mean_absolute_error
except ImportError:
    sys.exit("scikit-learn not found.  Run:  pip3 install scikit-learn numpy")

try:
    import torch
    import torch.nn as nn
    from torch.utils.data import DataLoader, TensorDataset
except ImportError:
    torch = None
    nn = None
    DataLoader = None
    TensorDataset = None

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
HERE         = os.path.dirname(os.path.abspath(__file__))
DATASETS_DIR = os.path.join(HERE, "datasets")
MODELS_DIR   = os.path.join(DATASETS_DIR, "models")
os.makedirs(MODELS_DIR, exist_ok=True)

# ---------------------------------------------------------------------------
# Parameters to learn
# ---------------------------------------------------------------------------
PARAM_COLS = [
    "param_danger_tolerance",
    "param_danger_path_limit",
    "param_max_hide_ticks",
    "param_evade_min_clear_ticks",
    "param_belief_map_danger_scale",
    "param_belief_conf_threshold",
    "param_recon_duration_mult",
]

# Strip "param_" prefix → JSON key names (match ActionParamSet field names)
PARAM_NAMES = {col: col[len("param_"):] for col in PARAM_COLS}

# ---------------------------------------------------------------------------
# Feature configuration (same as train_model.py for encoder compatibility)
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

# Heavy-tail features log1p-scaled during training (must match GDScript decode).
LOG1P_FEATURES = {"danger_cur", "next_tile_danger", "belief_spread"}

# Columns that are identifiers, leakage, or targets — never features.
DROP_COLS = {"run", "tick", "op_id", "pos_x", "pos_y",
             "state_after", "result", "turns_remaining", "fail_reason"}

FALSE_STRINGS = {"0", "false", "no", "none", ""}

MODEL_CHOICES = ["tree", "random_forest", "extra_trees", "gradient_boosting", "mlp"]
EXPORT_MODEL = "tree"

# ---------------------------------------------------------------------------
# 1. Load CSVs
# ---------------------------------------------------------------------------

def load_rows(data_dir: str = DATASETS_DIR, pattern: str = "bulk_*.csv") -> list[dict]:
    fpattern = os.path.join(data_dir, pattern)
    files = sorted(glob.glob(fpattern))
    files = [f for f in files if os.path.basename(f).startswith("bulk_")]
    if not files:
        sys.exit(f"No bulk CSV files found matching {fpattern}")
    rows = []
    for fpath in files:
        try:
            with open(fpath, newline="") as f:
                reader = csv.DictReader(f)
                for row in reader:
                    row["_source_file"] = os.path.basename(fpath)
                    rows.append(row)
        except UnicodeDecodeError:
            print(f"  Skipping non-text CSV-like file: {fpath}")
    print(f"Loaded {len(rows):,} rows from {len(files)} bulk file(s)")
    return rows


# ---------------------------------------------------------------------------
# 2. Pre-process
# ---------------------------------------------------------------------------

def build_encoders(rows: list[dict]) -> dict:
    """Build label→int encoders for categorical features (shared with train_model.py)."""
    enc_path = os.path.join(MODELS_DIR, "encoders.json")
    if os.path.exists(enc_path):
        with open(enc_path) as f:
            return json.load(f)
    # Build from data (fallback if encoders.json not yet generated by train_model.py)
    encoders = {}
    for col in CATEGORICAL_FEATURES:
        vocab = sorted({str(r.get(col, "")) for r in rows})
        encoders[col] = {v: i for i, v in enumerate(vocab)}
    return encoders


def encode_row(row: dict, encoders: dict) -> dict | None:
    """Return a flat float dict for one row, or None if any required field is missing."""
    out = {}
    for col in CATEGORICAL_FEATURES:
        val = str(row.get(col, ""))
        enc = encoders.get(col, {})
        out[col] = float(enc.get(val, -1))
    for col in NUMERIC_FEATURES:
        raw = row.get(col, "")
        if raw == "" or raw is None:
            return None
        try:
            v = float(raw)
        except ValueError:
            return None
        if col in LOG1P_FEATURES:
            v = math.log1p(max(v, 0.0))
        out[col] = v
    return out


def check_param_variance(rows: list[dict]) -> None:
    """Warn when param columns have no variance (all defaults — exploration not active)."""
    for col in PARAM_COLS:
        vals = set(r.get(col, "") for r in rows if r.get(col, "") != "")
        if len(vals) <= 1:
            print(f"  WARNING: {col} has no variance ({vals}) — "
                  "enable exploration noise in bulk sim for meaningful training.")


# ---------------------------------------------------------------------------
# 3. Regression tree → JSON
# ---------------------------------------------------------------------------

def regression_tree_to_dict(clf: DecisionTreeRegressor,
                             feature_names: list[str],
                             success_mask: np.ndarray) -> dict:
    """
    Serialise a sklearn DecisionTreeRegressor to a plain nested dict.

    Leaf: {"leaf": float_value, "prob": success_fraction, "samples": int}
    Split: {"feature": name, "threshold": float, "left": {...}, "right": {...}}
    """
    tree = clf.tree_

    def _node(idx, sample_indices):
        is_leaf = tree.children_left[idx] == -1
        if is_leaf:
            value   = float(tree.value[idx][0][0])
            n       = len(sample_indices)
            # "prob" = fraction of samples at this leaf that are from success runs
            succ    = float(success_mask[sample_indices].sum()) / n if n > 0 else 0.0
            return {
                "leaf":    round(value, 4),
                "prob":    round(succ,  3),
                "samples": int(tree.n_node_samples[idx]),
            }
        fname = feature_names[tree.feature[idx]]
        thresh = float(tree.threshold[idx])
        # Undo log1p for heavy-tail features (mirrors GDScript _encode_feature)
        if fname in LOG1P_FEATURES:
            thresh = math.expm1(thresh)

        # Split the sample indices for child nodes
        feat_idx = feature_names.index(fname)
        # We don't actually propagate the indices (too expensive) — use node's own
        # sample count as approximation for the success fraction calculation.
        # This is a simplification; for exact fractions, propagate indices.
        left_idx  = sample_indices   # placeholder — actual split unknown at export time
        right_idx = sample_indices

        return {
            "feature":   fname,
            "threshold": round(thresh, 4),
            "left":      _node(tree.children_left[idx],  left_idx),
            "right":     _node(tree.children_right[idx], right_idx),
        }

    # Use all sample indices as a placeholder (full propagation is expensive)
    all_idx = np.arange(len(success_mask))
    return _node(0, all_idx)


# Simpler version without index propagation (just uses node sample counts)
def regression_tree_to_dict_simple(clf: DecisionTreeRegressor,
                                   feature_names: list[str]) -> dict:
    tree = clf.tree_

    def _node(idx):
        is_leaf = tree.children_left[idx] == -1
        if is_leaf:
            value = float(tree.value[idx][0][0])
            n     = int(tree.n_node_samples[idx])
            # prob is estimated as n / total_samples (relative leaf popularity)
            prob  = round(n / max(1, int(tree.n_node_samples[0])), 3)
            return {
                "leaf":    round(value, 4),
                "prob":    prob,
                "samples": n,
            }
        fname  = feature_names[tree.feature[idx]]
        thresh = float(tree.threshold[idx])
        if fname in LOG1P_FEATURES:
            thresh = math.expm1(thresh)
        return {
            "feature":   fname,
            "threshold": round(thresh, 4),
            "left":      _node(tree.children_left[idx]),
            "right":     _node(tree.children_right[idx]),
        }

    return _node(0)


# ---------------------------------------------------------------------------
# 4. Model factory / comparison helpers
# ---------------------------------------------------------------------------

def make_regressor(model_name: str, n_samples: int, random_state: int = 42):
    """Create one of several tabular regressors for offline comparison."""
    # Cap at 200 so large high-success-rate datasets don't produce leaves so
    # large that all splits average out near the mean.  Without the cap,
    # 57 k success rows → min_leaf=1159 → tree predicts [3.8, 4.5] for a
    # parameter whose true range is [2.0, 6.9].
    min_leaf = max(20, min(200, n_samples // 50))

    if model_name == "tree":
        return DecisionTreeRegressor(
            max_depth=5,          # was 4; one extra level doubles available splits
            min_samples_leaf=min_leaf,
            random_state=random_state,
        )

    if model_name == "random_forest":
        return RandomForestRegressor(
            n_estimators=120,
            max_depth=8,
            min_samples_leaf=min_leaf,
            max_features="sqrt",
            n_jobs=-1,
            random_state=random_state,
        )

    if model_name == "extra_trees":
        return ExtraTreesRegressor(
            n_estimators=160,
            max_depth=8,
            min_samples_leaf=min_leaf,
            max_features="sqrt",
            n_jobs=-1,
            random_state=random_state,
        )

    if model_name == "gradient_boosting":
        return GradientBoostingRegressor(
            n_estimators=120,
            learning_rate=0.05,
            max_depth=3,
            min_samples_leaf=min_leaf,
            random_state=random_state,
        )

    if model_name == "mlp":
        raise ValueError("mlp is handled by train_torch_mlp_multioutput(), not make_regressor().")

    raise ValueError(f"Unknown model: {model_name}")


def model_feature_importance(model, feature_names: list[str]) -> dict:
    """Return feature importances where available. Neural models do not expose reliable importances here."""
    if not hasattr(model, "feature_importances_"):
        return {}

    fi = {feature_names[i]: round(float(v), 4)
          for i, v in enumerate(model.feature_importances_)
          if v > 0.005}
    return dict(sorted(fi.items(), key=lambda kv: -kv[1])[:8])


def evaluate_regressor(model_name: str,
                       X: np.ndarray,
                       y: np.ndarray,
                       cv_splits: int,
                       random_state: int = 42) -> dict:
    """Return cross-validated MAE and fitted train MAE for one non-neural regressor."""
    model = make_regressor(model_name, len(y), random_state=random_state)
    cv = KFold(n_splits=cv_splits, shuffle=True, random_state=random_state)
    cv_mae = -cross_val_score(
        model,
        X,
        y,
        cv=cv,
        scoring="neg_mean_absolute_error",
        n_jobs=-1,
    ).mean()
    model.fit(X, y)
    pred = model.predict(X)
    train_mae = mean_absolute_error(y, pred)
    return {
        "model": model_name,
        "cv_mae": round(float(cv_mae), 5),
        "train_mae": round(float(train_mae), 5),
        "pred_min": round(float(np.min(pred)), 5),
        "pred_max": round(float(np.max(pred)), 5),
        "pred_mean": round(float(np.mean(pred)), 5),
    }
# ---------------------------------------------------------------------------
# PyTorch MLP helpers (for multi-output parameter regression)
# ---------------------------------------------------------------------------

class TorchParamMLP(nn.Module):
    def __init__(self, in_dim: int, out_dim: int):
        super().__init__()
        self.net = nn.Sequential(
            nn.Linear(in_dim, 64),
            nn.ReLU(),
            nn.Linear(64, 32),
            nn.ReLU(),
            nn.Linear(32, out_dim),
        )

    def forward(self, x):
        return self.net(x)


def _standardize_train_val(X_train: np.ndarray,
                           Y_train: np.ndarray,
                           X_val: np.ndarray,
                           Y_val: np.ndarray):
    x_scaler = StandardScaler()
    y_scaler = StandardScaler()
    X_train_s = x_scaler.fit_transform(X_train).astype(np.float32)
    X_val_s = x_scaler.transform(X_val).astype(np.float32)
    Y_train_s = y_scaler.fit_transform(Y_train).astype(np.float32)
    Y_val_s = y_scaler.transform(Y_val).astype(np.float32)
    return X_train_s, Y_train_s, X_val_s, Y_val_s, x_scaler, y_scaler


def _fit_torch_mlp_once(X_train: np.ndarray,
                        Y_train: np.ndarray,
                        X_val: np.ndarray,
                        Y_val: np.ndarray,
                        epochs: int = 150,
                        batch_size: int = 512,
                        patience: int = 18,
                        random_state: int = 42):
    if torch is None:
        raise RuntimeError("PyTorch is not installed. Install it or avoid --model mlp / --compare-models.")

    torch.manual_seed(random_state)
    X_train_s, Y_train_s, X_val_s, Y_val_s, x_scaler, y_scaler = _standardize_train_val(
        X_train, Y_train, X_val, Y_val
    )

    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    model = TorchParamMLP(X_train_s.shape[1], Y_train_s.shape[1]).to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=1e-3, weight_decay=1e-4)
    loss_fn = nn.SmoothL1Loss()

    ds = TensorDataset(
        torch.from_numpy(X_train_s),
        torch.from_numpy(Y_train_s),
    )
    loader = DataLoader(ds, batch_size=batch_size, shuffle=True)

    X_val_t = torch.from_numpy(X_val_s).to(device)
    Y_val_t = torch.from_numpy(Y_val_s).to(device)

    best_state = None
    best_val = float("inf")
    bad_epochs = 0

    for _epoch in range(epochs):
        model.train()
        for xb, yb in loader:
            xb = xb.to(device)
            yb = yb.to(device)
            opt.zero_grad(set_to_none=True)
            loss = loss_fn(model(xb), yb)
            loss.backward()
            opt.step()

        model.eval()
        with torch.no_grad():
            val_loss = float(loss_fn(model(X_val_t), Y_val_t).detach().cpu().item())
        if val_loss < best_val - 1e-5:
            best_val = val_loss
            best_state = {k: v.detach().cpu().clone() for k, v in model.state_dict().items()}
            bad_epochs = 0
        else:
            bad_epochs += 1
            if bad_epochs >= patience:
                break

    if best_state is not None:
        model.load_state_dict(best_state)

    model.eval()
    with torch.no_grad():
        pred_s = model(X_val_t).detach().cpu().numpy()
    pred = y_scaler.inverse_transform(pred_s)
    return model, pred


def train_torch_mlp_multioutput(X: np.ndarray,
                                Y: np.ndarray,
                                param_names: list[str],
                                cv_splits: int,
                                random_state: int = 42) -> dict:
    """Train/evaluate one multi-output PyTorch MLP for all action parameters."""
    if torch is None:
        print("\n  MLP skipped: PyTorch is not installed.")
        return {}

    cv = KFold(n_splits=cv_splits, shuffle=True, random_state=random_state)
    fold_maes = []
    fold_pred_ranges = []

    for fold_i, (train_idx, val_idx) in enumerate(cv.split(X)):
        _model, pred = _fit_torch_mlp_once(
            X[train_idx], Y[train_idx], X[val_idx], Y[val_idx],
            random_state=random_state + fold_i,
        )
        mae = np.mean(np.abs(pred - Y[val_idx]), axis=0)
        fold_maes.append(mae)
        fold_pred_ranges.append({
            "min": np.min(pred, axis=0),
            "max": np.max(pred, axis=0),
            "mean": np.mean(pred, axis=0),
        })

    mean_mae = np.mean(np.vstack(fold_maes), axis=0)
    pred_min = np.mean(np.vstack([r["min"] for r in fold_pred_ranges]), axis=0)
    pred_max = np.mean(np.vstack([r["max"] for r in fold_pred_ranges]), axis=0)
    pred_mean = np.mean(np.vstack([r["mean"] for r in fold_pred_ranges]), axis=0)

    out = {}
    for i, name in enumerate(param_names):
        out[name] = {
            "cv_mae": round(float(mean_mae[i]), 5),
            "train_mae": None,
            "pred_min": round(float(pred_min[i]), 5),
            "pred_max": round(float(pred_max[i]), 5),
            "pred_mean": round(float(pred_mean[i]), 5),
            "note": "PyTorch multi-output MLP; trained once per fold for all parameters.",
        }
    return out
    model.fit(X, y)
    pred = model.predict(X)
    train_mae = mean_absolute_error(y, pred)
    return {
        "model": model_name,
        "cv_mae": round(float(cv_mae), 5),
        "train_mae": round(float(train_mae), 5),
        "pred_min": round(float(np.min(pred)), 5),
        "pred_max": round(float(np.max(pred)), 5),
        "pred_mean": round(float(np.mean(pred)), 5),
    }

# ---------------------------------------------------------------------------
# 5. Train
# ---------------------------------------------------------------------------

def train(rows: list[dict],
          encoders: dict,
          model_name: str = EXPORT_MODEL,
          compare_models: bool = False) -> tuple[dict, dict, dict]:
    """
    Returns (param_trees, importance_report, comparison_report).

    param_trees is still exported only for the shallow decision tree setup used
    by Godot. Other models are trained/evaluated for offline comparison only.
    """
    feature_names = CATEGORICAL_FEATURES + NUMERIC_FEATURES

    # Filter to success rows with param variance
    success_rows = [r for r in rows if r.get("result", "") == "success"]
    print(f"\nSuccess rows: {len(success_rows):,} / {len(rows):,} "
          f"({100 * len(success_rows) / max(1, len(rows)):.1f}%)")

    if len(success_rows) < 200:
        print("  WARNING: fewer than 200 success rows — model quality will be poor.")
        print("  Run more bulk sim episodes before training.")

    check_param_variance(success_rows)

    # Build feature matrix from success rows
    X_list, param_vals = defaultdict(list), defaultdict(list)
    for row in success_rows:
        encoded = encode_row(row, encoders)
        if encoded is None:
            continue
        # Check all param cols are present
        missing = False
        pv = {}
        for col in PARAM_COLS:
            v = row.get(col, "")
            if v == "":
                missing = True
                break
            try:
                pv[col] = float(v)
            except ValueError:
                missing = True
                break
        if missing:
            continue
        x_vec = [encoded[f] for f in feature_names]
        X_list["all"].append(x_vec)
        for col, val in pv.items():
            param_vals[col].append(val)

    if not X_list["all"]:
        sys.exit("No encodable success rows found — check CSV column names.")

    X = np.array(X_list["all"])
    print(f"\nTraining on {len(X):,} encodable success rows.")

    all_param_names = [PARAM_NAMES[col] for col in PARAM_COLS]
    Y_all = np.column_stack([np.array(param_vals[col]) for col in PARAM_COLS])
    cv_splits_global = max(2, min(5, len(X) // 50))

    mlp_comparison = {}
    if "mlp" in (MODEL_CHOICES if compare_models else [model_name]):
        print("\n  Training PyTorch multi-output MLP for all action parameters...")
        mlp_comparison = train_torch_mlp_multioutput(
            X,
            Y_all,
            all_param_names,
            cv_splits=cv_splits_global,
            random_state=42,
        )

    export_model_name = EXPORT_MODEL
    requested_models = [m for m in (MODEL_CHOICES if compare_models else [model_name]) if m != "mlp"]
    if export_model_name not in requested_models:
        requested_models = [export_model_name] + requested_models

    param_trees = {}
    importance = {}
    comparison = {}

    for col in PARAM_COLS:
        y = np.array(param_vals[col])
        param_name = PARAM_NAMES[col]

        if len(y) == 0 or y.std() < 1e-6:
            print(f"  {param_name}: skipped (no variance)")
            continue

        print(f"\n  {param_name}:")
        print(f"    range [{y.min():.3f}, {y.max():.3f}]  "
              f"mean {y.mean():.3f}  std {y.std():.3f}")

        cv_splits = max(2, min(5, len(X) // 50))
        comparison[param_name] = {}
        if param_name in mlp_comparison:
            comparison[param_name]["mlp"] = mlp_comparison[param_name]

        fitted_models = {}
        for candidate in requested_models:
            model = make_regressor(candidate, len(y), random_state=42)
            cv = KFold(n_splits=cv_splits, shuffle=True, random_state=42)
            cv_mae = -cross_val_score(
                model,
                X,
                y,
                cv=cv,
                scoring="neg_mean_absolute_error",
                n_jobs=-1,
            ).mean()
            model.fit(X, y)
            pred = model.predict(X)
            train_mae = mean_absolute_error(y, pred)
            comparison[param_name][candidate] = {
                "cv_mae": round(float(cv_mae), 5),
                "train_mae": round(float(train_mae), 5),
                "pred_min": round(float(np.min(pred)), 5),
                "pred_max": round(float(np.max(pred)), 5),
                "pred_mean": round(float(np.mean(pred)), 5),
            }
            fitted_models[candidate] = model

        ordered = sorted(comparison[param_name].items(), key=lambda kv: kv[1]["cv_mae"])
        print("    Model comparison by CV MAE:")
        for name, metrics in ordered:
            marker = "*" if name == model_name else " "
            train_mae = metrics.get("train_mae")
            train_mae_str = "n/a" if train_mae is None else f"{train_mae:.4f}"
            print(f"     {marker} {name:17s}  CV MAE {metrics['cv_mae']:.4f}  "
                  f"train MAE {train_mae_str:>7s}  "
                  f"pred [{metrics['pred_min']:.3f}, {metrics['pred_max']:.3f}]")

        if model_name == "mlp":
            selected_fi = {}
            print("    Top features (mlp): not available for PyTorch multi-output MLP")
        else:
            selected = fitted_models[model_name]
            selected_fi = model_feature_importance(selected, feature_names)
            if selected_fi:
                print(f"    Top features ({model_name}): {selected_fi}")
            else:
                print(f"    Top features ({model_name}): not available")
        importance[param_name] = selected_fi

        # Godot wiring intentionally remains shallow-tree-only.
        export_tree = fitted_models.get(export_model_name)
        if export_tree is None:
            export_tree = make_regressor(export_model_name, len(y), random_state=42)
            export_tree.fit(X, y)
        param_trees[param_name] = regression_tree_to_dict_simple(export_tree, feature_names)

    return param_trees, importance, comparison


# ---------------------------------------------------------------------------
# 6. Main
# ---------------------------------------------------------------------------

def main():
    import argparse

    print("=" * 60)
    print("train_action_params.py — Behavioral parameter learning")
    print("=" * 60)


    parser = argparse.ArgumentParser(description="Train behavioral parameter models from simulation data.")
    parser.add_argument("--data", default=DATASETS_DIR,
                        help="Directory containing bulk_*.csv files. Default: datasets/")
    parser.add_argument("--pattern", default="bulk_*.csv",
                        help="CSV glob pattern inside --data. Default: bulk_*.csv")
    parser.add_argument("--model", choices=MODEL_CHOICES, default=EXPORT_MODEL,
                        help=("Model architecture to evaluate as the selected comparison model. "
                              "Godot export remains a shallow tree regardless. Default: tree."))
    parser.add_argument("--compare-models", action="store_true",
                        help="Train/evaluate all supported model architectures for comparison.")
    args = parser.parse_args()

    rows     = load_rows(args.data, args.pattern)
    encoders = build_encoders(rows)
    param_trees, importance, comparison = train(
        rows,
        encoders,
        model_name=args.model,
        compare_models=args.compare_models,
    )

    if not param_trees:
        print("\nNo parameters trained — check that bulk-sim exploration is enabled.")
        sys.exit(1)

    # Write param_trees.json
    out_path = os.path.join(MODELS_DIR, "param_trees.json")
    with open(out_path, "w") as f:
        json.dump(param_trees, f, indent=2)
    print(f"\nWrote {out_path}")

    # Write importance report
    imp_path = os.path.join(MODELS_DIR, "param_importance.json")
    with open(imp_path, "w") as f:
        json.dump(importance, f, indent=2)
    print(f"Wrote {imp_path}")

    # Write model comparison report
    cmp_path = os.path.join(MODELS_DIR, "param_model_comparison.json")
    with open(cmp_path, "w") as f:
        json.dump(comparison, f, indent=2)
    print(f"Wrote {cmp_path}")

    # Activation: copy to active_models/
    active_dir = os.path.join(HERE, "active_models")
    os.makedirs(active_dir, exist_ok=True)
    import shutil
    dest = os.path.join(active_dir, "param_trees.json")
    shutil.copy(out_path, dest)
    print(f"Activated: copied to {dest}")
    print("\nRestart Godot to load the new parameter model.")


if __name__ == "__main__":
    main()
