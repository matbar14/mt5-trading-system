#!/usr/bin/env python3
"""Exact simulation of ManualRenyiAdvisor v2 (Flow-Weighted Signed Renyi + Non-Overlapping Causal E[R]).

Compares on EURUSD, XAUUSD, BTCUSD (M5 & M15), Train <=2025 vs OOS 2026:
  1. OLD ManualRenyiAdvisor:
       Entry = SuperTrend flip (`st_dir != prev_st_dir`) when unweighted H0.5 <= h_cut & NormVar >= 0.47
       Stop  = SuperTrend band (`gSTBand`), exit on opposite SuperTrend flip (or +2R target).
  2. NEW ManualRenyiAdvisor (Signed Renyi Decomposition — Candidate #1):
       - Flow-weighted ordinal measure p^(flow) over W=25:
           H0.5_flow (inefficiency) + SR05_flow in [-1, +1] (signed Renyi-0.5 vector)
       - Entry signals (discrete actionable events, not mid-chop polling):
           (a) SR05 Ignition / Alignment: Low H0.5_flow (<= h_cut), NormVar >= 0.47, Hawkes Calm,
               |SR05_flow| crosses >= 0.14 (or fresh regime entry) WITH SuperTrend / EMA structure
               confirming no counter-stop behind price, OR early SR05 breakout before ST lags 4.5 ATR!
           (b) High-Entropy Stretch Fade (M15 equilibrium snapback): H0.5_flow >= 0.91,
               |z_EMA24| >= 1.8, ordinal turn + CLV rejection -> target EMA24 / 2R, stop 1.2 ATR.
       - Causal Non-Overlapping Episode Calibrator (folds 1 trade at a time after completion,
         long memory decay=0.992 per independent episode, prior N0=15 shrunk to spread-penalized RW).
"""
from __future__ import annotations

import json
from pathlib import Path
import numpy as np

from run_signed_renyi_multi import (
    DATA_DIR,
    load_and_agg,
    wilder_atr,
    ema_1d,
    rolling_norm_var,
    hawkes_seasonal,
    ordinal_triplets,
    weighted_renyi_decomposition,
)


def supertrend_with_band(h: np.ndarray, l: np.ndarray, c: np.ndarray, atr: np.ndarray,
                         mult: float, atr_period: int = 14):
    n = len(c)
    st_dir = np.ones(n, dtype=np.int8)
    st_flip = np.zeros(n, dtype=np.int8)
    st_val = np.zeros(n, dtype=np.float64)
    hl = 0.5 * (h + l)
    raw_u = hl + mult * atr
    raw_l = hl - mult * atr
    upper, lower = raw_u[0], raw_l[0]
    d = 1 if c[0] >= hl[0] else -1
    for i in range(n):
        if i < atr_period:
            upper, lower = raw_u[i], raw_l[i]
            d = 1 if c[i] >= hl[i] else -1
            st_dir[i] = d
            st_val[i] = lower if d > 0 else upper
            continue
        prev_u, prev_l, prev_d = upper, lower, d
        upper = min(raw_u[i], prev_u) if c[i - 1] <= prev_u else raw_u[i]
        lower = max(raw_u[i], prev_l) if c[i - 1] >= prev_l else raw_l[i]
        if prev_d == 1 and c[i] < lower:
            d = -1
        elif prev_d == -1 and c[i] > upper:
            d = 1
        st_dir[i] = d
        st_val[i] = lower if d > 0 else upper
        if d != prev_d:
            st_flip[i] = d
    return st_dir, st_flip, st_val


