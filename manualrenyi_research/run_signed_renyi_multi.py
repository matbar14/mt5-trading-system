#!/usr/bin/env python3
"""Multi-instrument OOS research: Weighted Signed Renyi Decomposition (Candidate #1).

Instruments (Exness feed with real bar spreads & tick volumes):
  - EURUSD (2022..2026, point=1e-5): Train <=2025, OOS Test = 2026
  - XAUUSD (2022..2026, point=1e-3): Train <=2025, OOS Test = 2026
  - BTCUSD (2025..2026, point=1e-2): Train = 2025, OOS Test = 2026

Timeframes: M5 and M15 (aggregated causally from M1).

Tests:
  1. Sanity check on ordinal pattern mirror symmetry:
       UP net (c >= a): {0 (012), 1 (021), 2 (102)}
       DN net (c <  a): {5 (210), 3 (201), 4 (120)}
       Mirror pairs:    (0 <-> 5) Monotone, (2 <-> 4) V/Lambda Reversal, (1 <-> 3) Flag
  2. Weighting schemes for ordinal measure p^(w):
       - unw  : w_k = 1
       - amp  : w_k = (|c_k - c_{k-1}| + |c_{k-1} - c_{k-2}|) / ATR_k
       - disp2: w_k = ((c_k - c_{k-2}) / ATR_k)^2 + 1e-4
       - flow : w_k = amp_k * (V_k / EMA50(V)_k)
  3. Signed directional decompositions from p^(w):
       - SR05   : Signed Renyi-0.5 divergence sum sign(p+ - p-)*(sqrt(p+) - sqrt(p-))^2 in [-1, +1]
       - SJS    : Signed Jensen-Shannon mirror divergence in [-1, +1]
       - J_mono : p_0 - p_5
       - J_rev  : p_2 - p_4
       - J_flag : p_1 - p_3
       - MS_cont: Multi-scale aligned SR05(flow, W=25) & SR05(flow, W=100)
       - MS_pull: Slow trend SR05(flow, W=100) with fast pullback J_mono(W=25) opposite
       - Ridge3 : 3-mirror linear combination (J_mono, J_rev, J_flag) fit ONLY on Train
       - ST_base: Current ManualRenyiAdvisor SuperTrend baseline (flip & state)
  4. Evaluation (strictly causal, Bid/Ask spread-exact, non-overlapping trades):
       - Symmetric 1:1 first-passage barrier (+1.5 ATR vs -1.5 ATR, pure directional hit)
       - Asymmetric 2:1 trading barrier (+2.0 ATR TP vs -1.0 ATR SL, Bid/Ask spread inside)
       - Conditioned on Inefficiency Gate (Weighted Renyi H0.5 <= h_cut & NormVar >= 0.47 & Hawkes < 12)
"""
from __future__ import annotations

import json
from pathlib import Path
import numpy as np
import pandas as pd

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "backtest" / "data"
OUT_PATH = Path(__file__).resolve().parent / "reports" / "tables" / "signed_renyi_multi.json"

LN6 = float(np.log(6.0))
LN2 = float(np.log(2.0))


def load_and_agg(m1_path: Path, tf_min: int) -> pd.DataFrame:
    df = pd.read_csv(m1_path, sep=";")
    df["time"] = pd.to_datetime(df["time"])
    df["bucket"] = df["time"].dt.floor(f"{tf_min}min")
    g = (
        df.groupby("bucket", sort=True)
        .agg(
            open=("open", "first"),
            high=("high", "max"),
            low=("low", "min"),
            close=("close", "last"),
            tick_vol=("tick_vol", "sum"),
            spread=("spread", "last"),
            n_m1=("time", "size"),
        )
        .reset_index()
        .rename(columns={"bucket": "time"})
    )
    return g


