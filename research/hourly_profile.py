#!/usr/bin/env python3
"""Why the American session: hourly profile of cost, move size and results.

For each server hour this measures
    vol  - M5 ATR at that hour (how much the market moves)
    cost - spread / ATR at that hour (what the round trip costs relative to it)
    edge - available |move| over the holding horizon / ATR
and lays the realised PnL of the audited experts on top, so a session filter can
be judged by mechanism instead of by whichever hour happened to pay.

Usage: hourly_profile.py <m1.csv> <point> <report1> [report2 ...]
"""
from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
from capture_audit import build_trades, parse_deals  # noqa: E402
from forward_info import rolling_atr  # noqa: E402


def load(path: Path, point: float):
    raw = path.read_text().splitlines()
    rows = [x.split(";") for x in raw[1:] if x.count(";") >= 6]
    a = np.array([[float(v) for v in r[1:7]] for r in rows])
    hours = np.array([int(r[0][11:13]) for r in rows])
    years = np.array([int(r[0][:4]) for r in rows])
    return a[:, 1], a[:, 2], a[:, 3], a[:, 5] * point, a[:, 4], hours, years


def agg5(x, how="last"):
    n = len(x) // 5 * 5
    x = x[:n].reshape(-1, 5)
    return {"last": x[:, -1], "max": x.max(axis=1), "min": x.min(axis=1),
            "sum": x.sum(axis=1)}[how]


def svg_bars(labels, values, width=820, height=250, pad=42, colour="#2563eb",
             suffix="", zero_line=True):
    mx = max(abs(v) for v in values) or 1
    bw = (width - 2 * pad) / len(values)
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect width="{width}" height="{height}" fill="#fbfbfd"/>')
    mid = height - pad
    if zero_line:
        parts.append(f'<line x1="{pad}" y1="{mid}" x2="{width-pad}" y2="{mid}" stroke="#cbd5e1"/>')
    for i, v in enumerate(values):
        h = (height - 2.2 * pad) * abs(v) / mx
        x = pad + i * bw + 1
        y = mid - h if v >= 0 else mid
        col = colour if v >= 0 else "#dc2626"
        parts.append(f'<rect x="{x:.1f}" y="{y:.1f}" width="{bw-2:.1f}" height="{max(h,0.6):.1f}" fill="{col}" fill-opacity="0.85"/>')
        if i % 2 == 0:
            parts.append(f'<text x="{x+bw/2:.1f}" y="{height-pad+14}" font-size="9" fill="#6b7280" text-anchor="middle">{labels[i]}</text>')
    parts.append(f'<text x="{pad}" y="18" font-size="11" fill="#374151">{suffix}</text>')
    parts.append("</svg>")
    return "".join(parts)


