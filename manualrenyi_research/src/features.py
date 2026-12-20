"""Расчёт рыночных, волатильностных, энтропийных и структурных признаков.

Все признаки на баре t используют только информацию закрытых баров <= t.
"""
from __future__ import annotations

import numpy as np
import pandas as pd

try:
    from . import entropy as E
except ImportError:  # запуск как скрипта из src/
    import entropy as E

LN6 = float(np.log(6.0))


def _rolling_std(x: np.ndarray, win: int) -> np.ndarray:
    s = pd.Series(x)
    return s.rolling(win, min_periods=win).std(ddof=0).to_numpy()


def _rolling_mean(x: np.ndarray, win: int) -> np.ndarray:
    s = pd.Series(x)
    return s.rolling(win, min_periods=win).mean().to_numpy()


def _rolling_percentile_bins(x: np.ndarray, win: int, chunk: int = 2048) -> np.ndarray:
    """Точный причинный перцентиль текущего значения в прошлом окне [t-win+1..t].

    Использует только значения из окна, заканчивающегося на t; глобальные
    квантили и будущие бары не используются (no-lookahead).
    """
    n = len(x)
    out = np.full(n, np.nan, dtype=np.float64)
    if n < win or win < 2:
        return out
    idx_off = np.arange(win)
    for c0 in range(win - 1, n, chunk):
        c1 = min(n, c0 + chunk)
        ends = np.arange(c0, c1)
        idx = ends[:, None] - (win - 1) + idx_off[None, :]
        win_vals = x[idx]
        cur = x[ends]
        valid = np.isfinite(win_vals).all(axis=1) & np.isfinite(cur)
        if not valid.any():
            continue
        rank = np.sum(win_vals <= cur[:, None], axis=1) / float(win)
        # mid-rank для равных значений: (less + 0.5*equal) / win
        less = np.sum(win_vals < cur[:, None], axis=1)
        equal = np.sum(win_vals == cur[:, None], axis=1)
        out[ends[valid]] = (less[valid] + 0.5 * equal[valid]) / float(win)
    return out