def wilder_atr(h: np.ndarray, l: np.ndarray, c: np.ndarray, period: int = 14) -> np.ndarray:
    n = len(c)
    prev_c = np.empty(n, dtype=np.float64)
    prev_c[0] = c[0]
    prev_c[1:] = c[:-1]
    tr = np.maximum(h - l, np.maximum(np.abs(h - prev_c), np.abs(l - prev_c)))
    atr = np.empty(n, dtype=np.float64)
    tr_sum = 0.0
    alpha = 1.0 / period
    for i in range(n):
        if i < period:
            tr_sum += tr[i]
            atr[i] = tr_sum / (i + 1)
        else:
            atr[i] = atr[i - 1] * (1.0 - alpha) + tr[i] * alpha
    return atr


def ema_1d(x: np.ndarray, span: int = 50) -> np.ndarray:
    out = np.empty_like(x, dtype=np.float64)
    a = 2.0 / (span + 1.0)
    out[0] = max(x[0], 1.0)
    for i in range(1, len(x)):
        out[i] = out[i - 1] * (1.0 - a) + x[i] * a
    return np.maximum(out, 1e-9)


def supertrend(h: np.ndarray, l: np.ndarray, c: np.ndarray, atr: np.ndarray,
               mult: float, atr_period: int = 14) -> tuple[np.ndarray, np.ndarray]:
    n = len(c)
    st_dir = np.ones(n, dtype=np.int8)
    st_flip = np.zeros(n, dtype=np.int8)
    hl = 0.5 * (h + l)
    raw_u = hl + mult * atr
    raw_l = hl - mult * atr
    upper = raw_u[0]
    lower = raw_l[0]
    d = 1 if c[0] >= hl[0] else -1
    for i in range(n):
        if i < atr_period:
            upper = raw_u[i]
            lower = raw_l[i]
            d = 1 if c[i] >= hl[i] else -1
            st_dir[i] = d
            continue
        prev_u, prev_l, prev_d = upper, lower, d
        upper = min(raw_u[i], prev_u) if c[i - 1] <= prev_u else raw_u[i]
        lower = max(raw_l[i], prev_l) if c[i - 1] >= prev_l else raw_l[i]
        if prev_d == 1 and c[i] < lower:
            d = -1
        elif prev_d == -1 and c[i] > upper:
            d = 1
        st_dir[i] = d
        if d != prev_d:
            st_flip[i] = d
    return st_dir, st_flip


def rolling_norm_var(c: np.ndarray, atr: np.ndarray, win: int = 25, point: float = 1e-5) -> np.ndarray:
    n = len(c)
    n_rets = win - 1
    r = np.zeros(n, dtype=np.float64)
    r[1:] = np.diff(c) / np.maximum(atr[1:], point)
    cs1 = np.concatenate([[0.0], np.cumsum(r)])
    cs2 = np.concatenate([[0.0], np.cumsum(r * r)])
    out = np.zeros(n, dtype=np.float64)
    s1 = cs1[n_rets + 1:] - cs1[1:-n_rets]
    s2 = cs2[n_rets + 1:] - cs2[1:-n_rets]
    mu = s1 / n_rets
    var = np.maximum(0.0, s2 / n_rets - mu * mu)
    out[n_rets:] = var
    return out


def hawkes_seasonal(times: pd.Series, c: np.ndarray, win_bars: int, sig_mult: float = 2.0) -> np.ndarray:
    n = len(c)
    hours = times.dt.hour.to_numpy(np.int32)
    abs_ret = np.zeros(n, dtype=np.float64)
    abs_ret[1:] = np.abs(np.diff(c))
    tod = np.zeros(24, dtype=np.float64)
    big = np.zeros(n, dtype=np.float64)
    for i in range(1, n):
        h = hours[i]
        prev_mean = tod[h]
        if prev_mean > 0.0 and abs_ret[i] / prev_mean >= sig_mult:
            big[i] = 1.0
        if tod[h] <= 0.0:
            tod[h] = abs_ret[i]
        else:
            tod[h] = tod[h] * 0.99 + abs_ret[i] * 0.01
    cs = np.concatenate([[0.0], np.cumsum(big)])
    out = np.zeros(n, dtype=np.float64)
    if n > win_bars:
        out[win_bars:] = cs[win_bars + 1:] - cs[1:-win_bars]
    return out


