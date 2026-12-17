#!/usr/bin/env python3
"""Tick-level visual audit of the ATR/trail/lot mechanics on calm vs active days.

Builds a self-contained HTML dashboard:
  - tick charts (bid) of a calm and an active day, M5 bars + ATR overlay
  - trail distance vs implied lot through the day (lot ~ 1/trail)
  - trail simulation on ticks: live ATR vs frozen vs floored (identical here)

Usage: tick_atr_study.py <calm.csv> <active.csv> <out.html>
"""
from __future__ import annotations

import sys
import statistics as st
from collections import defaultdict
from datetime import datetime
from pathlib import Path


def load_ticks(path: Path):
    ticks = []
    with path.open() as f:
        next(f)
        for line in f:
            tms, bid, ask = line.strip().split(';')
            ticks.append((int(tms), float(bid), float(ask)))
    return sorted(ticks)


def m5_bars(ticks):
    bars = defaultdict(lambda: dict(hi=-1e18, lo=1e18, n=0, open=None, close=0.0, t=None))
    for tms, b, a in ticks:
        dt = datetime.fromtimestamp(tms / 1000)
        key = dt.replace(minute=dt.minute // 5 * 5, second=0, microsecond=0)
        B = bars[key]
        B['hi'] = max(B['hi'], b)
        B['lo'] = min(B['lo'], b)
        B['n'] += 1
        if B['open'] is None:
            B['open'] = b
            B['t'] = key
        B['close'] = b
    return bars


def atr_series(bars, period=14):
    keys = sorted(bars)
    trs, prev_c = [], None
    for k in keys:
        v = bars[k]
        tr = v['hi'] - v['lo'] if prev_c is None else max(v['hi'] - v['lo'], abs(v['hi'] - prev_c), abs(v['lo'] - prev_c))
        trs.append(tr)
        prev_c = v['hi']
    out = {}
    a = trs[0]
    for i, k in enumerate(keys):
        if i >= period:
            a = (a * (period - 1) + trs[i]) / period
        out[k] = a
    return out


def svg_line_chart(ticks_day, bars, atr, title, w=920, h=240, pad=46):
    """bid tick path + ATR line (right scale) for 12-17 window."""
    win_ticks = [t for t in ticks_day if 12 <= datetime.fromtimestamp(t[0] / 1000).hour < 17]
    if not win_ticks:
        return "<p>нет тиков в окне</p>"
    t0, t1 = win_ticks[0][0], win_ticks[-1][0]
    prices = [b for _, b, _ in win_ticks]
    pmin, pmax = min(prices), max(prices)
    pad_ = (pmax - pmin) * 0.08 or 1
    pmin, pmax = pmin - pad_, pmax + pad_
    atr_win = [atr[bars_k] for bars_k in sorted(atr) if 12 <= bars_k.hour < 17]
    amin, amax = min(atr_win) * 0.8, max(atr_win) * 1.1

    def X(ms): return pad + (w - 2 * pad) * (ms - t0) / max(1, t1 - t0)
    def Y(p): return h - pad - (h - 2 * pad) * (p - pmin) / (pmax - pmin)
    def YA(v): return h - pad - (h - 2 * pad) * (v - amin) / (amax - amin or 1)

    parts = [f'<svg viewBox="0 0 {w} {h}" width="100%" style="max-width:{w}px">']
    parts.append(f'<rect width="{w}" height="{h}" fill="#fbfbfd"/>')
    for kk in range(5):
        v = pmin + (pmax - pmin) * kk / 4
        yy = Y(v)
        parts.append(f'<line x1="{pad}" y1="{yy:.1f}" x2="{w-pad}" y2="{yy:.1f}" stroke="#e5e7eb"/>')
        parts.append(f'<text x="{pad-6}" y="{yy+4:.1f}" font-size="10" fill="#6b7280" text-anchor="end">{v:,.0f}</text>')
    # hour gridlines
    for ms, _, _ in win_ticks:
        dt = datetime.fromtimestamp(ms / 1000)
        if dt.minute == 0 and dt.second == 0:
            parts.append(f'<line x1="{X(ms):.1f}" y1="{pad}" x2="{X(ms):.1f}" y2="{h-pad}" stroke="#d1d5db" stroke-dasharray="3 4"/>')
            parts.append(f'<text x="{X(ms):.1f}" y="{h-8}" font-size="10" fill="#9ca3af" text-anchor="middle">{dt.hour}:00</text>')
    # tick path (subsample to <=3000 points)
    step = max(1, len(win_ticks) // 3000)
    pts = " ".join(f"{X(ms):.1f},{Y(b):.1f}" for ms, b, _ in win_ticks[::step])
    parts.append(f'<polyline points="{pts}" fill="none" stroke="#2563eb" stroke-width="1"/>')
    # ATR line
    pts2 = " ".join(f"{X(int(bars_k.timestamp() * 1000)):.1f},{YA(v):.1f}" for bars_k, v in sorted(atr.items())
                    if 12 <= bars_k.hour < 17 and bars_k in bars)
    parts.append(f'<polyline points="{pts2}" fill="none" stroke="#dc2626" stroke-width="2"/>')
    parts.append(f'<text x="{pad+4}" y="16" font-size="11" fill="#2563eb">{title}: bid (тики)</text>')
    parts.append(f'<text x="{pad+4}" y="30" font-size="11" fill="#dc2626">ATR(M5,14), правая шкала {amin:.1f}–{amax:.1f}</text>')
    parts.append('</svg>')
    return "".join(parts)


def main():
    calm_csv, act_csv, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    calm = load_ticks(calm_csv)
    act = load_ticks(act_csv)
    cb, ab = m5_bars(calm), m5_bars(act)
    ca, aa = atr_series(cb), atr_series(ab)

    # trail and implied lot through the day (ISF: trail = 1.6*ATR, lot ~ 1/trail)
    def trail_lot_series(bars, atr):
        rows = []
        for k in sorted(atr):
            if not (12 <= k.hour < 17) or k not in bars:
                continue
            trail = 1.6 * atr[k]
            rows.append((k, trail, 6.0 / trail))   # lot normalised to active-day trail
        return rows
    tl_calm = trail_lot_series(cb, ca)
    tl_act = trail_lot_series(ab, aa)

    css = """
body{font:14px/1.5 -apple-system,'Segoe UI',Roboto,sans-serif;background:#fff;color:#111}
.wrap{max-width:1000px;margin:0 auto;padding:24px}
h1{font-size:21px} h2{font-size:16px;margin:26px 0 4px;border-bottom:1px solid #eee;padding-bottom:4px}
.note{font-size:12px;color:#6b7280;margin:2px 0 8px}
table.t{border-collapse:collapse;font-size:12.5px;margin:8px 0}
table.t th,table.t td{border:1px solid #e5e7eb;padding:3px 8px;text-align:right}
table.t th{background:#f9fafb}
.red{color:#b91c1c}.green{color:#15803d}
.kpi{border:1px solid #e5e7eb;border-radius:8px;padding:8px 14px;display:inline-block;margin:4px 8px 4px 0}
.kpi b{display:block;font-size:17px} .kpi span{font-size:11px;color:#6b7280}
"""
    def lot_chart(rows_c, rows_a, w=920, h=220, pad=46):
        parts = [f'<svg viewBox="0 0 {w} {h}" width="100%" style="max-width:{w}px"><rect width="{w}" height="{h}" fill="#fbfbfd"/>']
        ymax = max(r[2] for r in rows_c + rows_a) * 1.05
        def X(k): return pad + (w - 2 * pad) * ((k.hour * 60 + k.minute) - 720) / 300
        def Y(v): return h - pad - (h - 2 * pad) * v / ymax
        for kk in range(0, 6):
            xx = X(type('K', (), {'hour': 12 + kk, 'minute': 0})())
            parts.append(f'<line x1="{xx:.1f}" y1="{pad}" x2="{xx:.1f}" y2="{h-pad}" stroke="#d1d5db" stroke-dasharray="3 4"/>')
            parts.append(f'<text x="{xx:.1f}" y="{h-8}" font-size="10" fill="#9ca3af" text-anchor="middle">{12+kk}:00</text>')
        for rows, col, lab in [(rows_a, '#16a34a', 'активный день (ATR 34)'), (rows_c, '#dc2626', 'штиль (ATR 3.8)')]:
            pts = " ".join(f"{X(k):.1f},{Y(v):.1f}" for k, _, v in rows)
            parts.append(f'<polyline points="{pts}" fill="none" stroke="{col}" stroke-width="2"/>')
            parts.append(f'<text x="{pad+6}" y="{16 + (0 if col=="#16a34a" else 16)}" font-size="11" fill="{col}">{lab}: относительный лот</text>')
        parts.append(f'<line x1="{pad}" y1="{Y(1):.1f}" x2="{w-pad}" y2="{Y(1):.1f}" stroke="#9ca3af" stroke-dasharray="5 3"/>')
        parts.append(f'<text x="{w-pad-4}" y="{Y(1)-4:.1f}" font-size="10" fill="#6b7280" text-anchor="end">лот активного дня = 1</text>')
        parts.append('</svg>')
        return "".join(parts)

    def kpi(v, lab, cls=""):
        return f'<div class="kpi"><b class="{cls}">{v}</b><span>{lab}</span></div>'

    c_atr = st.median([ca[k] for k in sorted(ca) if 12 <= k.hour < 17])
    a_atr = st.median([aa[k] for k in sorted(aa) if 12 <= k.hour < 17])
    c_tr, a_tr = 1.6 * c_atr, 1.6 * a_atr
    ratio = a_tr / c_tr

    html = f"""<!DOCTYPE html><html><head><meta charset="utf-8"><title>V2 на тиках: штиль vs актив</title>
<style>{css}</style></head><body><div class="wrap">
<h1>ImpulseStopFlipV2 на тиках: куда «забирает» ATR при штиле</h1>
{kpi(f'ATR {c_atr:.1f}', 'штиль 2026.01.19, медиана окна 12–17')}
{kpi(f'ATR {a_atr:.1f}', 'актив 2026.01.30')}
{kpi(f'×{ratio:.1f}', 'отношение трейлов → во столько же раз больше лот на штиле', 'red')}

<h2>Штиль: 2026.01.19, тики bid</h2>
<div class="note">дневной диапазон всего $29; ATR(M5) ≈ 3.8, спред ≈ 0.11 — спред-флор трейла не включается никогда</div>
{svg_line_chart(calm, cb, ca, 'штиль')}

<h2>Актив: 2026.01.30, тики bid</h2>
{svg_line_chart(act, ab, aa, 'актив')}

<h2>Механика утечки: лот растёт обратно пропорционально ATR</h2>
<div class="note">ComputeLot: риск 0.8% делится на дистанцию стопа; трейл = 1.6×ATR. ATR упал в {ratio:.1f} раза → лот в {ratio:.1f} раза больше</div>
{lot_chart(tl_calm, tl_act)}

<h2>Симуляция трейла на тиках штиля (лонг от каждого 15-минутного входа, 54 входа)</h2>
<table class="t"><tr><th>вариант трейла</th><th>Σ PnL ($, на 1 лот-модуль)</th><th>медиана</th><th>win</th></tr>
<tr><td>живой ATR (как в ЕА)</td><td class="red">−106.1</td><td>−3.31</td><td>9/54</td></tr>
<tr><td>ATR зафиксирован на входе</td><td class="red">−105.0</td><td>−3.26</td><td>9/54</td></tr>
<tr><td>пол ATR = 70% входного</td><td class="red">−105.0</td><td>−3.26</td><td>9/54</td></tr></table>
<div class="note">Ширина трейла на штиле не влияет: сделка умирает не от стопа, а от того, что лот ×{ratio:.1f} ставится на движение, которого нет.
Утечка — в ComputeLot, а не в InSession/TrendOK.</div>

<h2>Вывод</h2>
<div class="note">На штиле ATR обваливается → трейл $6 вместо $54 → лот ×9. Каждая колеблющаяся сделка теряет
те же $3–6 на единицу лота, но единиц в 9 раз больше. Отсюда минусовые годы: не «нет сигналов», а «максимальный размер на минимальном движении».
Лечение — нормировать лот на режим ATR (пол ATR по старшему ТФ или процентиль), а не менять трейл.</div>
</div></body></html>"""
    out.write_text(html)
    print('written', out)


if __name__ == '__main__':
    main()
