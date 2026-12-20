"""Статистические метрики и тесты: DM (HAC), Holm/BH, direction/magnitude/distribution."""
from __future__ import annotations

import numpy as np
from scipy import stats


# --------------------------------------------------------------------------
# Diebold-Mariano с HAC-дисперсией (Newey-West)
# --------------------------------------------------------------------------

def _hac_variance(d: np.ndarray, max_lag: int) -> float:
    d = np.asarray(d, dtype=np.float64)
    n = len(d)
    if n < 3:
        return np.nan
    dc = d - d.mean()
    gamma0 = float(np.dot(dc, dc) / n)
    var = gamma0
    max_lag = int(max(0, min(max_lag, n - 2)))
    for lag in range(1, max_lag + 1):
        gamma = float(np.dot(dc[lag:], dc[:-lag]) / n)
        w = 1.0 - lag / float(max_lag + 1)
        var += 2.0 * w * gamma
    return max(var, 1e-18) / n


def diebold_mariano(loss_a: np.ndarray, loss_b: np.ndarray, max_lag: int = 24) -> dict:
    """DM: d_t = loss_a[t] - loss_b[t]. mean>0 => модель B лучше A."""
    d = np.asarray(loss_a, float) - np.asarray(loss_b, float)
    d = d[np.isfinite(d)]
    n = len(d)
    if n < 10:
        return {"n": int(n), "mean_diff": np.nan, "se_hac": np.nan, "dm_stat": np.nan,
                "p_two_sided": np.nan, "p_one_sided_b_better": np.nan, "max_lag": max_lag}
    mean = float(np.mean(d))
    var = _hac_variance(d, max_lag)
    se = float(np.sqrt(var)) if var > 0 else np.nan
    dm_stat = mean / se if se and se > 0 else np.nan
    p_two = float(2.0 * (1.0 - stats.norm.cdf(abs(dm_stat)))) if np.isfinite(dm_stat) else np.nan
    p_one = float(1.0 - stats.norm.cdf(dm_stat)) if np.isfinite(dm_stat) else np.nan
    return {"n": int(n), "mean_diff": mean, "se_hac": se, "dm_stat": float(dm_stat),
            "p_two_sided": p_two, "p_one_sided_b_better": p_one, "max_lag": int(max_lag)}


def holm_adjust(pvals: list[float]) -> list[float]:
    p = np.asarray(pvals, dtype=float)
    m = len(p)
    order = np.argsort(p)
    adj = np.empty(m, dtype=float)
    running = 0.0
    for rank, idx in enumerate(order):
        val = (m - rank) * p[idx]
        running = max(running, val)
        adj[idx] = min(1.0, running)
    return adj.tolist()


def bh_fdr_adjust(pvals: list[float]) -> list[float]:
    p = np.asarray(pvals, dtype=float)
    m = len(p)
    order = np.argsort(p)
    adj = np.empty(m, dtype=float)
    running = 1.0
    for rank in range(m - 1, -1, -1):
        idx = order[rank]
        val = p[idx] * m / float(rank + 1)
        running = min(running, val)
        adj[idx] = min(1.0, running)
    return adj.tolist()


# --------------------------------------------------------------------------
# Направление
# --------------------------------------------------------------------------

def direction_metrics(y_true: np.ndarray, proba: np.ndarray) -> dict:
    """y_true: -1/0/1; proba: (n,3) в порядке [-1,0,1]."""
    classes = np.array([-1, 0, 1])
    y_idx = np.searchsorted(classes, np.asarray(y_true, dtype=int))
    p = np.asarray(proba, dtype=float)
    p = np.clip(p, 1e-12, 1.0)
    p = p / p.sum(axis=1, keepdims=True)
    n = len(y_idx)
    logloss = float(-np.mean(np.log(p[np.arange(n), y_idx])))
    onehot = np.eye(3)[y_idx]
    brier = float(np.mean(np.sum((p - onehot) ** 2, axis=1)))
    pred = classes[np.argmax(p, axis=1)]
    yt = np.asarray(y_true, dtype=int)
    recalls, precisions = [], []
    for c in classes:
        m = yt == c
        pm = pred == c
        recalls.append(float(np.mean(pred[m] == c)) if m.any() else np.nan)
        precisions.append(float(np.mean(yt[pm] == c)) if pm.any() else np.nan)
    bal_acc = float(np.nanmean(recalls))
    cm = np.zeros((3, 3), dtype=np.int64)
    for i, c in enumerate(classes):
        for j, d in enumerate(classes):
            cm[i, j] = int(np.sum((yt == c) & (pred == d)))
    t_sum = cm.sum(axis=0).astype(np.float64)
    p_sum = cm.sum(axis=1).astype(np.float64)
    c_total = float(cm.trace())
    s_total = float(n)
    cov_ytyp = c_total * s_total - np.dot(p_sum, t_sum)
    cov_ypyp = s_total * s_total - np.dot(t_sum, t_sum)
    cov_ytyt = s_total * s_total - np.dot(p_sum, p_sum)
    denom = float(np.sqrt(max(cov_ypyp * cov_ytyt, 1e-12)))
    mcc = float(cov_ytyp / denom) if denom > 0 else 0.0
    return {
        "n": int(n),
        "log_loss": logloss,
        "brier_score": brier,
        "brier_score_per_class": brier / 3.0,
        "balanced_accuracy": bal_acc,
        "mcc": mcc,
        "accuracy": float(np.mean(pred == yt)),
        "precision_by_class": {str(int(c)): precisions[i] for i, c in enumerate(classes)},
        "recall_by_class": {str(int(c)): recalls[i] for i, c in enumerate(classes)},
        "confusion_matrix": cm.tolist(),
        "pred_counts": {str(int(c)): int((pred == c).sum()) for c in classes},
    }


