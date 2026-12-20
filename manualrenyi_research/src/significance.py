"""Статистическая проверка H0: Y(t,h) не зависит от Z(t) при условии X(t).

Основной тест — сравнение M3 (X+Z) против M1 (X) на validation/test:
  1. Diebold-Mariano для per-observation потерь (log_loss, brier, pinball/CRPS).
  2. Block bootstrap CI разности средних потерь (веса блоков 6..288).
  3. Block permutation test (блочный сдвиг Z относительно X,Y).
  4. Условная проверка независимости: корреляция остатков Y~X с Z на тесте
     (partial dependence через residual of Y after M1 vs Z with block bootstrap).
  5. Поправки Holm и BH-FDR на семейство горизонтов/метрик.
"""
from __future__ import annotations

import numpy as np
import pandas as pd

from baselines import DirectionModel
from bootstrap import block_bootstrap_diff_ci
from stats_utils import bh_fdr_adjust, diebold_mariano, direction_losses, holm_adjust


def direction_m1_m3_significance(d: pd.DataFrame, y: np.ndarray, proba_m1: np.ndarray,
                                 proba_m3: np.ndarray, horizon: int,
                                 cfg: dict, seed: int = 42) -> dict:
    """DM, block bootstrap и FDR для направления на одной выборке."""
    max_lag = int(cfg["statistics"].get("dm_max_lag", 24))
    # лаг DM учитывает перекрытие горизонтов: h-1 (не меньше dm_max_lag?)
    lag = max(int(horizon) - 1, 0) if False else max_lag
    LL1, BR1 = direction_losses(y, proba_m1)
    LL3, BR3 = direction_losses(y, proba_m3)
    out = {"horizon": int(horizon), "metrics": {}}
    for name, l1, l3 in (("log_loss", LL1, LL3), ("brier", BR1, BR3)):
        dm = diebold_mariano(l1, l3, max_lag=lag)
        bs = []
        for block in cfg["statistics"].get("bootstrap_blocks", [24]):
            ci = block_bootstrap_diff_ci(l1, l3, block=int(block),
                                         reps=int(cfg["statistics"]["bootstrap_reps"]),
                                         seed=seed + int(block))
            bs.append({"block": int(block), **ci})
        out["metrics"][name] = {"dm": dm, "bootstrap": bs,
                                "mean_loss_m1": float(np.mean(l1)),
                                "mean_loss_m3": float(np.mean(l3))}
    return out


def block_permutation_m3_vs_m1(d: pd.DataFrame, y: np.ndarray,
                               cols_m1: list[str], cols_m3: list[str],
                               cols_z: list[str], horizon: int, cfg: dict,
                               block: int = 48, reps: int = 100,
                               seed: int = 42) -> dict:
    """Блочная перестановка Z: сохраняет автокорреляцию Z и временной порядок X,Y.

    Для каждой перестановки Z блочно-циклически сдвигается относительно X,Y;
    M3 переобучается на train с переставленным Z и оценивается на тесте.
    Считается разность средних log_loss M1 - M3.
    """
    from permutation import cyclic_block_shift
    X1_tr = d["X1_tr"]
    X1_te = d["X1_te"]
    Z_tr = d["Z_tr"]
    Z_te = d["Z_te"]
    y_tr = d["y_tr"]
    model1 = DirectionModel(kind="hgb", seed=seed).fit(X1_tr, y_tr)
    p1 = model1.predict_proba(X1_te)
    ll1, _ = direction_losses(y, p1)

    def fit_eval(Ztr_, Zte_):
        X3tr = np.hstack([X1_tr, Ztr_])
        X3te = np.hstack([X1_te, Zte_])
        m3 = DirectionModel(kind="hgb", seed=seed).fit(X3tr, y_tr)
        p3 = m3.predict_proba(X3te)
        ll3, _ = direction_losses(y, p3)
        return float(np.mean(ll1) - np.mean(ll3))

    obs = fit_eval(Z_tr, Z_te)
    rng = np.random.default_rng(seed)
    perm = np.empty(reps)
    for r in range(reps):
        shift = rng.integers(0, max(1, len(Z_tr) // max(block, 1)))
        sh_tr = cyclic_block_shift(len(Z_tr), block, shift)
        sh_te = cyclic_block_shift(len(Z_te), block, shift)
        perm[r] = fit_eval(Z_tr[sh_tr], Z_te[sh_te])
    pval = float((1.0 + np.sum(perm >= obs)) / (reps + 1.0))
    return {"obs_stat": obs, "perm_mean": float(np.mean(perm)),
            "perm_std": float(np.std(perm)), "p_value": pval,
            "block": block, "reps": reps}


def residual_independence_test(y: np.ndarray, pred_m1: np.ndarray,
                               z: np.ndarray, block: int = 48,
                               reps: int = 500, seed: int = 42) -> dict:
    """Условная проверка независимости: корреляция остатка Y - E[Y|X] с Z.

    Остаток r = y - pred_m1 (прогноз M1). Проверяем, объясняет ли Z этот
    остаток: Spearman(r, z) и блочная перестановочная p-value. Для скорости
    ранги считаются один раз, а блочная перестановка применяется к рангам.
    """
    from scipy import stats
    r = np.asarray(y, float) - np.asarray(pred_m1, float)
    z = np.asarray(z, float)
    ok = np.isfinite(r) & np.isfinite(z)
    r, z = r[ok], z[ok]
    n = len(r)
    if n < 50:
        return {"n": int(n), "spearman": np.nan, "p_value": np.nan}
    # ранги с учётом связей
    rr = stats.rankdata(r) - (n + 1) / 2.0
    rz = stats.rankdata(z) - (n + 1) / 2.0
    denom = float(np.sqrt(np.dot(rr, rr) * np.dot(rz, rz)))
    rho = float(np.dot(rr, rz) / denom) if denom > 0 else np.nan
    # блочная перестановка: переставляем блоки rz
    b = max(1, min(int(block), n // 2))
    n_blocks = int(np.ceil(n / float(b)))
    rng = np.random.default_rng(seed)
    perm = np.empty(reps)
    for i in range(reps):
        order = rng.permutation(n_blocks)
        idx = np.concatenate([np.arange(o * b, min((o + 1) * b, n)) for o in order])
        # idx может быть короче n, если n не кратно b — дополним до n
        if len(idx) < n:
            idx = np.concatenate([idx, idx[: n - len(idx)]])
        zr = rz[idx]
        d2 = float(np.sqrt(np.dot(rr, rr) * np.dot(zr, zr)))
        perm[i] = float(np.dot(rr, zr) / d2) if d2 > 0 else 0.0
    p = float((1.0 + np.sum(np.abs(perm) >= abs(rho))) / (reps + 1.0))
    return {"n": int(n), "spearman": rho, "p_value": p, "block": block, "reps": reps}


def multiple_testing_table(results: list[dict], p_key: str = "p_two_sided") -> list[dict]:
    pvals = [r.get(p_key, np.nan) for r in results]
    valid = [p if np.isfinite(p) else 1.0 for p in pvals]
    holm = holm_adjust(valid)
    bh = bh_fdr_adjust(valid)
    out = []
    for r, h, b in zip(results, holm, bh):
        q = dict(r)
        q["p_holm"] = h
        q["p_bh_fdr"] = b
        out.append(q)
    return out
