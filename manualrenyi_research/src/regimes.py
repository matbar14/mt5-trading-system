"""Анализ результатов по рыночным режимам (волатильность, энтропия, сессия)."""
from __future__ import annotations

import numpy as np
import pandas as pd

from baselines import CLASSES, DirectionModel
from features import model_feature_sets
from stats_utils import direction_metrics, magnitude_metrics


def regime_labels(d: pd.DataFrame) -> dict[str, np.ndarray]:
    """Строит метки режимов по ATR-перцентилю, Renyi и сессии."""
    out = {}
    atr_pct = d["atr_percentile_2016"].to_numpy(float)
    out["vol_regime"] = np.where(atr_pct < 1 / 3, 0, np.where(atr_pct < 2 / 3, 1, 2))
    ren = d["renyi_norm_w25"].to_numpy(float)
    q = np.nanquantile(ren, [1 / 3, 2 / 3])
    out["entropy_regime"] = np.where(ren < q[0], 0, np.where(ren < q[1], 1, 2))
    out["session"] = d["session"].to_numpy(int)
    return out


def regime_report(d: pd.DataFrame, splits: dict, cfg: dict, horizon: int) -> dict:
    """Оценка моделей M1/M3 внутри каждого режима на test/validation."""
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    y_tr = d.loc[splits["train"], "direction_class"].astype(int).to_numpy()
    abs_tr = d.loc[splits["train"], "future_abs_return"].to_numpy(float)
    reg = regime_labels(d)
    res = {"horizon": horizon, "regimes": {}}
    for name in ("M1", "M3"):
        cols = sets[name]
        dm = DirectionModel(kind="hgb", seed=seed).fit(
            d.loc[splits["train"], cols].to_numpy(float), y_tr)
        from sklearn.ensemble import HistGradientBoostingRegressor
        mm = HistGradientBoostingRegressor(loss="absolute_error", max_iter=120, max_depth=4,
                                           learning_rate=0.05, min_samples_leaf=200,
                                           l2_regularization=1.0, random_state=seed).fit(
            d.loc[splits["train"], cols].to_numpy(float), abs_tr)
        entry = {}
        for rname, labels in reg.items():
            sub = {}
            for split in ("validation", "test"):
                mask = splits[split] & (labels == np.nanmedian(labels)) if False else splits[split]
                for rv in sorted(set(labels[np.isfinite(labels)])):
                    m = splits[split] & (labels == rv)
                    if m.sum() < 100:
                        continue
                    y = d.loc[m, "direction_class"].astype(int).to_numpy()
                    p = dm.predict_proba(d.loc[m, cols].to_numpy(float))
                    met = direction_metrics(y, p)
                    ya = d.loc[m, "future_abs_return"].to_numpy(float)
                    mp = mm.predict(d.loc[m, cols].to_numpy(float))
                    mag = magnitude_metrics(ya, mp)
                    sub.setdefault(split, {})[str(int(rv))] = {
                        "n": int(m.sum()),
                        "direction_log_loss": met["log_loss"],
                        "direction_mcc": met["mcc"],
                        "magnitude_MAE": mag["MAE"],
                        "magnitude_spearman": mag["spearman"],
                    }
            entry[rname] = sub
        res["regimes"][name] = entry
    return res
