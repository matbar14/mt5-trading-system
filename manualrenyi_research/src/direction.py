"""Модель направления: M0-M3, метрики и условные вероятности классов."""
from __future__ import annotations

import numpy as np
import pandas as pd

from baselines import CLASSES, DirectionModel, unconditional_direction_proba
from features import model_feature_sets
from stats_utils import calibration_curve_bins, direction_metrics
from walk_forward import chronological_masks, purge_train_mask


def direction_experiment(df: pd.DataFrame, horizon: int, cfg: dict,
                         feature_sets: dict | None = None) -> dict:
    """Обучает M0-M3 на train (2022-2024), оценивает на validation (2025)."""
    sets = feature_sets or model_feature_sets(cfg)
    h = int(horizon)
    d = df[df["horizon"] == h].copy()
    d = d.sort_values("timestamp").reset_index(drop=True)
    m = (d["label_complete"] == 1) & d["direction_class"].isin([-1.0, 0.0, 1.0])
    masks = chronological_masks(d["broker_time"], cfg)
    train_mask = masks["train"] & m.to_numpy()
    val_mask = masks["validation"] & m.to_numpy()
    train_mask = purge_train_mask(d["broker_time"], train_mask, h,
                                  cfg["split"]["validation_start"])
    y_tr = d.loc[train_mask, "direction_class"].astype(int).to_numpy()
    y_val = d.loc[val_mask, "direction_class"].astype(int).to_numpy()
    if len(y_tr) < 100 or len(y_val) < 50:
        return {"horizon": h, "error": "insufficient data"}

    p0 = unconditional_direction_proba(y_tr)
    res = {
        "horizon": h,
        "n_train": int(len(y_tr)),
        "n_validation": int(len(y_val)),
        "class_prior_train": {str(int(c)): float(p0[i]) for i, c in enumerate(CLASSES)},
        "models": {},
    }
    proba0 = np.tile(p0, (len(y_val), 1))
    m0 = direction_metrics(y_val, proba0)
    m0["calibration"] = calibration_curve_bins(y_val, proba0)
    res["models"]["M0"] = m0

    kind = cfg["models"].get("direction_model", "hgb")
    for name in ("M1", "M2", "M3"):
        cols = sets[name]
        X_tr = d.loc[train_mask, cols].to_numpy(float)
        X_val = d.loc[val_mask, cols].to_numpy(float)
        model = DirectionModel(kind=kind, seed=int(cfg["split"]["random_seed"]))
        model.fit(X_tr, y_tr)
        proba = model.predict_proba(X_val)
        met = direction_metrics(y_val, proba)
        met["calibration"] = calibration_curve_bins(y_val, proba)
        res["models"][name] = met
    return res
