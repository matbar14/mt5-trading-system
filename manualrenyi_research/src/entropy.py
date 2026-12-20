"""Точный перенос ORIGINAL-математики ManualRenyiAdvisor + EXPERIMENTAL-окна.

Содержит:
  * ordinal patterns (порядок тройки close[k], close[k+1], close[k+2]) с
    исходными правилами `<=` для равных значений;
  * Renyi H_alpha и Shannon H_1 (нормированные на ln 6);
  * Normalized Variance z = (close[k]-close[k-1]) / max(ATR[k], point);
  * Wilder ATR с SMA-затравкой;
  * SuperTrend из ManualRenyiAdvisor (обе полосы обновляются всегда).

Каждая закрытая свеча t в ORIGINAL-режиме рассчитывается по окну из
`calc_bars - 1` закрытых баров, заканчивающихся на t (в советнике это
CopyRates(..., 0, 260) с текущим формирующимся баром на r[n-1]).
"""
from __future__ import annotations

from dataclasses import dataclass

import numpy as np

LN6 = float(np.log(6.0))


# --------------------------------------------------------------------------
# Scalar reference implementation (1:1 с ManualRenyiAdvisor.mq5)
# --------------------------------------------------------------------------

def pattern_code(a: float, b: float, c: float) -> int:
    if a <= b:
        if b <= c:
            return 0
        if a <= c:
            return 1
        return 4
    if a <= c:
        return 2
    if b <= c:
        return 3
    return 5


PATTERN_NAMES = ("012", "021", "102", "201", "120", "210")


def patterns_from_close(close: np.ndarray) -> np.ndarray:
    """Код паттерна для каждой тройки (k, k+1, k+2), len = n - 2."""
    c = np.asarray(close, dtype=np.float64)
    a, b, d = c[:-2], c[1:-1], c[2:]
    p = np.zeros(len(c) - 2, dtype=np.int8)
    up_ab, up_bd, up_ad = a <= b, b <= d, a <= d
    p[up_ab & up_bd] = 0
    p[up_ab & ~up_bd & up_ad] = 1
    p[up_ab & ~up_bd & ~up_ad] = 4
    p[~up_ab & up_ad] = 2
    p[~up_ab & ~up_ad & up_bd] = 3
    p[~up_ab & ~up_ad & ~up_bd] = 5
    return p


def renyi_shannon_from_counts(counts: np.ndarray, alpha: float) -> tuple[float, float]:
    """Нормированные Renyi H_alpha и Shannon H_1 как в ManualRenyiAdvisor."""
    total = int(np.sum(counts))
    if total <= 0:
        return 1.0, 1.0
    h_shan = 0.0
    sum_pow = 0.0
    is_shan = abs(alpha - 1.0) < 1e-6
    for cnt in counts:
        if cnt <= 0:
            continue
        prob = float(cnt) / float(total)
        h_shan -= prob * np.log(prob)
        if not is_shan:
            sum_pow += prob ** alpha
    out_shan = h_shan / LN6
    out_renyi = out_shan if is_shan else (
        np.log(max(1e-12, sum_pow)) / (1.0 - alpha)
    ) / LN6
    return float(out_renyi), float(out_shan)


def renyi_shannon_smoothed(counts: np.ndarray, alpha: float, a: float) -> tuple[float, float]:
    """EXPERIMENTAL: оценка с псевдосчётчиками Дирихле p_i=(n_i+a)/(N+6a)."""
    total = int(np.sum(counts))
    denom = float(total) + 6.0 * float(a)
    if denom <= 0.0:
        return 1.0, 1.0
    probs = (counts.astype(np.float64) + a) / denom
    nz = probs > 0.0
    h_shan = float(-np.sum(probs[nz] * np.log(probs[nz])))
    sum_pow = float(np.sum(probs[nz] ** alpha))
    out_shan = h_shan / LN6
    out_renyi = (np.log(max(1e-12, sum_pow)) / (1.0 - alpha)) / LN6
    return float(out_renyi), float(out_shan)


