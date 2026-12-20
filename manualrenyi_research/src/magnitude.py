"""Модель величины движения A(t,h) = |R(t,h)|: условное среднее и квантили."""
from __future__ import annotations

import numpy as np
import pandas as pd

from baselines import MagnitudeModel
from features import model_feature_sets
from stats_utils import magnitude_metrics, quantile_metrics
from walk_forward import chronological_masks, purge_train_mask

QUANTILES = (0.50, 0.75, 0.90, 0.95)


def magnitude_experiment(df: pd.DataFrame, horizon: int, cfg: dict,
                         feature_sets: dict | None = None) -> dict:
    sets = feature_sets or model_feature_sets(cfg)
    h = int(horizon)
    d = df[df["horizon"] == h].copy().sort_values("timestamp").reset_index(drop=True)
    m = (d["label_complete"] == 1) & np.isfinite(d["future_abs_return"])
    masks = chronological_masks(d["broker_time"], cfg)
    train_mask = purge_train_mask(d["broker_time"], masks["train"] & m.to_numpy(), h,
                                  cfg["split"]["validation_start"])
    val_mask = masks["validation"] & m.to_numpy()
    y_tr = d.loc[train_mask, "future_abs_return"].to_numpy(float)
    y_val = d.loc[val_mask, "future_abs_return"].to_numpy(float)
    if len(y_tr) < 100 or len(y_val) < 50:
        return {"horizon": h, "error": "insufficient data"}
    seed = int(cfg["split"]["random_seed"])
    res = {"horizon": h, "n_train": int(len(y_tr)), "n_validation": int(len(y_val)),
           "models": {}}
    # M0: безусловное распределение
    med0 = float(np.median(y_tr))
    mean0 = float(np.mean(y_tr))
    q0 = {str(q): float(np.quantile(y_tr, q)) for q in QUANTILES}
    m0 = {"median_pred": magnitude_metrics(y_val, np.full_like(y_val, med0)),
          "mean_pred": magnitude_metrics(y_val, np.full_like(y_val, mean0)),
          "quantiles": {str(q): quantile_metrics(y_val, np.full_like(y_val, q0[str(q)]), q)
                        for q in QUANTILES},
          "constant_median": med0, "constant_mean": mean0}
    res["models"]["M0"] = m0

    for name in ("M1", "M2", "M3"):
        cols = sets[name]
        X_tr = d.loc[train_mask, cols].to_numpy(float)
        X_val = d.loc[val_mask, cols].to_numpy(float)
        entry = {}
        # условное среднее (squared_error)
        mean_model = MagnitudeModel(loss="mean", seed=seed).fit(X_tr, y_tr)
        pred_mean = mean_model.predict(X_val)
        entry["mean_pred"] = magnitude_metrics(y_val, pred_mean)
        # медиана и квантили
        q_preds = {}
        for q in QUANTILES:
            qm = MagnitudeModel(loss="quantile", quantile=q, seed=seed).fit(X_tr, y_tr)
            pq = qm.predict(X_val)
            q_preds[str(q)] = pq
            entry[f"quantile_{q}"] = quantile_metrics(y_val, pq, q)
        entry["quantiles"] = {
            str(q): quantile_metrics(y_val, q_preds[str(q)], q) for q in QUANTILES
        }
        entry["median_pred"] = magnitude_metrics(y_val, q_preds["0.5"])
        # ошибка оценки волатильности: корреляция прогноза и факта
        entry["vol_error"] = {
            "mae_median": entry["median_pred"]["MAE"],
            "spearman_median": entry["median_pred"]["spearman"],
        }
        res["models"][name] = entry
    return res