def ordinal_triplets(c: np.ndarray) -> np.ndarray:
    """pat[i] is pattern of (c[i-2], c[i-1], c[i]) for i >= 2; -1 for i < 2."""
    n = len(c)
    pat = np.full(n, -1, dtype=np.int8)
    a, b, d = c[:-2], c[1:-1], c[2:]
    p = np.zeros(n - 2, dtype=np.int8)
    ab, bd, ad = a <= b, b <= d, a <= d
    p[ab & bd] = 0
    p[ab & ~bd & ad] = 1
    p[ab & ~bd & ~ad] = 4
    p[~ab & ad] = 2
    p[~ab & ~ad & bd] = 3
    p[~ab & ~ad & ~bd] = 5
    pat[2:] = p
    return pat


def weighted_renyi_decomposition(pat: np.ndarray, weights: np.ndarray, win: int) -> dict[str, np.ndarray]:
    """Causal rolling weighted ordinal probabilities & Signed Renyi vectors over window `win` bars.

    Window ending at bar i uses triplets ending at k in [i - win + 3 .. i] (total = win - 2 triplets),
    which depend strictly on closes c[i - win + 1 .. i].
    """
    n = len(pat)
    n_trip = win - 2
    p_mat = np.zeros((6, n), dtype=np.float64)
    for m in range(6):
        wm = np.where(pat == m, weights, 0.0)
        cs = np.concatenate([[0.0], np.cumsum(wm)])
        # sum over k in [i - n_trip + 1 .. i] = cs[i + 1] - cs[i + 1 - n_trip]
        if n >= win:
            p_mat[m, win - 1:] = cs[win:] - cs[win - n_trip: n + 1 - n_trip]
    tot = p_mat.sum(axis=0)
    valid = tot > 1e-12
    probs = np.zeros_like(p_mat)
    probs[:, valid] = p_mat[:, valid] / tot[valid]

    sq = np.sqrt(np.maximum(probs, 0.0))
    sum_sq = sq.sum(axis=0)
    h05 = np.ones(n, dtype=np.float64)
    h05[valid] = (2.0 * np.log(np.maximum(sum_sq[valid], 1e-12))) / LN6

    with np.errstate(divide="ignore", invalid="ignore"):
        lp = np.where(probs > 1e-12, probs * np.log(np.maximum(probs, 1e-12)), 0.0)
    h1 = np.ones(n, dtype=np.float64)
    h1[valid] = -lp.sum(axis=0)[valid] / LN6

    # Mirror pairs: (0,5) monotone, (2,4) reversal, (1,3) flag
    sr05 = np.zeros(n, dtype=np.float64)
    sjs = np.zeros(n, dtype=np.float64)
    eps = 1e-9
    for mp, mm in ((0, 5), (2, 4), (1, 3)):
        pp, pm = probs[mp], probs[mm]
        sp, sm = sq[mp], sq[mm]
        sgn = np.sign(pp - pm)
        sr05 += sgn * ((sp - sm) ** 2)
        pbar = 0.5 * (pp + pm)
        js_pair = (
            np.where(pp > eps, pp * np.log((pp + eps) / (pbar + eps)), 0.0)
            + np.where(pm > eps, pm * np.log((pm + eps) / (pbar + eps)), 0.0)
        )
        sjs += sgn * js_pair / LN2

    sr05[~valid] = 0.0
    sjs[~valid] = 0.0
    j_mono = probs[0] - probs[5]
    j_rev = probs[2] - probs[4]
    j_flag = probs[1] - probs[3]
    a_net = j_mono + j_rev + j_flag

    return {
        "h05": h05,
        "h1": h1,
        "sr05": sr05,
        "sjs": sjs,
        "j_mono": j_mono,
        "j_rev": j_rev,
        "j_flag": j_flag,
        "a_net": a_net,
        "probs": probs,
    }