def wilder_atr_scalar(high: np.ndarray, low: np.ndarray, close: np.ndarray,
                      open_: np.ndarray, period: int) -> np.ndarray:
    """ATR из ManualRenyiAdvisor: SMA-затравка /(i+1), затем RMA."""
    n = len(close)
    atr = np.zeros(n, dtype=np.float64)
    tr_sum = 0.0
    for i in range(n):
        prev_c = close[i - 1] if i > 0 else open_[i]
        tr = max(high[i] - low[i],
                 max(abs(high[i] - prev_c), abs(low[i] - prev_c)))
        if i < period:
            tr_sum += tr
            atr[i] = tr_sum / float(i + 1)
        else:
            atr[i] = (atr[i - 1] * (period - 1) + tr) / float(period)
    return atr


def supertrend_scalar(high: np.ndarray, low: np.ndarray, close: np.ndarray,
                      atr: np.ndarray, mult: float, period: int):
    """SuperTrend ManualRenyiAdvisor: stDir, stVal (обе полосы активны)."""
    n = len(close)
    st_dir = np.zeros(n, dtype=np.int8)
    st_val = np.zeros(n, dtype=np.float64)
    upper = lower = 0.0
    direction = 1
    for i in range(n):
        hl = 0.5 * (high[i] + low[i])
        raw_u = hl + mult * atr[i]
        raw_l = hl - mult * atr[i]
        if i < period:
            upper = raw_u
            lower = raw_l
            direction = 1 if close[i] >= hl else -1
            st_dir[i] = direction
            st_val[i] = lower if direction > 0 else upper
            continue
        prev_u, prev_l, prev_d = upper, lower, direction
        upper = min(raw_u, prev_u) if close[i - 1] <= prev_u else raw_u
        lower = max(raw_l, prev_l) if close[i - 1] >= prev_l else raw_l
        if prev_d == 1 and close[i] < lower:
            direction = -1
        elif prev_d == -1 and close[i] > upper:
            direction = 1
        st_dir[i] = direction
        st_val[i] = lower if direction > 0 else upper
    return st_dir, st_val


def calc_renyi_shannon_window(close: np.ndarray, end_idx: int, win: int,
                              alpha: float) -> tuple[float, float]:
    """CalcRenyiAndShannon(r, endIdx, win) из советника."""
    start_idx = end_idx - win + 1
    total = win - 2
    if start_idx < 0 or total <= 0:
        return 1.0, 1.0
    counts = np.zeros(6, dtype=np.int64)
    for k in range(start_idx, end_idx - 1):
        counts[pattern_code(close[k], close[k + 1], close[k + 2])] += 1
    return renyi_shannon_from_counts(counts, alpha)


def calc_norm_var_window(close: np.ndarray, atr: np.ndarray, end_idx: int,
                         win: int, point: float) -> float:
    """CalcNormVarFromATR(r, atr, endIdx, win) из советника."""
    n_rets = win - 1
    if end_idx < n_rets or n_rets < 2:
        return 0.0
    ks = np.arange(end_idx - n_rets + 1, end_idx + 1)
    z = (close[ks] - close[ks - 1]) / np.maximum(atr[ks], point)
    mu = float(np.mean(z))
    return float(np.mean((z - mu) ** 2))


# --------------------------------------------------------------------------
# Vectorised ORIGINAL pass over closed bars
# --------------------------------------------------------------------------

@dataclass
class OriginalColumns:
    atr: np.ndarray
    st_dir: np.ndarray
    st_val: np.ndarray
    norm_var: dict[int, np.ndarray]
    renyi: dict[int, np.ndarray]
    shannon: dict[int, np.ndarray]
    renyi_smooth: dict[int, np.ndarray]
    shannon_smooth: dict[int, np.ndarray]


