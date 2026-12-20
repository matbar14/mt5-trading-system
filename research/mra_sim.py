#!/usr/bin/env python3
"""Python replica of ManualRenyiAdvisor v2.2 signal engine (for parameter sweeps on H1/H4).

This is NOT trading advice and does not touch the advisor source. It reproduces the
causal signal logic (flow Renyi H_alpha, signed D_0.5, SuperTrend, virtual episode
Bayesian E[R] calibration, fade mode, session/spread filters) bar by bar so a
parameter grid can be evaluated on OHLC history without invoking MT5 tester.
"""
from __future__ import annotations

import math
from dataclasses import dataclass, field
import numpy as np
import pandas as pd

_POINT = 0.00001
_DIGITS = 5


def _tanh(x: float) -> float:
    if x > 20.0:
        return 1.0
    if x < -20.0:
        return -1.0
    e2 = math.exp(2.0 * x)
    return (e2 - 1.0) / (e2 + 1.0)


def triplet_pattern(a: float, b: float, c: float) -> int:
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


@dataclass
class Params:
    sign_mode: int = 1              # 0 trend-only, 1 dual auto
    auto_tf: bool = True
    st_mult: float = 3.5
    high_renyi: float = 0.92
    base_shan: float = 0.92
    atr_period: int = 14
    pe_window: int = 25
    alpha: float = 0.50
    min_norm_var: float = 0.47
    min_signed_renyi: float = 0.14
    fade_min_renyi: float = 0.91
    fade_z_stretch: float = 1.80
    min_expected_r: float = 0.02
    tier2_expected_r: float = 0.12
    calib_bars: int = 3500
    use_session: bool = True
    session_start: int = 7
    session_end: int = 17
    skip_rollover: bool = True
    max_spread_atr: float = 0.35
    hawkes_window: int = 48
    hawkes_sig: float = 2.0
    hawkes_storm: float = 12.0
    breakout_bars: int = 10
    enable_tick_burst: bool = True


def _allow_session(t_hour: int, p: Params) -> bool:
    if p.skip_rollover and (t_hour == 21 or t_hour == 22):
        return False
    if not p.use_session:
        return True
    if p.session_start <= p.session_end:
        return p.session_start <= t_hour < p.session_end
    return t_hour >= p.session_start or t_hour < p.session_end


def _compute_trend_levels(side: int, close_bid: float, sp_price: float, atr_val: float,
                          st_dir: int, st_band: float):
    if side > 0:
        entry_ask = close_bid + sp_price
        if st_dir > 0 and st_band < close_bid:
            raw_sl = min(st_band, close_bid - 1.5 * atr_val)
        else:
            raw_sl = close_bid - 2.0 * atr_val
        rdist = max(entry_ask - raw_sl, 1.5 * atr_val)
        sl = entry_ask - rdist
        tp = entry_ask + 2.0 * rdist
    else:
        entry_bid = close_bid
        if st_dir < 0 and st_band > close_bid:
            raw_sl = max(st_band + sp_price, close_bid + 1.5 * atr_val)
        else:
            raw_sl = close_bid + 2.0 * atr_val + sp_price
        rdist = max(raw_sl - entry_bid, 1.5 * atr_val)
        sl = entry_bid + rdist
        tp = entry_bid - 2.0 * rdist
    return round(sl, _DIGITS), round(tp, _DIGITS), rdist


def simulate(bars: pd.DataFrame, p: Params | None = None, start_index: int = 0,
             tf_sec: int = 3600) -> dict:
    """Run causal advisor signal engine over bars (columns: time, open, high, low, close, tick_vol, spread)."""
    p = p or Params()
    close = bars["close"].to_numpy(float)
    high = bars["high"].to_numpy(float)
    low = bars["low"].to_numpy(float)
    op = bars["open"].to_numpy(float)
    tv_arr = bars["tick_vol"].to_numpy(float)
    sp_arr = bars["spread"].to_numpy(float) * _POINT
    times = bars["time"]
    hours = times.dt.hour.to_numpy()
    n = len(bars)

    atr = np.zeros(n)
    st_dir = np.zeros(n, dtype=int)
    st_val = np.zeros(n)
    pat = np.full(n, -1, dtype=int)
    w = np.zeros(n)

    # state
    tr_sum = 0.0
    upper = lower = 0.0
    direction = 1
    ema_vol = max(tv_arr[0], 1.0) if n else 1.0
    ema24 = close[0] if n else 0.0
    a_vol = 2.0 / 51.0
    a_ema24 = 2.0 / 25.0

    p_sec = 3600  # overridden by caller timeframe via tf_sec
    return _simulate_body(bars, p, close, high, low, op, tv_arr, sp_arr, hours, n,
                          atr, st_dir, st_val, pat, w, tr_sum, upper, lower, direction,
                          ema_vol, ema24, a_vol, a_ema24, start_index, tf_sec)


