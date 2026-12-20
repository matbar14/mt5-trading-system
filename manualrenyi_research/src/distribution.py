"""Модель полного условного распределения F(R(t,h) | X(t), Z(t)).

Для каждого горизонта строится квантильная модель по сетке tau и из неё
извлекаются: медиана, мат. ожидание, P(R>0), P(R<0), P(FLAT),
квантили 5/95, 10/90, 25/75, P(|R|>delta), хвостовой риск CVaR(5%),
CRPS, PIT-гистограмма, coverage прогнозных интервалов.
"""
from __future__ import annotations

import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingRegressor

from features import model_feature_sets
from stats_utils import (coverage_interval, crps_quantile_grid, distribution_metrics,
                         pit_values)
from walk_forward import chronological_masks, purge_train_mask

TAU_GRID = np.array([0.01, 0.05, 0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.99], dtype=float)


class QuantileDistributionModel:
    def __init__(self, tau_grid: np.ndarray = TAU_GRID, seed: int = 42,
                 max_iter: int = 100, max_depth: int = 4,
                 learning_rate: float = 0.05, min_samples_leaf: int = 200):
        self.tau_grid = np.asarray(tau_grid, float)
        self.seed = seed
        self.max_iter = max_iter
        self.max_depth = max_depth
        self.learning_rate = learning_rate
        self.min_samples_leaf = min_samples_leaf
        self.models: dict[float, HistGradientBoostingRegressor] = {}

    def fit(self, X: np.ndarray, y: np.ndarray) -> "QuantileDistributionModel":
        X = np.asarray(X, float)
        y = np.asarray(y, float)
        for tau in self.tau_grid:
            m = HistGradientBoostingRegressor(
                loss="quantile", quantile=float(tau), max_iter=self.max_iter,
                max_depth=self.max_depth, learning_rate=self.learning_rate,
                min_samples_leaf=self.min_samples_leaf, l2_regularization=1.0,
                random_state=self.seed,
            )
            m.fit(X, y)
            self.models[float(tau)] = m
        return self

    def predict_quantiles(self, X: np.ndarray) -> np.ndarray:
        X = np.asarray(X, float)
        cols = [self.models[float(tau)].predict(X) for tau in self.tau_grid]
        q = np.vstack(cols).T
        return np.sort(q, axis=1)


def _prob_above(q: np.ndarray, taus: np.ndarray, x: np.ndarray) -> np.ndarray:
    n = len(q)
    x = np.broadcast_to(np.asarray(x, float), (n,))
    out = np.empty(n)
    for i in range(n):
        row = q[i]
        xi = x[i]
        if xi <= row[0]:
            out[i] = 1.0
        elif xi >= row[-1]:
            out[i] = 0.0
        else:
            j = int(np.searchsorted(row, xi, side="right") - 1)
            j = max(0, min(j, len(row) - 2))
            lo, hi = row[j], row[j + 1]
            if hi <= lo:
                f = taus[j]
            else:
                f = taus[j] + (taus[j + 1] - taus[j]) * (xi - lo) / (hi - lo)
            out[i] = 1.0 - f
    return out


def _quantile_mean(q: np.ndarray, taus: np.ndarray) -> np.ndarray:
    seg = np.diff(taus)
    mid = 0.5 * (q[:, :-1] + q[:, 1:])
    return np.sum(mid * seg[None, :], axis=1) + q[:, 0] * taus[0] + q[:, -1] * (1.0 - taus[-1])


def _lower_tail_mean(q: np.ndarray, taus: np.ndarray, alpha: float) -> np.ndarray:
    """CVaR_alpha = (1/alpha) * integral_0^alpha Q_F(u) du."""
    n = len(q)
    out = np.empty(n)
    for i in range(n):
        row = q[i]
        if alpha <= taus[0]:
            slope = (row[1] - row[0]) / (taus[1] - taus[0])
            out[i] = row[0] - 0.5 * slope * taus[0]
            continue
        total = 0.0
        prev_t = 0.0
        prev_q = row[0] - (row[1] - row[0]) / (taus[1] - taus[0]) * taus[0]
        for j in range(len(taus)):
            if taus[j] >= alpha:
                frac = (alpha - prev_t) / (taus[j] - prev_t) if taus[j] > prev_t else 0.0
                qv = prev_q + frac * (row[j] - prev_q)
                total += 0.5 * (prev_q + qv) * (alpha - prev_t)
                break
            total += 0.5 * (prev_q + row[j]) * (taus[j] - prev_t)
            prev_t, prev_q = taus[j], row[j]
        out[i] = total / alpha
    return out