def rolling_entropy_arrays(close: np.ndarray, windows: list[int], alpha: float,
                           dirichlet_alpha: float) -> dict:
    """Векторный расчёт энтропий по всем закрытым барам.

    Для закрытого бара i берутся N = W - 2 паттернов троек, начинающихся
    с k = i - W + 1 .. i - 2 (то же, что CalcRenyiAndShannon).
    """
    n = len(close)
    pat = patterns_from_close(close)          # паттерн k -> тройка (k,k+1,k+2)
    m = len(pat)
    out = {
        "renyi": {}, "shannon": {}, "renyi_smooth": {}, "shannon_smooth": {},
    }
    for w in windows:
        n_pat = w - 2
        ren = np.full(n, np.nan)
        sha = np.full(n, np.nan)
        ren_s = np.full(n, np.nan)
        sha_s = np.full(n, np.nan)
        if n_pat <= 0 or n < w:
            out["renyi"][w] = ren
            out["shannon"][w] = sha
            out["renyi_smooth"][w] = ren_s
            out["shannon_smooth"][w] = sha_s
            continue
        # cumulative counts by pattern code
        cum = np.zeros((6, m + 1), dtype=np.int64)
        for p in range(6):
            cum[p, 1:] = np.cumsum(pat == p, dtype=np.int64)
        idx = np.arange(w - 1, n)            # bars with full window
        start = idx - w + 1                  # first pattern start
        end = idx - 1                        # exclusive cumulative end (i-2)+1 = i-1
        cnt = np.empty((len(idx), 6), dtype=np.int64)
        for p in range(6):
            cnt[:, p] = cum[p, end] - cum[p, start]
        total = cnt.sum(axis=1, keepdims=True).astype(np.float64)

        # normed Shannon and Renyi for original alpha
        with np.errstate(divide="ignore", invalid="ignore"):
            prob = cnt / total
            logp = np.where(prob > 0, np.log(np.where(prob > 0, prob, 1.0)), 0.0)
            h_shan = -np.sum(prob * logp, axis=1)
            sum_pow = np.sum(np.where(cnt > 0, prob ** alpha, 0.0), axis=1)
            ren_v = np.log(np.maximum(1e-12, sum_pow)) / (1.0 - alpha) / LN6
            sha_v = h_shan / LN6
        ren[idx] = ren_v
        sha[idx] = sha_v

        # Dirichlet smoothed experimental estimate
        a = float(dirichlet_alpha)
        if a > 0.0:
            denom = total + 6.0 * a
            ps = (cnt.astype(np.float64) + a) / denom
            logps = np.log(ps)
            h_shan_s = -np.sum(ps * logps, axis=1)
            sum_pow_s = np.sum(ps ** alpha, axis=1)
            ren_s[idx] = np.log(np.maximum(1e-12, sum_pow_s)) / (1.0 - alpha) / LN6
            sha_s[idx] = h_shan_s / LN6

        out["renyi"][w] = ren
        out["shannon"][w] = sha
        out["renyi_smooth"][w] = ren_s
        out["shannon_smooth"][w] = sha_s
    return out