def sim_st_ride(o, h, l, c, atr, sp_price, st_dir, st_val, i: int, side: int, max_bars: int = 96):
    """Exact Bid/Ask trade riding trailing SuperTrend band (with open-gap slippage & Ask stop floor)."""
    n = len(c)
    if i >= n - 4:
        return np.nan, 1
    if side > 0:
        entry = c[i] + sp_price[i]
        init_sl = min(st_val[i], c[i] - 1.5 * atr[i]) if st_dir[i] > 0 else (c[i] - 2.0 * atr[i])
        r_dist = max(entry - init_sl, 1.5 * atr[i])
        cur_sl = entry - r_dist
        for step in range(1, min(max_bars + 1, n - i)):
            j = i + step
            if l[j] <= cur_sl:
                fill = min(cur_sl, o[j])  # exact gap slippage if bar opens below cur_sl
                return (fill - entry) / r_dist, step
            if st_dir[j] > 0 and st_val[j] > cur_sl:
                # cannot set Sell-Stop above current Bid close c[j]
                if st_val[j] >= c[j]:
                    return (c[j] - entry) / r_dist, step
                cur_sl = st_val[j]
            elif st_dir[j] < 0 and c[j] <= cur_sl:
                return (c[j] - entry) / r_dist, step
        end_j = min(n - 1, i + max_bars)
        return (c[end_j] - entry) / r_dist, end_j - i
    else:
        entry = c[i]
        init_sl = max(st_val[i], c[i] + 1.5 * atr[i]) if st_dir[i] < 0 else (c[i] + 2.0 * atr[i])
        r_dist = max(init_sl - entry, 1.5 * atr[i])
        cur_sl = entry + r_dist
        for step in range(1, min(max_bars + 1, n - i)):
            j = i + step
            ask_op = o[j] + sp_price[j]
            ask_hi = h[j] + sp_price[j]
            ask_cl = c[j] + sp_price[j]
            if ask_hi >= cur_sl:
                fill = max(cur_sl, ask_op)  # exact gap slippage if Ask opens above cur_sl
                return (entry - fill) / r_dist, step
            if st_dir[j] < 0 and st_val[j] < cur_sl:
                # cannot set Buy-Stop below current Ask close ask_cl!
                if st_val[j] <= ask_cl:
                    return (entry - ask_cl) / r_dist, step
                cur_sl = st_val[j]
            elif st_dir[j] > 0 and ask_cl >= cur_sl:
                return (entry - ask_cl) / r_dist, step
        end_j = min(n - 1, i + max_bars)
        return (entry - (c[end_j] + sp_price[end_j])) / r_dist, end_j - i


def sim_fade_mr(o, h, l, c, atr, sp_price, i: int, side: int, u_atr: float = 2.0, l_atr: float = 1.2, max_bars: int = 24):
    n = len(c)
    if i >= n - 4:
        return np.nan, 1
    r_dist = l_atr * atr[i]
    if r_dist <= 0:
        return np.nan, 1
    if side > 0:
        entry = c[i] + sp_price[i]
        sl = entry - l_atr * atr[i]
        tp = entry + u_atr * atr[i]
        for step in range(1, min(max_bars + 1, n - i)):
            j = i + step
            if l[j] <= sl:
                fill = min(sl, o[j])
                return (fill - entry) / r_dist, step
            if h[j] >= tp:
                return (max(tp, o[j]) - entry) / r_dist, step
        end_j = min(n - 1, i + max_bars)
        return (c[end_j] - entry) / r_dist, end_j - i
    else:
        entry = c[i]
        sl = entry + l_atr * atr[i]
        tp = entry - u_atr * atr[i]
        for step in range(1, min(max_bars + 1, n - i)):
            j = i + step
            if h[j] + sp_price[j] >= sl:
                fill = max(sl, o[j] + sp_price[j])
                return (entry - fill) / r_dist, step
            if l[j] + sp_price[j] <= tp:
                return (entry - min(tp, o[j] + sp_price[j])) / r_dist, step
        end_j = min(n - 1, i + max_bars)
        return (entry - (c[end_j] + sp_price[end_j])) / r_dist, end_j - i


def summarize_r(rs: list[float]) -> dict:
    if len(rs) < 5:
        return {"n": len(rs), "mean_r": 0.0, "sum_r": 0.0, "pf": 0.0, "wr": 0.0, "t": 0.0}
    a = np.array(rs, dtype=np.float64)
    gp = float(a[a > 0].sum())
    gl = float(-a[a < 0].sum())
    pf = gp / gl if gl > 1e-9 else (99.0 if gp > 0 else 0.0)
    sd = float(a.std(ddof=1)) if len(a) > 1 else 0.0
    t = float(a.mean() / (sd / np.sqrt(len(a)))) if sd > 1e-12 else 0.0
    return {
        "n": int(len(a)),
        "mean_r": round(float(a.mean()), 4),
        "sum_r": round(float(a.sum()), 2),
        "pf": round(pf, 3),
        "wr": round(float((a > 0).mean() * 100.0), 1),
        "t": round(t, 2),
    }


def eval_stream(sig: np.ndarray, mode: np.ndarray, mask: np.ndarray,
                o, h, l, c, atr, sp_price, st_dir, st_val) -> dict:
    idx = np.where(mask & (sig != 0))[0]
    rs = []
    next_free = -1
    for i in idx:
        if i < next_free:
            continue
        if mode[i] == 1:
            r, dur = sim_st_ride(o, h, l, c, atr, sp_price, st_dir, st_val, i, int(sig[i]), 96)
        else:
            r, dur = sim_fade_mr(o, h, l, c, atr, sp_price, i, int(sig[i]), 2.0, 1.2, 24)
        if np.isfinite(r):
            rs.append(r)
            next_free = i + max(1, dur)
    return summarize_r(rs)