def direction_losses(y_true: np.ndarray, proba: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Потери по каждому наблюдению: log_loss и brier (для DM/бутстрэпа)."""
    classes = np.array([-1, 0, 1])
    y_idx = np.searchsorted(classes, np.asarray(y_true, dtype=int))
    p = np.clip(np.asarray(proba, dtype=float), 1e-12, 1.0)
    p = p / p.sum(axis=1, keepdims=True)
    n = len(y_idx)
    ll = -np.log(p[np.arange(n), y_idx])
    onehot = np.eye(3)[y_idx]
    br = np.sum((p - onehot) ** 2, axis=1)
    return ll, br


def calibration_curve_bins(y_true: np.ndarray, proba: np.ndarray,
                           n_bins: int = 10) -> dict:
    classes = np.array([-1, 0, 1])
    out = {}
    for j, c in enumerate(classes):
        p = np.asarray(proba)[:, j]
        y = (np.asarray(y_true) == c).astype(float)
        edges = np.unique(np.quantile(p, np.linspace(0, 1, n_bins + 1)))
        bins = []
        for k in range(len(edges) - 1):
            if k == len(edges) - 2:
                m = (p >= edges[k]) & (p <= edges[k + 1])
            else:
                m = (p >= edges[k]) & (p < edges[k + 1])
            if m.sum() == 0:
                continue
            bins.append({"mean_pred": float(p[m].mean()), "frac_pos": float(y[m].mean()),
                         "n": int(m.sum()), "lo": float(edges[k]), "hi": float(edges[k + 1])})
        out[str(int(c))] = bins
    return out


# --------------------------------------------------------------------------
# Регрессия / распределение
# --------------------------------------------------------------------------

def pinball_loss(y: np.ndarray, q: np.ndarray, tau: float) -> np.ndarray:
    y = np.asarray(y, dtype=float)
    q = np.asarray(q, dtype=float)
    diff = y - q
    return np.where(diff >= 0, tau * diff, (tau - 1.0) * diff)


def magnitude_metrics(y: np.ndarray, pred: np.ndarray) -> dict:
    y = np.asarray(y, float)
    pred = np.asarray(pred, float)
    err = y - pred
    return {
        "n": int(len(y)),
        "MAE": float(np.mean(np.abs(err))),
        "RMSE": float(np.sqrt(np.mean(err ** 2))),
        "bias": float(np.mean(err)),
        "spearman": float(stats.spearmanr(pred, y).statistic) if len(y) > 2 else np.nan,
        "pearson": float(np.corrcoef(pred, y)[0, 1]) if len(y) > 2 else np.nan,
    }


def quantile_metrics(y: np.ndarray, q: np.ndarray, tau: float) -> dict:
    loss = pinball_loss(y, q, tau)
    return {"tau": float(tau), "quantile_loss": float(np.mean(loss)),
            "pinball_loss": float(np.mean(loss)),
            "coverage": float(np.mean(np.asarray(y) <= np.asarray(q)))}


def crps_quantile_grid(y: np.ndarray, q_grid: np.ndarray, tau_grid: np.ndarray) -> np.ndarray:
    losses = [pinball_loss(y, q_grid[:, j], float(tau))
              for j, tau in enumerate(tau_grid)]
    return 2.0 * np.mean(np.vstack(losses), axis=0)


def pit_values(y: np.ndarray, q_grid: np.ndarray, tau_grid: np.ndarray) -> np.ndarray:
    y = np.asarray(y, float)
    q_sorted = np.sort(np.asarray(q_grid, float), axis=1)
    taus = np.asarray(tau_grid, float)
    n = len(y)
    out = np.empty(n)
    for i in range(n):
        row = q_sorted[i]
        yi = y[i]
        if yi <= row[0]:
            out[i] = 0.0
        elif yi >= row[-1]:
            out[i] = 1.0
        else:
            j = int(np.searchsorted(row, yi, side="right") - 1)
            j = max(0, min(j, len(row) - 2))
            lo_q, hi_q = row[j], row[j + 1]
            if hi_q <= lo_q:
                out[i] = taus[j]
            else:
                out[i] = taus[j] + (taus[j + 1] - taus[j]) * (yi - lo_q) / (hi_q - lo_q)
    return np.clip(out, 0.0, 1.0)


def coverage_interval(y: np.ndarray, q_lo: np.ndarray, q_hi: np.ndarray) -> dict:
    y = np.asarray(y, float)
    inside = (y >= q_lo) & (y <= q_hi)
    return {"n": int(len(y)), "coverage": float(np.mean(inside)),
            "mean_width": float(np.mean(np.asarray(q_hi) - np.asarray(q_lo)))}


def distribution_metrics(y: np.ndarray, q_grid: np.ndarray,
                         tau_grid: np.ndarray) -> dict:
    y = np.asarray(y, float)
    tau_grid = np.asarray(tau_grid, float)
    crps = crps_quantile_grid(y, q_grid, tau_grid)
    pit = pit_values(y, q_grid, tau_grid)
    ks = stats.kstest(pit, "uniform")
    hist, edges = np.histogram(pit, bins=10, range=(0, 1))
    q = {f"q{int(round(t*100)):02d}": float(np.mean(pinball_loss(y, q_grid[:, j], t)))
         for j, t in enumerate(tau_grid)}
    return {
        "n": int(len(y)),
        "CRPS": float(np.mean(crps)),
        "CRPS_std": float(np.std(crps)),
        "mean_PIT": float(np.mean(pit)),
        "pit_ks_stat": float(ks.statistic),
        "pit_ks_pvalue": float(ks.pvalue),
        "pit_hist": hist.tolist(),
        "pit_hist_edges": edges.tolist(),
        "quantile_losses": q,
    }
