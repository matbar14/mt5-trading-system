"""Проверка целостности данных и признаков."""
from __future__ import annotations

import numpy as np
import pandas as pd


def validate_features(features: pd.DataFrame, cfg: dict) -> dict:
    c = features["close"].to_numpy(float)
    o = features["open"].to_numpy(float)
    h = features["high"].to_numpy(float)
    l = features["low"].to_numpy(float)
    t = features["broker_time"]
    windows = [int(w) for w in cfg["windows"]]
    rep = {
        "rows": int(len(features)),
        "duplicates_timestamp": int(t.duplicated().sum()),
        "invalid_prices": int((features[["open", "high", "low", "close"]] <= 0).any(axis=1).sum()),
        "invalid_ohlc": int(((h < np.maximum(o, c)) | (l > np.minimum(o, c)) | (h < l)).sum()),
        "zero_volume": int((features["tick_volume"] <= 0).sum()),
        "missing_atr": int(features["atr"].isna().sum()),
        "missing_entropy": {f"w{w}": int(features[f"renyi_w{w}"].isna().sum()) for w in windows},
        "entropy_out_of_range": {
            f"w{w}": int(((features[f"renyi_w{w}"] < -1e-9) | (features[f"renyi_w{w}"] > 1.0 + 1e-9)).sum())
            for w in windows
        },
        "superstrend_direction_values": sorted(features["supertrend_direction"].dropna().unique().tolist()),
    }
    return rep


def validate_labels(labels: pd.DataFrame, cfg: dict) -> dict:
    rep = {"rows": int(len(labels)), "horizons": {}}
    for h, g in labels.groupby("horizon"):
        rep["horizons"][int(h)] = {
            "rows": int(len(g)),
            "complete": int(g["label_complete"].sum()),
            "bad_quality": int((g["data_quality"] == 0).sum()),
            "dup_timestamp": int(g["timestamp"].duplicated().sum()),
            "class_counts": {str(int(k)): int(v) for k, v in
                             g.loc[g["label_complete"] == 1, "direction_class"]
                             .value_counts().sort_index().items()},
            "max_abs_return": float(g["future_abs_return"].max()),
        }
    return rep