def _simulate_body(bars, p, close, high, low, op, tv_arr, sp_arr, hours, n,
                   atr, st_dir, st_val, pat, w, tr_sum, upper, lower, direction,
                   ema_vol, ema24, a_vol, a_ema24, start_index, tf_sec=3600):
    times = bars["time"]
    # local Hawkes tracker
    loc_hwin = max(12, (4 * 3600) // tf_sec)
    loc_cut = p.hawkes_storm * (loc_hwin / 48.0)
    loc_tod = np.zeros(24)
    big_flag = np.zeros(n, dtype=int)
    big_run = 0

    # episodes
    ep1_open = False; ep1_side = 0; ep1_age = 0; ep1_entry = ep1_rdist = ep1_sl = 0.0
    ep2_open = False; ep2_side = 0; ep2_age = 0; ep2_entry = ep2_rdist = ep2_sl = ep2_tp = 0.0
    ep_decay = 0.985
    tr_eff_n = tr_sum_r = tr_sum_w = 0.0
    fd_eff_n = fd_sum_r = fd_sum_w = 0.0
    prior_n = 12.0

    ede_horiz = 6; ede_decay = 0.998
    ede_sum = np.zeros(15); ede_sq = np.zeros(15); ede_pos = np.zeros(15); ede_n = np.zeros(15)
    ede_cell = np.full(n, -1, dtype=int)

    prev_raw_trend = 0
    signals = []         # fired arrows
    bar_state = np.zeros(n, dtype=np.int8)   # 0 none, 1 trend, 2 fade
    tier_out = np.zeros(n, dtype=np.int8)
    bar_saf = []         # store side/ER for diagnostics maybe arrays below
    side_arr = np.zeros(n, dtype=int)
    er_arr = np.zeros(n)
    rdist_arr = np.zeros(n); sl_arr = np.zeros(n); tp_arr = np.zeros(n)

    win = p.pe_window
    n_trip = win - 2

    st_mult = p.st_mult
    if p.auto_tf:
        # H1/H4 > M15 -> 3.5 / 0.92 / 0.92 (M5: 4.5/0.90)
        st_mult, high_renyi, base_shan = 3.5, 0.92, 0.92
    else:
        high_renyi, base_shan = p.high_renyi, p.base_shan

    is_crypto = False

    for i in range(n):
        prev_c = close[i - 1] if i > 0 else op[i]
        tr = max(high[i] - low[i], max(abs(high[i] - prev_c), abs(low[i] - prev_c)))
        if i < p.atr_period:
            tr_sum += tr
            atr[i] = tr_sum / (i + 1)
        else:
            atr[i] = (atr[i - 1] * (p.atr_period - 1) + tr) / p.atr_period

        tv = max(tv_arr[i], 1.0)
        ema_vol = tv if i == 0 else ema_vol * (1.0 - a_vol) + tv * a_vol
        ema24 = close[i] if i == 0 else ema24 * (1.0 - a_ema24) + close[i] * a_ema24
        v_rel = max(0.2, min(5.0, tv / max(ema_vol, 1e-9)))
        if i >= 2:
            pat[i] = triplet_pattern(close[i - 2], close[i - 1], close[i])
            amp = (abs(close[i] - close[i - 1]) + abs(close[i - 1] - close[i - 2])) / max(atr[i], _POINT)
            w[i] = amp * v_rel + 1e-6
        else:
            pat[i] = -1
            w[i] = 1e-6

        # seasonal Hawkes
        if i >= 1:
            hr = int(hours[i])
            abs_ret = abs(close[i] - close[i - 1])
            if loc_tod[hr] > 0.0 and abs_ret / loc_tod[hr] >= p.hawkes_sig:
                big_flag[i] = 1
            loc_tod[hr] = abs_ret if loc_tod[hr] <= 0.0 else loc_tod[hr] * 0.99 + abs_ret * 0.01
            big_run += int(big_flag[i])
            if i > loc_hwin:
                big_run -= int(big_flag[i - loc_hwin])

        # SuperTrend
        hl = 0.5 * (high[i] + low[i])
        raw_u = hl + st_mult * atr[i]
        raw_l = hl - st_mult * atr[i]
        if i < p.atr_period:
            upper, lower = raw_u, raw_l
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
        sp_i = sp_arr[i] if sp_arr[i] > 0 else (close[i] * 0.00001)

        # advance episodes on bar i
        if ep1_open:
            ep1_age += 1
            closed1 = False; r_out = 0.0
            if ep1_side > 0:
                if low[i] <= ep1_sl:
                    fill = min(ep1_sl, op[i]); r_out = (fill - ep1_entry) / ep1_rdist; closed1 = True
                elif direction < 0 and close[i] <= ep1_sl:
                    r_out = (close[i] - ep1_entry) / ep1_rdist; closed1 = True
                elif ep1_age >= 96:
                    r_out = (close[i] - ep1_entry) / ep1_rdist; closed1 = True
                elif direction > 0 and ep1_sl < st_val[i] < close[i] - _POINT:
                    ep1_sl = st_val[i]
            else:
                ask_op = op[i] + sp_i; ask_hi = high[i] + sp_i; ask_cl = close[i] + sp_i; st_ask = st_val[i] + sp_i
                if ask_hi >= ep1_sl:
                    fill = max(ep1_sl, ask_op); r_out = (ep1_entry - fill) / ep1_rdist; closed1 = True
                elif direction > 0 and ask_cl >= ep1_sl:
                    r_out = (ep1_entry - ask_cl) / ep1_rdist; closed1 = True
                elif ep1_age >= 96:
                    r_out = (ep1_entry - ask_cl) / ep1_rdist; closed1 = True
                elif direction < 0 and st_ask < ep1_sl and st_ask > ask_cl + _POINT:
                    ep1_sl = st_ask
            if closed1:
                tr_eff_n = tr_eff_n * ep_decay + 1.0
                tr_sum_r = tr_sum_r * ep_decay + r_out
                tr_sum_w = tr_sum_w * ep_decay + (1.0 if r_out > 0.0 else 0.0)
                ep1_open = False

        if ep2_open:
            ep2_age += 1
            closed2 = False; r_out2 = 0.0
            if ep2_side > 0:
                if low[i] <= ep2_sl:
                    r_out2 = (min(ep2_sl, op[i]) - ep2_entry) / ep2_rdist; closed2 = True
                elif high[i] >= ep2_tp:
                    r_out2 = (max(ep2_tp, op[i]) - ep2_entry) / ep2_rdist; closed2 = True
                elif ep2_age >= 24:
                    r_out2 = (close[i] - ep2_entry) / ep2_rdist; closed2 = True
            else:
                ask_op = op[i] + sp_i; ask_hi = high[i] + sp_i; ask_lo = low[i] + sp_i; ask_cl = close[i] + sp_i
                if ask_hi >= ep2_sl:
                    r_out2 = (ep2_entry - max(ep2_sl, ask_op)) / ep2_rdist; closed2 = True
                elif ask_lo <= ep2_tp:
                    r_out2 = (ep2_entry - min(ep2_tp, ask_op)) / ep2_rdist; closed2 = True
                elif ep2_age >= 24:
                    r_out2 = (ep2_entry - ask_cl) / ep2_rdist; closed2 = True
            if closed2:
                fd_eff_n = fd_eff_n * ep_decay + 1.0
                fd_sum_r = fd_sum_r * ep_decay + r_out2
                fd_sum_w = fd_sum_w * ep_decay + (1.0 if r_out2 > 0.0 else 0.0)
                ep2_open = False

        if i < win + 2:
            # still update prev_raw_trend? In advisor `continue` occurs before computing signals and before prevRawTrendDir update.
            continue

        # flow Renyi decomposition
        first_trip = i - n_trip + 1
        if first_trip < 0:
            continue
        cnt_u = np.zeros(6, dtype=int)
        sum_w = np.zeros(6)
        tot_w = 0.0
        for k in range(first_trip, i + 1):
            pk = pat[k]
            if pk < 0 or pk > 5:
                continue
            cnt_u[pk] += 1
            wk = w[k]
            sum_w[pk] += wk
            tot_w += wk
        if tot_w <= 1e-12:
            h_rw = h_ru = h_su = 1.0; s_d05 = 0.0
        else:
            h_shan_u = 0.0; pow_u = 0.0
            for m in range(6):
                if cnt_u[m] > 0:
                    pu = cnt_u[m] / n_trip
                    h_shan_u -= pu * math.log(pu)
                    pow_u += pu ** p.alpha
            h_su = h_shan_u / math.log(6.0)
            h_ru = (math.log(max(1e-12, pow_u)) / (1.0 - p.alpha)) / math.log(6.0)
            pw = sum_w / tot_w
            sqw = np.sqrt(np.maximum(pw, 0.0))
            # difference from code: code computes powW only if pw>1e-12, but probability sum=1; use same
            pow_w = 0.0
            for m in range(6):
                if pw[m] > 1e-12:
                    pow_w += pw[m] ** p.alpha
            h_rw = (math.log(max(1e-12, pow_w)) / (1.0 - p.alpha)) / math.log(6.0)
            mp = (0, 2, 1); mm = (5, 4, 3)
            d05 = 0.0
            for q in range(3):
                diff = pw[mp[q]] - pw[mm[q]]
                sgn = 1.0 if diff > 0 else (-1.0 if diff < 0 else 0.0)
                dsq = sqw[mp[q]] - sqw[mm[q]]
                d05 += sgn * dsq * dsq
            s_d05 = d05

        # norm var
        n_rets = win - 1
        if i < n_rets:
            v_r = 0.0
        else:
            ks = np.arange(i - n_rets + 1, i + 1)
            z = (close[ks] - close[ks - 1]) / np.maximum(atr[ks], _POINT)
            mu = z.mean()
            v_r = float(np.mean((z - mu) ** 2))

        z_str = (close[i] - ema24) / max(atr[i], _POINT)
        rng_i = max(high[i] - low[i], _POINT)
        clv_i = ((close[i] - low[i]) - (high[i] - close[i])) / rng_i

        # EDE update (fold matured sample src=i-6)
        src = i - ede_horiz
        if src >= win + 4 and ede_cell[src] >= 0 and atr[src] > _POINT:
            cs = ede_cell[src]
            fwd6 = (close[i] - close[src]) / atr[src]
            ede_sum[cs] = ede_sum[cs] * ede_decay + fwd6
            ede_sq[cs] = ede_sq[cs] * ede_decay + fwd6 * fwd6
            ede_pos[cs] = ede_pos[cs] * ede_decay + (1.0 if fwd6 > 0 else (0.0 if fwd6 < 0 else 0.5))
            ede_n[cs] = ede_n[cs] * ede_decay + 1.0
        q4 = (close[i] - close[i - 4]) / max(atr[i], _POINT) if i >= 4 else 0.0
        # EDECell
        if q4 <= -2.0: db = 0
        elif q4 <= -1.0: db = 1
        elif q4 < 1.0: db = 2
        elif q4 < 2.0: db = 3
        else: db = 4
        if h_rw <= 0.88: hb = 0
        elif h_rw <= 0.94: hb = 1
        else: hb = 2
        ede_cell[i] = db * 3 + hb

        sess_ok = _allow_session(int(hours[i]), p)
        sp_ok = (atr[i] > _POINT and (p.max_spread_atr <= 0.0 or sp_i <= atr[i] * p.max_spread_atr))
        is_calm = big_run < loc_cut

        raw_trend = 0
        if is_calm and v_r >= p.min_norm_var and (h_rw <= high_renyi or h_su <= base_shan) \
                and abs(s_d05) >= p.min_signed_renyi:
            raw_trend = 1 if s_d05 > 0 else -1

        fresh_trend = (raw_trend != 0 and (raw_trend != prev_raw_trend or (direction != prev_d and direction == raw_trend)))
        prev_raw_trend = raw_trend

        raw_fade = 0
        if p.sign_mode == 1 and h_rw >= p.fade_min_renyi:
            if z_str <= -p.fade_z_stretch and pat[i] in (2, 3) and clv_i >= 0.25:
                raw_fade = 1
            elif z_str >= p.fade_z_stretch and pat[i] in (4, 1) and clv_i <= -0.25:
                raw_fade = -1

        sp_atr_i = min(0.50, sp_i / max(atr[i], _POINT))
        er_prior = -sp_atr_i
        post_tr = (tr_sum_r + prior_n * er_prior) / (tr_eff_n + prior_n) if tr_eff_n >= 8.0 else 0.05
        post_fd = (fd_sum_r + prior_n * er_prior) / (fd_eff_n + prior_n) if fd_eff_n >= 8.0 else 0.0
        wr_tr = (tr_sum_w + prior_n * 0.36) / (tr_eff_n + prior_n) * 100.0 if tr_eff_n >= 1.0 else 38.0
        wr_fd = (fd_sum_w + prior_n * 0.38) / (fd_eff_n + prior_n) * 100.0 if fd_eff_n >= 1.0 else 40.0

        if sess_ok and sp_ok and i >= 60:
            if fresh_trend and not ep1_open:
                sl1, tp1, rd1 = _compute_trend_levels(raw_trend, close[i], sp_i, atr[i], direction, st_val[i])
                ep1_open = True; ep1_side = raw_trend; ep1_age = 0
                ep1_entry = (close[i] + sp_i) if raw_trend > 0 else close[i]
                ep1_rdist = rd1; ep1_sl = sl1
            if raw_fade != 0 and not ep2_open:
                rd2 = 1.2 * atr[i]
                ep2_open = True; ep2_side = raw_fade; ep2_age = 0
                ep2_entry = (close[i] + sp_i) if raw_fade > 0 else close[i]
                ep2_rdist = rd2
                ep2_sl = (ep2_entry - rd2) if raw_fade > 0 else (ep2_entry + rd2)
                ep2_tp = (ep2_entry + 2.0 * atr[i]) if raw_fade > 0 else (ep2_entry - 2.0 * atr[i])

        bar_side = 0; bar_mode = 0; bar_tier = 0; bar_er = 0.0
        if raw_trend != 0 and post_tr >= p.min_expected_r:
            bar_side = raw_trend; bar_mode = 1; bar_er = post_tr
            tier_i = 2 if (post_tr >= p.tier2_expected_r and h_rw <= high_renyi and abs(s_d05) >= 0.20) else 1
        elif raw_fade != 0 and post_fd >= p.min_expected_r:
            bar_side = raw_fade; bar_mode = 2; bar_er = post_fd
            tier_i = 2 if post_fd >= p.tier2_expected_r else 1
        else:
            tier_i = 0

        fire = ((bar_mode == 1 and fresh_trend) or (bar_mode == 2 and raw_fade != 0)) \
            and tier_i >= 1 and sess_ok and sp_ok
        bar_state[i] = bar_mode
        tier_out[i] = tier_i
        side_arr[i] = bar_side
        er_arr[i] = bar_er
        if fire:
            # active stop/tp in HUD for the fired bar
            if bar_mode == 2:
                entry_ref = (close[i] + sp_i) if bar_side > 0 else close[i]
                sl = entry_ref - 1.2 * atr[i] if bar_side > 0 else entry_ref + 1.2 * atr[i]
                tp = entry_ref + 2.0 * atr[i] if bar_side > 0 else entry_ref - 2.0 * atr[i]
            else:
                sl, tp, _ = _compute_trend_levels(bar_side, close[i], sp_i, atr[i], direction, st_val[i])
            signals.append({
                "i": i, "time": times.iloc[i], "side": bar_side, "mode": bar_mode,
                "tier": tier_i, "er": bar_er, "sl": round(sl, _DIGITS),
                "tp": round(tp, _DIGITS), "close": close[i],
            })

    return {
        "signals": signals, "bar_mode": bar_state, "bar_tier": tier_out,
        "side": side_arr, "er": er_arr, "atr": atr, "st_dir": st_dir, "st_val": st_val,
        "close": close, "times": times,
    }