def test_chart(sym: str, path: Path, point: float, tf_min: int, is_24_7: bool):
    df = load_and_agg(path, tf_min)
    t = df["time"]
    o = df["open"].to_numpy(np.float64)
    h = df["high"].to_numpy(np.float64)
    l = df["low"].to_numpy(np.float64)
    c = df["close"].to_numpy(np.float64)
    v = df["tick_vol"].to_numpy(np.float64)
    sp_price = df["spread"].to_numpy(np.float64) * point
    n = len(c)

    atr = wilder_atr(h, l, c, 14)
    sp_atr = sp_price / np.maximum(atr, point)
    st_mult = 4.5 if tf_min <= 5 else 3.5
    h_cut = 0.90 if tf_min <= 5 else 0.92
    st_dir, st_flip, st_val = supertrend_with_band(h, l, c, atr, st_mult, 14)
    norm_var = rolling_norm_var(c, atr, 25, point)

    hawkes_win = max(16, int(240 // tf_min))
    hawkes_i = hawkes_seasonal(t, c, hawkes_win, 2.0)
    calm = hawkes_i < (12.0 * hawkes_win / 48.0)

    pat = ordinal_triplets(c)
    step_amp = np.zeros(n, dtype=np.float64)
    step_amp[2:] = (np.abs(c[2:] - c[1:-1]) + np.abs(c[1:-1] - c[:-2])) / np.maximum(atr[2:], point)
    v_rel = np.clip(v / ema_1d(v, 50), 0.2, 5.0)
    w_flow = step_amp * v_rel + 1e-6

    d_unw = weighted_renyi_decomposition(pat, np.ones(n), 25)
    d_flow = weighted_renyi_decomposition(pat, w_flow, 25)

    ema24 = ema_1d(c, 24)
    z_ema24 = (c - ema24) / np.maximum(atr, point)
    clv = ((c - l) - (h - c)) / np.maximum(h - l, point)

    hours = t.dt.hour.to_numpy(np.int32)
    sess_ok = np.ones(n, dtype=bool) if is_24_7 else ((hours >= 7) & (hours < 17))
    base_ok = (np.arange(n) >= 300) & sess_ok & (atr > point) & (sp_atr <= 0.35)
    years = t.dt.year.to_numpy(np.int32)
    tr_m = base_ok & (years <= 2025)
    te_m = base_ok & (years == 2026)

    # 0. OLD Advisor: SuperTrend flip inside unweighted Renyi tier
    old_sig = np.where((d_unw["h05"] <= h_cut) & (norm_var >= 0.47) & (st_flip != 0), st_flip, 0).astype(np.int8)
    old_mode = np.ones(n, dtype=np.int8)

    # 1. Pure Signed-Renyi Trend Entry (Flow-Weighted SR05 >= 0.14 + Low H0.5_flow + Hawkes Calm, riding ST stop)
    sr_dir = np.where(
        calm & (d_flow["h05"] <= h_cut) & (norm_var >= 0.47) & (np.abs(d_flow["sr05"]) >= 0.14),
        np.sign(d_flow["sr05"]),
        0,
    ).astype(np.int8)
    # Discrete Ignition Event: enters when SR05 freshly turns on (was 0 on prev bar) OR ST flips in SR05's favor!
    prev_sr = np.r_[0, sr_dir[:-1]]
    sr_ign = np.where((sr_dir != 0) & (sr_dir != prev_sr), sr_dir, 0).astype(np.int8)

    # 2. Pure High-Entropy Stretch Fade (Equilibrium snapback)
    rej_dn = (z_ema24 >= 1.8) & ((pat == 4) | (pat == 1)) & (clv <= -0.25)
    rej_up = (z_ema24 <= -1.8) & ((pat == 2) | (pat == 3)) & (clv >= 0.25)
    fade_sig = np.where(
        (d_flow["h05"] >= 0.91) & rej_up, 1,
        np.where((d_flow["h05"] >= 0.91) & rej_dn, -1, 0),
    ).astype(np.int8)

    # 3. Non-overlapping Episode Causal E[R] Calibrator across (Mode 1 = SR05 Ignition Trend, Mode 2 = High-H Fade)
    # Folds strictly AFTER each episode's actual exit bar `exit_bar <= i`!
    pending: list[tuple[int, int, float]] = []  # (exit_idx, mode_idx, realized_r)
    next_ep_free = [-1, -1]
    eff_n = [0.0, 0.0]
    sum_r = [0.0, 0.0]
    decay_ep = 0.985  # ~67 independent episodes half-life
    prior_n = 12.0

    cal_sig = np.zeros(n, dtype=np.int8)
    cal_mode = np.ones(n, dtype=np.int8)

    for i in range(300, n - 5):
        # Fold any episodes whose exit_idx <= i (strictly completed in the past!)
        if pending:
            still = []
            for ex_i, m_idx, r_val in pending:
                if ex_i <= i:
                    eff_n[m_idx] = eff_n[m_idx] * decay_ep + 1.0
                    sum_r[m_idx] = sum_r[m_idx] * decay_ep + r_val
                else:
                    still.append((ex_i, m_idx, r_val))
            pending = still

        if not base_ok[i]:
            continue

        # Queue non-overlapping background learning episodes whenever candidate fires
        if sr_ign[i] != 0 and i >= next_ep_free[0]:
            r_v, dur_v = sim_st_ride(o, h, l, c, atr, sp_price, st_dir, st_val, i, int(sr_ign[i]), 96)
            if np.isfinite(r_v):
                pending.append((i + max(1, dur_v), 0, r_v))
                next_ep_free[0] = i + max(1, dur_v)

        if fade_sig[i] != 0 and i >= next_ep_free[1]:
            r_v, dur_v = sim_fade_mr(o, h, l, c, atr, sp_price, i, int(fade_sig[i]), 2.0, 1.2, 24)
            if np.isfinite(r_v):
                pending.append((i + max(1, dur_v), 1, r_v))
                next_ep_free[1] = i + max(1, dur_v)

        # Posterior E[R] shrunk toward negative spread-cost prior (-sp_atr)
        er0 = -min(sp_atr[i], 0.5)
        post_tr = (sum_r[0] + prior_n * er0) / (eff_n[0] + prior_n) if eff_n[0] >= 10.0 else -1.0
        post_fd = (sum_r[1] + prior_n * er0) / (eff_n[1] + prior_n) if eff_n[1] >= 10.0 else -1.0

        if sr_ign[i] != 0 and post_tr >= 0.02:
            cal_sig[i] = sr_ign[i]
            cal_mode[i] = 1
        elif fade_sig[i] != 0 and post_fd >= 0.02:
            cal_sig[i] = fade_sig[i]
            cal_mode[i] = 2

    return {
        "OLD_ST_Flip": {
            "tr": eval_stream(old_sig, old_mode, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val),
            "te": eval_stream(old_sig, old_mode, te_m, o, h, l, c, atr, sp_price, st_dir, st_val),
        },
        "SR05_Ignition_Raw": {
            "tr": eval_stream(sr_ign, old_mode, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val),
            "te": eval_stream(sr_ign, old_mode, te_m, o, h, l, c, atr, sp_price, st_dir, st_val),
        },
        "HighH_Fade_Raw": {
            "tr": eval_stream(fade_sig, np.full(n, 2, np.int8), tr_m, o, h, l, c, atr, sp_price, st_dir, st_val),
            "te": eval_stream(fade_sig, np.full(n, 2, np.int8), te_m, o, h, l, c, atr, sp_price, st_dir, st_val),
        },
        "Unified_Calibrated_ER": {
            "tr": eval_stream(cal_sig, cal_mode, tr_m, o, h, l, c, atr, sp_price, st_dir, st_val),
            "te": eval_stream(cal_sig, cal_mode, te_m, o, h, l, c, atr, sp_price, st_dir, st_val),
        },
    }


def main():
    datasets = [
        ("EURUSD", DATA_DIR / "eurm1.csv", 1e-5, False),
        ("XAUUSD", DATA_DIR / "xaum1.csv", 1e-3, False),
        ("BTCUSD", DATA_DIR / "btcm1.csv", 1e-2, True),
    ]
    out = {}
    for sym, path, pt, is247 in datasets:
        for tf in (5, 15):
            k = f"{sym}_M{tf}"
            r = test_chart(sym, path, pt, tf, is247)
            out[k] = r
            print(f"\n=== {k} ===")
            for name, m in r.items():
                tr, te = m["tr"], m["te"]
                print(f"  {name:22s} | TR E[R]={tr['mean_r']:+.3f} (PF {tr['pf']:.2f}, n={tr['n']:4d}) -> "
                      f"OOS26 E[R]={te['mean_r']:+.3f} (PF {te['pf']:.2f}, WR {te['wr']:4.1f}%, "
                      f"sumR={te['sum_r']:+6.1f}R, t={te['t']:+.2f}, n={te['n']:3d})")
    (Path(__file__).resolve().parent / "reports/tables/advisor_v2_oos.json").write_text(
        json.dumps(out, indent=2), encoding="utf-8"
    )


if __name__ == "__main__":
    main()
