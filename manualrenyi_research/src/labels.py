"""Целевые переменные для горизонтов H = {1,2,3,6,12,24} баров M5."""
from __future__ import annotations

import numpy as np
import pandas as pd


def compute_labels(features: pd.DataFrame, cfg: dict) -> pd.DataFrame:
    """R(t,h)=ln(C(t+h)/C(t)), A(t,h)=|R(t,h)|, direction class по порогу delta.

    Правило горизонта: h-й следующий существующий бар M5. Если календарный
    разрыв между t и t+h превышает допустимый (h*5 мин + 30 мин), строка
    помечается data_quality=0 (weekend/gap).
    """
    point = float(cfg["point"])
    horizons = [int(h) for h in cfg["horizons"]]
    lab_cfg = cfg["labels"]
    mode = lab_cfg.get("threshold_mode", "dynamic")
    fixed_delta = float(lab_cfg.get("fixed_delta", 2e-4))
    k_atr = float(lab_cfg.get("dynamic_atr_k", 0.25))
    use_cost = bool(lab_cfg.get("cost_round_trip_spread", True))
    comm = float(lab_cfg.get("commission_per_lot", 0.0))
    slip_pts = float(lab_cfg.get("slippage_points", 0.0))

    c = features["close"].to_numpy(float)
    spread = features["spread"].to_numpy(float)
    atr = features["atr"].to_numpy(float)
    t = features["broker_time"]
    n = len(features)
    rows = []
    for h in horizons:
        r = np.full(n, np.nan)
        fut_c = np.full(n, np.nan)
        if h < n:
            r[: n - h] = np.log(c[h:] / c[: n - h])
            fut_c[: n - h] = c[h:]
        abs_r = np.abs(r)
        # издержки в единицах доходности: полный спред + проскальзывание + комиссия
        spread_rel = spread * point / c
        slip_rel = slip_pts * point / c
        cost_rel = (spread_rel if use_cost else 0.0) + slip_rel + comm
        if mode == "fixed":
            delta = np.full(n, fixed_delta)
        else:
            atr_rel = atr / c
            delta = np.maximum(cost_rel, k_atr * atr_rel * np.sqrt(float(h)))
        direction = np.full(n, np.nan)
        valid = np.isfinite(r)
        direction[valid & (r > delta)] = 1.0    # UP
        direction[valid & (r < -delta)] = -1.0  # DOWN
        direction[valid & (r >= -delta) & (r <= delta)] = 0.0  # FLAT
        # качество: корректность времени и цены
        quality = np.ones(n, dtype=np.int8)
        if h < n:
            gap_min = (t.shift(-h) - t).dt.total_seconds().to_numpy() / 60.0
            quality[: n - h] = np.where(gap_min[: n - h] <= h * 5.0 + 30.0, 1, 0)
        quality[~valid] = 0
        rows.append(pd.DataFrame({
            "timestamp": features["timestamp"],
            "symbol": cfg["symbol"],
            "horizon": h,
            "future_close": fut_c,
            "future_return": r,
            "future_abs_return": abs_r,
            "log_ret": np.log(c),
            "direction_class": direction,
            "label_threshold": delta,
            "future_spread_rel": spread_rel,
            "label_complete": valid.astype(np.int8),
            "data_quality": quality,
        }))
    return pd.concat(rows, ignore_index=True)


def labels_wide(labels: pd.DataFrame) -> pd.DataFrame:
    """Разворачивает future_return/future_abs_return по горизонтам в колонки."""
    rets = labels.pivot(index="timestamp", columns="horizon", values="future_return")
    rets.columns = [f"fut_ret_h{c}" for c in rets.columns]
    abs_rets = labels.pivot(index="timestamp", columns="horizon", values="future_abs_return")
    abs_rets.columns = [f"fut_abs_ret_h{c}" for c in abs_rets.columns]
    dirs = labels.pivot(index="timestamp", columns="horizon", values="direction_class")
    dirs.columns = [f"dir_h{c}" for c in dirs.columns]
    deltas = labels.pivot(index="timestamp", columns="horizon", values="label_threshold")
    deltas.columns = [f"delta_h{c}" for c in deltas.columns]
    return pd.concat([rets, abs_rets, dirs, deltas], axis=1)