def original_pass(open_: np.ndarray, high: np.ndarray, low: np.ndarray,
                  close: np.ndarray, windows: list[int], alpha: float = 0.5,
                  dirichlet_alpha: float = 0.5, atr_period: int = 14,
                  st_mult: float = 4.5, calc_bars: int = 260,
                  point: float = 1e-5, chunk: int = 4096) -> OriginalColumns:
    """Векторный проход ORIGINAL-математики по каждому закрытому бару.

    Для бара i (i >= calc_bars - 2) берётся окно из calc_bars - 1 закрытых
    баров: [i - (calc_bars-2) .. i]. В советнике это r[0..n-2] из
    CopyRates(..., 0, calc_bars).
    """
    n = len(close)
    win_len = calc_bars - 1
    last = win_len - 1                # локальный индекс закрытого бара (=258)
    start_bar = win_len - 1           # первый бар с полным окном (=258)
    atr_out = np.full(n, np.nan)
    st_dir_out = np.full(n, np.nan)
    st_val_out = np.full(n, np.nan)
    nv = {w: np.full(n, np.nan) for w in windows}

    offsets = np.arange(win_len)
    per = int(atr_period)
    if per < 2 or per > win_len:
        raise ValueError("invalid atr_period")
    denom_per = float(per)

    for c0 in range(start_bar, n, chunk):
        c1 = min(n, c0 + chunk)
        ends = np.arange(c0, c1)
        idx = ends[:, None] - (win_len - 1) + offsets[None, :]
        o = open_[idx]
        h = high[idx]
        l = low[idx]
        c = close[idx]
        prev_c = c.copy()
        prev_c[:, 1:] = c[:, :-1]
        prev_c[:, 0] = o[:, 0]
        tr = np.maximum(h - l, np.maximum(np.abs(h - prev_c), np.abs(l - prev_c)))

        atr = np.empty_like(tr)
        atr[:, :per] = np.cumsum(tr[:, :per], axis=1) / np.arange(1, per + 1)
        for j in range(per, win_len):
            atr[:, j] = (atr[:, j - 1] * (per - 1) + tr[:, j]) / denom_per

        hl = 0.5 * (h + l)
        raw_u = hl + st_mult * atr
        raw_l = hl - st_mult * atr
        upper = np.empty_like(atr)
        lower = np.empty_like(atr)
        direction = np.ones_like(atr, dtype=np.int8)
        # i < ATRPeriod: полосы = сырые, dir = close >= hl ? +1 : -1
        upper[:, :per] = raw_u[:, :per]
        lower[:, :per] = raw_l[:, :per]
        direction[:, :per] = np.where(c[:, :per] >= hl[:, :per], 1, -1)
        for j in range(per, win_len):
            prev_u = upper[:, j - 1]
            prev_l = lower[:, j - 1]
            prev_d = direction[:, j - 1]
            upper[:, j] = np.where(c[:, j - 1] <= prev_u,
                                   np.minimum(raw_u[:, j], prev_u), raw_u[:, j])
            lower[:, j] = np.where(c[:, j - 1] >= prev_l,
                                   np.maximum(raw_l[:, j], prev_l), raw_l[:, j])
            d = prev_d.copy()
            d = np.where((prev_d == 1) & (c[:, j] < lower[:, j]), -1, d)
            d = np.where((prev_d == -1) & (c[:, j] > upper[:, j]), 1, d)
            direction[:, j] = d
        atr_out[ends] = atr[:, last]
        st_dir_out[ends] = direction[:, last]
        st_val_out[ends] = np.where(direction[:, last] > 0, lower[:, last], upper[:, last])

        # Normalized Variance для каждого окна на том же проходе ATR
        for w in windows:
            n_rets = w - 1
            if n_rets < 2 or n_rets > last:
                continue
            cols = np.arange(last - n_rets + 1, last + 1)
            z = (c[:, cols] - c[:, cols - 1]) / np.maximum(atr[:, cols], point)
            mu = np.mean(z, axis=1, keepdims=True)
            nv[w][ends] = np.mean((z - mu) ** 2, axis=1)

    ent = rolling_entropy_arrays(close, windows, alpha=alpha,
                                 dirichlet_alpha=dirichlet_alpha)
    # маска warm-up: первые start_bar баров не имеют полного окна
    for w in windows:
        ent["renyi"][w][:start_bar] = np.nan
        ent["shannon"][w][:start_bar] = np.nan
        ent["renyi_smooth"][w][:start_bar] = np.nan
        ent["shannon_smooth"][w][:start_bar] = np.nan

    return OriginalColumns(
        atr=atr_out, st_dir=st_dir_out, st_val=st_val_out, norm_var=nv,
        renyi=ent["renyi"], shannon=ent["shannon"],
        renyi_smooth=ent["renyi_smooth"], shannon_smooth=ent["shannon_smooth"],
    )