def simulate_barriers_bidask(
    h: np.ndarray,
    l: np.ndarray,
    c: np.ndarray,
    atr: np.ndarray,
    spread_price: np.ndarray,
    u_atr: float,
    l_atr: float,
    max_bars: int,
) -> dict[str, np.ndarray]:
    """Exact MT5 Bid/Ask barrier race from bar t close over next 1..max_bars bars.

    Returns per-bar outcomes in R units (1 R = l_atr * ATR[t]):
      long_r[t], short_r[t], long_win[t], short_win[t], long_dur[t], short_dur[t]
    Conservative tie-break: if both TP and SL touched in same bar -> SL (-1 R).
    """
    n = len(c)
    valid_end = n - max_bars
    if valid_end <= 10:
        raise ValueError("not enough bars for barrier horizon")

    entry_long = c[:valid_end] + spread_price[:valid_end]  # Ask[t]
    tp_long_bid = entry_long + u_atr * atr[:valid_end]
    sl_long_bid = entry_long - l_atr * atr[:valid_end]

    entry_short = c[:valid_end]  # Bid[t]
    tp_short_ask = entry_short - u_atr * atr[:valid_end]
    sl_short_ask = entry_short + l_atr * atr[:valid_end]

    rr = u_atr / l_atr

    long_done = np.zeros(valid_end, dtype=bool)
    long_r = np.zeros(valid_end, dtype=np.float64)
    long_win = np.zeros(valid_end, dtype=bool)
    long_dur = np.full(valid_end, max_bars, dtype=np.int32)

    short_done = np.zeros(valid_end, dtype=bool)
    short_r = np.zeros(valid_end, dtype=np.float64)
    short_win = np.zeros(valid_end, dtype=bool)
    short_dur = np.full(valid_end, max_bars, dtype=np.int32)

    # Immediate check if spread >= l_atr * ATR (stop already behind current price)
    bad_sp = spread_price[:valid_end] >= 0.95 * l_atr * atr[:valid_end]
    long_done[bad_sp] = True
    long_r[bad_sp] = -1.0
    long_dur[bad_sp] = 1
    short_done[bad_sp] = True
    short_r[bad_sp] = -1.0
    short_dur[bad_sp] = 1

    for s in range(1, max_bars + 1):
        hi_bid = h[s: valid_end + s]
        lo_bid = l[s: valid_end + s]
        sp_s = spread_price[s: valid_end + s]

        # LONG exits on Bid
        l_sl = (~long_done) & (lo_bid <= sl_long_bid)
        if l_sl.any():
            long_done[l_sl] = True
            long_r[l_sl] = -1.0
            long_dur[l_sl] = s
        l_tp = (~long_done) & (hi_bid >= tp_long_bid)
        if l_tp.any():
            long_done[l_tp] = True
            long_r[l_tp] = rr
            long_win[l_tp] = True
            long_dur[l_tp] = s

        # SHORT exits on Ask = Bid + spread
        hi_ask = hi_bid + sp_s
        lo_ask = lo_bid + sp_s
        s_sl = (~short_done) & (hi_ask >= sl_short_ask)
        if s_sl.any():
            short_done[s_sl] = True
            short_r[s_sl] = -1.0
            short_dur[s_sl] = s
        s_tp = (~short_done) & (lo_ask <= tp_short_ask)
        if s_tp.any():
            short_done[s_tp] = True
            short_r[s_tp] = rr
            short_win[s_tp] = True
            short_dur[s_tp] = s

    # Time-exit mark-to-market at bar t + max_bars
    rem_l = ~long_done
    if rem_l.any():
        exit_bid = c[max_bars: valid_end + max_bars][rem_l]
        denom = np.maximum(l_atr * atr[:valid_end][rem_l], 1e-12)
        long_r[rem_l] = (exit_bid - entry_long[rem_l]) / denom
        long_win[rem_l] = long_r[rem_l] > 0.0

    rem_s = ~short_done
    if rem_s.any():
        exit_ask = (c[max_bars: valid_end + max_bars] + spread_price[max_bars: valid_end + max_bars])[rem_s]
        denom = np.maximum(l_atr * atr[:valid_end][rem_s], 1e-12)
        short_r[rem_s] = (entry_short[rem_s] - exit_ask) / denom
        short_win[rem_s] = short_r[rem_s] > 0.0

    pad = n - valid_end
    return {
        "long_r": np.concatenate([long_r, np.full(pad, np.nan)]),
        "short_r": np.concatenate([short_r, np.full(pad, np.nan)]),
        "long_win": np.concatenate([long_win, np.zeros(pad, dtype=bool)]),
        "short_win": np.concatenate([short_win, np.zeros(pad, dtype=bool)]),
        "long_dur": np.concatenate([long_dur, np.ones(pad, dtype=np.int32)]),
        "short_dur": np.concatenate([short_dur, np.ones(pad, dtype=np.int32)]),
    }