def main():
    m1, point = Path(sys.argv[1]), float(sys.argv[2])
    reports = [Path(p) for p in sys.argv[3:]]
    h, l, c, spread, vol, hours, years = load(m1, point)
    H = agg5(h, "max"); L = agg5(l, "min"); C = agg5(c); V = agg5(vol, "sum")
    S = agg5(spread)
    hr = hours[::5][:len(C)]
    yr = years[::5][:len(C)]
    atr_ = rolling_atr(H, L, C, 14)
    ok = (atr_ > 0) & np.isfinite(atr_)

    rows = []
    for hh in range(24):
        m = ok & (hr == hh)
        if m.sum() < 100:
            rows.append((hh, 0, 0, 0, 0))
            continue
        rows.append((hh, atr_[m].mean(), (S[m] / atr_[m]).mean(), V[m].mean(), m.sum()))

    atr_all = np.nanmean(atr_[ok])
    cost_all = np.nanmean(S[ok] / atr_[ok])
    vol_all = np.nanmean(V[ok])

    html = ["""<!doctype html><html lang="ru"><head><meta charset="utf-8"><title>Почасовой профиль</title>
<style>body{font-family:-apple-system,Segoe UI,Roboto,sans-serif;margin:0;padding:26px;color:#111827}
h1{font-size:21px;margin:0 0 4px}h2{font-size:15px;margin:26px 0 6px;color:#374151}
.sub{color:#6b7280;font-size:13px;margin-bottom:16px}
table{border-collapse:collapse;font-size:12.5px;margin-top:8px}
th,td{border-bottom:1px solid #eee;padding:4px 9px;text-align:right}
th:first-child,td:first-child{text-align:left}
.note{font-size:12px;color:#6b7280;max-width:860px;line-height:1.5;margin-top:6px}
.hl{background:#eff6ff}</style></head><body>
<h1>Почему американская сессия</h1>
<div class="sub">Время сервера. ATR — M5, спред/ATR — относительная стоимость круга.</div>"""]

    labels = [f"{hh:02d}" for hh in range(24)]
    html.append("<h2>Волатильность по часам: ATR M5</h2>")
    html.append(svg_bars(labels, [r[1] for r in rows], colour="#0ea5e9",
                         suffix=f"средний ATR {atr_all:.3f}"))
    html.append("<h2>Стоимость круга по часам: спред / ATR</h2>")
    html.append(svg_bars(labels, [r[2] for r in rows], colour="#f59e0b",
                         suffix=f"средняя стоимость {cost_all:.3f} ATR — меньше значит дешевле"))
    html.append("<h2>Поток тиков по часам</h2>")
    html.append(svg_bars(labels, [r[3] for r in rows], colour="#16a34a",
                         suffix=f"средний поток {vol_all:.0f}"))

    for rp in reports:
        tr = build_trades(parse_deals(rp))
        by = {hh: [0, 0.0] for hh in range(24)}
        for t in tr:
            by[t["t0"].hour][0] += 1
            by[t["t0"].hour][1] += t["profit"]
        html.append(f"<h2>Фактический результат по часам входа — {rp.stem}</h2>")
        html.append(svg_bars(labels, [by[hh][1] for hh in range(24)], colour="#2563eb",
                             suffix=f"сделок {len(tr)}, итог {sum(t['profit'] for t in tr):+.0f}"))

    html.append("<h2>Сводка по часам</h2><table><tr><th>час</th><th>ATR M5</th><th>спред/ATR</th>"
                "<th>тики</th></tr>")
    for hh, at, cs, vv, cnt in rows:
        cls = ' class="hl"' if 13 <= hh <= 19 else ""
        html.append(f'<tr{cls}><td>{hh:02d}:00</td><td>{at:.3f}</td><td>{cs:.3f}</td>'
                    f'<td>{vv:.0f}</td></tr>')
    html.append("</table>")
    html.append('<div class="note">Американская сессия подсвечена. Смысл фильтра — не «там прибыльно», '
                'а «там ход больше относительно издержки»: если это свойство держится во все годы, '
                'фильтр законный, а не подгонка.</div></body></html>')

    out = Path("backtest/audit/hourly_profile.html")
    out.write_text("\n".join(html), encoding="utf-8")

    print(f"ATR by hour: " + " ".join(f"{hh:02d}={r[1]:.3f}" for hh, r in enumerate(rows)))
    print(f"cost/ATR by hour: " + " ".join(f"{hh:02d}={r[2]:.2f}" for hh, r in enumerate(rows)))
    us = [r[2] for r in rows if 13 <= r[0] <= 19]
    rest = [r[2] for r in rows if not (13 <= r[0] <= 19)]
    print(f"US session mean cost/ATR={np.nanmean(us):.3f} vs rest={np.nanmean(rest):.3f}")
    us_a = [r[1] for r in rows if 13 <= r[0] <= 19]
    rest_a = [r[1] for r in rows if not (13 <= r[0] <= 19)]
    print(f"US session mean ATR={np.nanmean(us_a):.3f} vs rest={np.nanmean(rest_a):.3f}")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