def compute_features(m5: pd.DataFrame, cfg: dict) -> pd.DataFrame:
    df = m5.copy().reset_index(drop=True)
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_volume"].to_numpy(np.float64)
    sp = df["spread_points"].to_numpy(np.float64)
    point = float(cfg["point"])
    windows = [int(w) for w in cfg["windows"]]
    alpha = float(cfg["entropy"]["alpha"])
    dirichlet = float(cfg["entropy"].get("dirichlet_alpha", 0.5))
    orig = cfg["original"]

    res = E.original_pass(
        o, h, l, c, windows=windows, alpha=alpha, dirichlet_alpha=dirichlet,
        atr_period=int(orig["atr_period"]), st_mult=float(orig["st_mult"]),
        calc_bars=int(orig["calc_bars"]), point=point,
    )

    out = pd.DataFrame(index=df.index)
    out["timestamp"] = df["timestamp"]
    out["broker_time"] = df["broker_time"]
    out["symbol"] = cfg["symbol"]
    out["timeframe"] = cfg["timeframe"]
    out["open"] = o
    out["high"] = h
    out["low"] = l
    out["close"] = c
    out["tick_volume"] = v
    out["spread"] = sp

    # ---- базовые доходности (лог) ----
    logc = np.log(c)
    out["log_ret_1"] = np.r_[np.nan, np.diff(logc)]
    for k in (2, 3, 6, 12, 24):
        out[f"log_ret_{k}"] = logc - np.r_[np.full(k, np.nan), logc[:-k]]
    out["abs_ret_1"] = np.abs(out["log_ret_1"])
    out["range_rel"] = (h - l) / c
    out["body_rel"] = (c - o) / c
    out["upper_wick_rel"] = (h - np.maximum(o, c)) / c
    out["lower_wick_rel"] = (np.minimum(o, c) - l) / c

    # ---- ATR / волатильность ----
    atr = res.atr
    out["atr"] = atr
    out["atr_points"] = atr / point
    out["atr_rel"] = atr / c
    out["spread_rel"] = sp * point / c

    r1 = out["log_ret_1"].to_numpy()
    for win in (24, 96, 288):
        out[f"std_ret_{win}"] = _rolling_std(r1, win)
        out[f"abs_ret_mean_{win}"] = _rolling_mean(np.abs(r1), win)
    out["vol_ratio_24_288"] = out["std_ret_24"] / out["std_ret_288"]
    out["atr_percentile_2016"] = _rolling_percentile_bins(atr, 2016)
    out["log_volume"] = np.log1p(v)

    # ---- Normalized Variance ----
    for w in windows:
        out[f"normalized_variance_w{w}"] = res.norm_var[w]

    # ---- Энтропия ORIGINAL (norm + raw) и EXPERIMENTAL (Dirichlet) ----
    for w in windows:
        ren = res.renyi[w]
        sha = res.shannon[w]
        out[f"renyi_w{w}"] = ren
        out[f"shannon_w{w}"] = sha
        out[f"renyi_norm_w{w}"] = ren
        out[f"shannon_norm_w{w}"] = sha
        out[f"renyi_raw_w{w}"] = ren * LN6
        out[f"shannon_raw_w{w}"] = sha * LN6
        out[f"entropy_diff_w{w}"] = ren - sha
        out[f"renyi_chg_w{w}"] = np.r_[np.nan, np.diff(ren)]
        out[f"shannon_chg_w{w}"] = np.r_[np.nan, np.diff(sha)]
        out[f"renyi_smooth_w{w}"] = res.renyi_smooth[w]
        out[f"shannon_smooth_w{w}"] = res.shannon_smooth[w]

    # ---- Ординальные паттерны ----
    pat = E.patterns_from_close(c)  # len n-2, индекс k -> тройка (k,k+1,k+2)
    pat_bar = np.full(len(c), -1, dtype=np.int8)
    pat_bar[2:] = pat
    out["ordinal_pattern"] = pat_bar
    for p in range(6):
        out[f"ordinal_pat_{p}"] = (pat_bar == p).astype(np.int8)

    # ---- SuperTrend ----
    out["supertrend_direction"] = res.st_dir
    out["supertrend_value"] = res.st_val
    out["st_distance_atr"] = (c - res.st_val) / atr
    out["st_distance_rel"] = (c - res.st_val) / c
    out["st_flip"] = np.r_[0, (np.diff(res.st_dir) != 0).astype(np.int8)]

    # ---- Контекст ----
    t = df["broker_time"]
    out["hour"] = t.dt.hour.astype(np.int16)
    out["dow"] = t.dt.day_of_week.astype(np.int16)
    # сессии брокерского времени (UTC на Exness)
    hour = t.dt.hour.to_numpy()
    sess = np.where((hour >= 0) & (hour < 7), 0,
                    np.where((hour >= 7) & (hour < 13), 1,
                             np.where((hour >= 13) & (hour < 17), 2, 3)))
    out["session"] = sess.astype(np.int8)
    out["data_quality"] = 1.0
    return out


# Наборы колонок для контрольных моделей
BASE_FEATURES = [
    "log_ret_1", "log_ret_2", "log_ret_3", "log_ret_6", "log_ret_12", "log_ret_24",
    "abs_ret_1", "range_rel", "body_rel", "upper_wick_rel", "lower_wick_rel",
    "atr_points", "atr_rel", "spread", "spread_rel", "log_volume",
    "std_ret_24", "std_ret_96", "std_ret_288", "abs_ret_mean_24",
    "abs_ret_mean_96", "vol_ratio_24_288", "atr_percentile_2016",
    "hour", "dow", "session",
]


def entropy_features(windows: list[int]) -> list[str]:
    cols = []
    for w in windows:
        cols += [
            f"renyi_norm_w{w}", f"shannon_norm_w{w}", f"entropy_diff_w{w}",
            f"renyi_chg_w{w}", f"shannon_chg_w{w}",
            f"renyi_smooth_w{w}", f"shannon_smooth_w{w}",
            f"normalized_variance_w{w}",
        ]
    cols += [f"ordinal_pat_{p}" for p in range(6)]
    cols += ["ordinal_pattern", "supertrend_direction", "st_distance_atr",
             "st_distance_rel", "st_flip"]
    return cols


def model_feature_sets(cfg: dict) -> dict:
    windows = [int(w) for w in cfg["windows"]]
    z = entropy_features(windows)
    return {
        "M1": BASE_FEATURES,
        "M2": z,
        "M3": BASE_FEATURES + z,
    }