def eval_non_overlapping(
    sig: np.ndarray,
    mask: np.ndarray,
    bar_out: dict[str, np.ndarray],
) -> dict:
    """Walks forward sequentially: one position at a time (no overlapping trades)."""
    idx_all = np.where(mask & (sig != 0) & np.isfinite(bar_out["long_r"]))[0]
    if len(idx_all) == 0:
        return {"n": 0, "win_pct": 0.0, "mean_r": 0.0, "pf": 0.0, "t_stat": 0.0, "sum_r": 0.0}

    long_r = bar_out["long_r"]
    short_r = bar_out["short_r"]
    long_w = bar_out["long_win"]
    short_w = bar_out["short_win"]
    long_d = bar_out["long_dur"]
    short_d = bar_out["short_dur"]

    rs = []
    wins = 0
    next_free = -1
    for i in idx_all:
        if i < next_free:
            continue
        s = sig[i]
        if s > 0:
            r = long_r[i]
            w = long_w[i]
            dur = int(long_d[i])
        else:
            r = short_r[i]
            w = short_w[i]
            dur = int(short_d[i])
        rs.append(r)
        if w:
            wins += 1
        next_free = i + max(1, dur)

    arr = np.array(rs, dtype=np.float64)
    n = len(arr)
    if n < 10:
        return {"n": int(n), "win_pct": 0.0, "mean_r": 0.0, "pf": 0.0, "t_stat": 0.0, "sum_r": 0.0}
    mean_r = float(arr.mean())
    sd = float(arr.std(ddof=1))
    t_stat = float(mean_r / (sd / np.sqrt(n))) if sd > 1e-12 else 0.0
    gp = float(arr[arr > 0].sum())
    gl = float(-arr[arr < 0].sum())
    pf = float(gp / gl) if gl > 1e-9 else (99.0 if gp > 0 else 0.0)
    return {
        "n": int(n),
        "win_pct": round(wins / n * 100.0, 2),
        "mean_r": round(mean_r, 4),
        "sum_r": round(float(arr.sum()), 2),
        "pf": round(pf, 3),
        "t_stat": round(t_stat, 2),
    }