def distribution_outputs(q: np.ndarray, taus: np.ndarray, delta: np.ndarray) -> dict:
    p_gt0 = _prob_above(q, taus, np.zeros(len(q)))
    p_flat = np.clip(1.0 - p_gt0 - _prob_above(q, taus, -np.asarray(delta)), 0.0, 1.0)
    return {
        "median": q[:, np.argmin(np.abs(taus - 0.50))],
        "mean": _quantile_mean(q, taus),
        "p_positive": p_gt0,
        "p_negative": 1.0 - p_gt0,
        "p_flat": p_flat,
        "p_move_above_threshold": 1.0 - p_flat,
        "q05": q[:, np.argmin(np.abs(taus - 0.05))],
        "q10": q[:, np.argmin(np.abs(taus - 0.10))],
        "q25": q[:, np.argmin(np.abs(taus - 0.25))],
        "q75": q[:, np.argmin(np.abs(taus - 0.75))],
        "q90": q[:, np.argmin(np.abs(taus - 0.90))],
        "q95": q[:, np.argmin(np.abs(taus - 0.95))],
        "tail_risk_cvar05": _lower_tail_mean(q, taus, 0.05),
    }


def distribution_experiment(df: pd.DataFrame, horizon: int, cfg: dict,
                            feature_sets: dict | None = None) -> dict:
    """Строит F(R|X) для M1 и F(R|X,Z) для M3 и оценивает качество."""
    sets = feature_sets or model_feature_sets(cfg)
    h = int(horizon)
    d = df[df["horizon"] == h].copy().sort_values("timestamp").reset_index(drop=True)
    m = (d["label_complete"] == 1) & np.isfinite(d["future_return"])
    masks = chronological_masks(d["broker_time"], cfg)
    train_mask = purge_train_mask(d["broker_time"], masks["train"] & m.to_numpy(), h,
                                  cfg["split"]["validation_start"])
    val_mask = masks["validation"] & m.to_numpy()
    y_tr = d.loc[train_mask, "future_return"].to_numpy(float)
    y_val = d.loc[val_mask, "future_return"].to_numpy(float)
    delta_val = d.loc[val_mask, "label_threshold"].to_numpy(float)
    if len(y_tr) < 100 or len(y_val) < 50:
        return {"horizon": h, "error": "insufficient data"}
    seed = int(cfg["split"]["random_seed"])
    res = {"horizon": h, "n_train": int(len(y_tr)), "n_validation": int(len(y_val)),
           "models": {}}

    # M0: безусловное эмпирическое распределение — квантили train
    q0 = np.quantile(y_tr, TAU_GRID)
    q0_mat = np.tile(q0, (len(y_val), 1))
    res["models"]["M0"] = _score(q0_mat, TAU_GRID, y_val, delta_val, train_sample=y_tr)

    for name in ("M1", "M3"):
        cols = sets[name]
        X_tr = d.loc[train_mask, cols].to_numpy(float)
        X_val = d.loc[val_mask, cols].to_numpy(float)
        model = QuantileDistributionModel(seed=seed).fit(X_tr, y_tr)
        q = model.predict_quantiles(X_val)
        res["models"][name] = _score(q, TAU_GRID, y_val, delta_val)
    return res


def _score(q: np.ndarray, taus: np.ndarray, y: np.ndarray, delta: np.ndarray,
           train_sample: np.ndarray | None = None) -> dict:
    met = distribution_metrics(y, q, taus)
    out = distribution_outputs(q, taus, delta)
    prob = {k: float(np.mean(v)) for k, v in out.items()}
    met["output_means"] = prob
    # coverage интервалов 50%, 80%, 90%
    i50 = (taus == 0.25) | (taus == 0.75)
    i80 = (taus == 0.10) | (taus == 0.90)
    i90 = (taus == 0.05) | (taus == 0.95)
    out_cov = {}
    for label, mask in (("50", i50), ("80", i80), ("90", i90)):
        cols = np.where(mask)[0]
        c = coverage_interval(y, q[:, cols[0]], q[:, cols[1]])
        c["nominal"] = label
        out_cov[label] = c
    met["coverage"] = out_cov
    # эмпирическая вероятность FLAT по прогнозу
    met["flat_class_share_obs"] = float(np.mean(np.abs(y) <= delta))
    return met