def analyze_dataset(symbol: str, m1_path: Path, point: float, tf_min: int, is_24_7: bool) -> dict:
    df = load_and_agg(m1_path, tf_min)
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp_pts = df["spread"].to_numpy(np.float64)
    sp_price = sp_pts * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    st_mult = 4.5 if tf_min <= 5 else 3.5
    h_cut = 0.90 if tf_min <= 5 else 0.92
    st_dir, st_flip = supertrend(h, l, c, atr, st_mult, 14)
    norm_var = rolling_norm_var(c, atr, 25, point)
    hawkes_win = max(16, int(240 // tf_min))  # 4 hours in bars (48 on M5, 16 on M15)
    hawkes_i = hawkes_seasonal(t, c, hawkes_win, 2.0)
    hawkes_cut = 12.0 * (hawkes_win / 48.0)   # scale 4h storm threshold to TF bar count

    pat = ordinal_triplets(c)

    # Weights
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    disp2 = np.zeros(n, dtype=np.float64)
    disp2[2:] = ((c[2:] - c[:-2]) / np.maximum(atr[2:], point)) ** 2 + 1e-4
    v_rel = v / ema_1d(v, 50)
    w_unw = np.ones(n, dtype=np.float64)
    w_amp = step_amp + 1e-6
    w_disp2 = disp2
    w_flow = step_amp * np.clip(v_rel, 0.2, 5.0) + 1e-6

    d_unw25 = weighted_renyi_decomposition(pat, w_unw, 25)
    d_amp25 = weighted_renyi_decomposition(pat, w_amp, 25)
    d_disp25 = weighted_renyi_decomposition(pat, w_disp2, 25)
    d_flow25 = weighted_renyi_decomposition(pat, w_flow, 25)
    d_flow50 = weighted_renyi_decomposition(pat, w_flow, 50)
    d_flow100 = weighted_renyi_decomposition(pat, w_flow, 100)

    # Session & spread guard (same philosophy as ManualRenyiAdvisor)
    hours = t.dt.hour.to_numpy(np.int32)
    if is_24_7:
        sess_ok = np.ones(n, dtype=bool)
    else:
        sess_ok = (hours >= 7) & (hours < 17)
    spread_ok = (atr > point) & (sp_price <= 0.35 * atr)
    warm_ok = np.arange(n) >= 250
    base_ok = warm_ok & sess_ok & spread_ok

    years = t.dt.year.to_numpy(np.int32)
    train_mask = base_ok & (years <= 2025)
    test_mask = base_ok & (years == 2026)

    # Median spread / ATR diagnostic on OOS 2026
    sp_atr_med = float(np.median(sp_price[test_mask] / atr[test_mask])) if test_mask.any() else 0.0

    # Barrier races:
    # 1) Pure 1:1 directional race (+1.5 ATR vs -1.5 ATR, max 36 bars)
    # 2) Trading 2:1 race (+2.0 ATR vs -1.0 ATR, max 36 bars)
    max_hold = 36 if tf_min <= 5 else 24
    bar_1to1 = simulate_barriers_bidask(h, l, c, atr, sp_price, 1.5, 1.5, max_hold)
    bar_2to1 = simulate_barriers_bidask(h, l, c, atr, sp_price, 2.0, 1.0, max_hold)

    # Inefficiency regime gates
    gate_orig = (d_unw25["h05"] <= h_cut) & (norm_var >= 0.47)
    gate_wflow = (d_flow25["h05"] <= h_cut) & (norm_var >= 0.47)
    gate_calm = gate_wflow & (hawkes_i < hawkes_cut)

    # Fit 3-mirror linear score (J_mono, J_rev, J_flag + slow SR05_100) STRICTLY on Train
    # Target on train: pure signed net barrier edge (long_r - short_r) on 2:1 race
    y_edge = 0.5 * (bar_2to1["long_r"] - bar_2to1["short_r"])
    X_cols = np.column_stack([
        d_flow25["j_mono"],
        d_flow25["j_rev"],
        d_flow25["j_flag"],
        d_flow100["sr05"],
    ])
    tr_fit = train_mask & gate_wflow & np.isfinite(y_edge)
    if tr_fit.sum() > 200:
        Xt = X_cols[tr_fit]
        yt = y_edge[tr_fit]
        # Ridge regression (lambda = 50.0 for strong shrinkage, no intercept bias)
        gram = Xt.T @ Xt + 50.0 * np.eye(Xt.shape[1])
        beta = np.linalg.solve(gram, Xt.T @ yt)
    else:
        beta = np.array([1.0, 1.0, 1.0, 0.5])
    ridge_score = X_cols @ beta
    tr_q70 = float(np.quantile(np.abs(ridge_score[tr_fit]), 0.60)) if tr_fit.sum() > 200 else 0.05

    # Candidate directional signals (evaluated inside inefficiency gate!)
    # For each symmetric continuous score S, we test BOTH Continuation (+sign(S)) and Fade (-sign(S))
    # on Train, record which sign won on Train, and report BOTH + the Train-selected OOS result!
    thr = 0.12  # scale-free polarization minimum in [-1, 1] (~35/65 split in sqrt mass)

    raw_scores = {
        "SR05_unw25": (d_unw25["sr05"], gate_orig, thr),
        "SR05_amp25": (d_amp25["sr05"], gate_wflow, thr),
        "SR05_disp25": (d_disp25["sr05"], gate_wflow, thr),
        "SR05_flow25": (d_flow25["sr05"], gate_wflow, thr),
        "SJS_flow25": (d_flow25["sjs"], gate_wflow, thr),
        "J_mono_flow25": (d_flow25["j_mono"], gate_wflow, 0.15),
        "J_rev_flow25": (d_flow25["j_rev"], gate_wflow, 0.10),
        "J_flag_flow25": (d_flow25["j_flag"], gate_wflow, 0.10),
        "SR05_flow25_HawkesCalm": (d_flow25["sr05"], gate_calm, thr),
        "MS_Aligned_25_100": (
            np.where(
                np.sign(d_flow25["sr05"]) == np.sign(d_flow100["sr05"]),
                0.5 * (d_flow25["sr05"] + d_flow100["sr05"]),
                0.0,
            ),
            gate_calm,
            0.10,
        ),
        "MS_Pullback_100trend_25dip": (
            np.where(
                (np.abs(d_flow100["sr05"]) >= 0.08)
                & (np.sign(d_flow25["j_mono"]) == -np.sign(d_flow100["sr05"])),
                d_flow100["sr05"],
                0.0,
            ),
            base_ok & (d_flow100["h05"] <= min(0.96, h_cut + 0.04)) & (hawkes_i < hawkes_cut),
            0.08,
        ),
    }

    results = {}

    # 0. Baselines: Advisor SuperTrend Flip & Advisor SuperTrend State inside gate_orig
    sig_st_flip = np.where(gate_orig & (st_flip != 0), st_flip, 0).astype(np.int8)
    sig_st_state = np.where(gate_orig, st_dir, 0).astype(np.int8)
    results["Baseline_ST_Flip_OrigGate"] = {
        "train_2to1": eval_non_overlapping(sig_st_flip, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_st_flip, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_st_flip, test_mask, bar_1to1),
    }
    results["Baseline_ST_State_OrigGate"] = {
        "train_2to1": eval_non_overlapping(sig_st_state, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_st_state, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_st_state, test_mask, bar_1to1),
    }

    for name, (sc, gate, cut) in raw_scores.items():
        sig_cont = np.where(gate & (np.abs(sc) >= cut), np.sign(sc), 0).astype(np.int8)
        sig_fade = (-sig_cont).astype(np.int8)

        tr_cont = eval_non_overlapping(sig_cont, train_mask, bar_2to1)
        tr_fade = eval_non_overlapping(sig_fade, train_mask, bar_2to1)
        chosen_mode = "CONT" if tr_cont["mean_r"] >= tr_fade["mean_r"] else "FADE"
        sig_chosen = sig_cont if chosen_mode == "CONT" else sig_fade

        results[name] = {
            "train_winner": chosen_mode,
            "train_cont_2to1": tr_cont,
            "train_fade_2to1": tr_fade,
            "test_chosen_2to1": eval_non_overlapping(sig_chosen, test_mask, bar_2to1),
            "test_cont_2to1": eval_non_overlapping(sig_cont, test_mask, bar_2to1),
            "test_fade_2to1": eval_non_overlapping(sig_fade, test_mask, bar_2to1),
            "test_chosen_1to1": eval_non_overlapping(sig_chosen, test_mask, bar_1to1),
        }

    # Learned 4-feature mirror Ridge model (strictly fit on Train <= 2025)
    sig_ridge = np.where(gate_calm & (np.abs(ridge_score) >= tr_q70), np.sign(ridge_score), 0).astype(np.int8)
    results["Mirror4_Ridge_TrainFit_Calm"] = {
        "beta_mono_rev_flag_sr100": [round(float(b), 4) for b in beta],
        "train_2to1": eval_non_overlapping(sig_ridge, train_mask, bar_2to1),
        "test_2to1": eval_non_overlapping(sig_ridge, test_mask, bar_2to1),
        "test_1to1": eval_non_overlapping(sig_ridge, test_mask, bar_1to1),
    }

    return {
        "symbol": symbol,
        "tf": f"M{tf_min}",
        "bars_total": int(n),
        "bars_train": int(train_mask.sum()),
        "bars_test_2026": int(test_mask.sum()),
        "median_spread_pct_atr_2026": round(sp_atr_med * 100.0, 2),
        "results": results,
    }


def main() -> None:
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    all_out = {}
    for sym, path, pt, is247 in datasets:
        for tf in (5, 15):
            key = f"{sym}_M{tf}"
            print(f"\n================ {key} ================")
            res = analyze_dataset(sym, path, pt, tf, is247)
            all_out[key] = res
            print(f"Bars train={res['bars_train']} test2026={res['bars_test_2026']} | "
                  f"Med Spread/ATR (2026) = {res['median_spread_pct_atr_2026']:.2f}%")
            for k, v in res["results"].items():
                if "test_chosen_2to1" in v:
                    tr_w = v["train_winner"]
                    tr_m = v["train_cont_2to1"] if tr_w == "CONT" else v["train_fade_2to1"]
                    te_2 = v["test_chosen_2to1"]
                    te_1 = v["test_chosen_1to1"]
                    print(f"  {k:28s} [{tr_w:4s}] | "
                          f"TR E[R]={tr_m['mean_r']:+.3f} (PF {tr_m['pf']:.2f}, n={tr_m['n']:4d}) -> "
                          f"OOS26 2:1 E[R]={te_2['mean_r']:+.3f} (PF {te_2['pf']:.2f}, WR {te_2['win_pct']:4.1f}%, "
                          f"t={te_2['t_stat']:+.2f}, n={te_2['n']:4d}) | 1:1 WR={te_1['win_pct']:4.1f}%")
                else:
                    tr_m = v["train_2to1"]
                    te_2 = v["test_2to1"]
                    te_1 = v["test_1to1"]
                    extra = f" beta={v['beta_mono_rev_flag_sr100']}" if "beta_mono_rev_flag_sr100" in v else ""
                    print(f"  {k:28s} [FIX ] | "
                          f"TR E[R]={tr_m['mean_r']:+.3f} (PF {tr_m['pf']:.2f}, n={tr_m['n']:4d}) -> "
                          f"OOS26 2:1 E[R]={te_2['mean_r']:+.3f} (PF {te_2['pf']:.2f}, WR {te_2['win_pct']:4.1f}%, "
                          f"t={te_2['t_stat']:+.2f}, n={te_2['n']:4d}) | 1:1 WR={te_1['win_pct']:4.1f}%{extra}")

    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUT_PATH.write_text(json.dumps(all_out, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved full table -> {OUT_PATH}")


if __name__ == "__main__":
    main()
