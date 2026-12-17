#!/usr/bin/env python3
"""How much of the available move does each trade actually keep?

Rebuilds every trade of a tester report from its deals table, joins it with M1
bars and measures, per trade:
    MFE  - maximum favourable excursion reached while the position was open
    MAE  - maximum adverse excursion
    capture = realised / MFE
    post - what the price did in the trade direction after the exit

Writes a self-contained HTML dashboard with SVG charts.

Usage: capture_audit.py <report.htm> <m1.csv> <point> <out.html> [title]
"""
from __future__ import annotations

import math
import re
import sys
from datetime import datetime
from pathlib import Path

# ---------------------------------------------------------------- deals ----

def parse_deals(path: Path):
    raw = path.read_bytes()
    text = raw.decode("utf-16", errors="ignore") if raw[:2] in (b"\xff\xfe", b"\xfe\xff") \
        else raw.decode("utf-8", errors="ignore")
    out = []
    for row in re.findall(r"<tr[^>]*>(.*?)</tr>", text, re.S):
        cells = [re.sub(r"\s+", " ", re.sub(r"<[^>]+>", "", c)).strip()
                 for c in re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)]
        if len(cells) != 13 or cells[4] not in ("in", "out", "inout"):
            continue
        try:
            out.append(dict(time=datetime.strptime(cells[0], "%Y.%m.%d %H:%M:%S"),
                            side=cells[3], entry=cells[4],
                            volume=float(cells[5].split("/")[0]),
                            price=float(cells[6].replace(" ", "")),
                            profit=float(cells[10].replace(" ", "")),
                            comment=cells[12]))
        except ValueError:
            continue
    return out


def build_trades(deals):
    """Match entries to exits, tolerating partial closes (several outs per entry)."""
    queues = {"buy": [], "sell": []}
    trades = []
    for d in deals:
        if d["entry"] == "in":
            queues[d["side"]].append(dict(t0=d["time"], entry=d["price"], lot=d["volume"],
                                          left=d["volume"], profit=0.0, notional=0.0,
                                          t1=d["time"], exit_price=d["price"]))
            continue
        if d["entry"] not in ("out", "inout"):
            continue
        side = "buy" if d["side"] == "sell" else "sell"     # the side being closed
        q = queues[side]
        if not q:
            continue
        tr = q[0]
        vol = min(d["volume"], tr["left"]) if tr["left"] > 0 else d["volume"]
        tr["profit"] += d["profit"]
        tr["notional"] += d["price"] * vol
        tr["left"] -= vol
        tr["t1"] = d["time"]
        if tr["left"] <= 1e-9:
            tr["exit_price"] = tr["notional"] / max(1e-9, tr["lot"] - tr["left"])
            q.pop(0)
            trades.append(dict(t0=tr["t0"], t1=tr["t1"], dir=1 if side == "buy" else -1,
                               entry=tr["entry"], exit=tr["exit_price"], lot=tr["lot"],
                               profit=tr["profit"], comment=""))
    return trades


# ----------------------------------------------------------------- bars ----

def load_m1(path: Path, point: float):
    raw = path.read_text().splitlines()
    times, high, low, close = [], [], [], []
    for line in raw[1:]:
        p = line.split(";")
        if len(p) < 6:
            continue
        times.append(datetime.strptime(p[0], "%Y.%m.%d %H:%M"))
        high.append(float(p[2]))
        low.append(float(p[3]))
        close.append(float(p[4]))
    return times, high, low, close


def idx_of(times, t):
    lo, hi = 0, len(times) - 1
    while lo < hi:
        mid = (lo + hi) // 2
        if times[mid] < t:
            lo = mid + 1
        else:
            hi = mid
    return lo


# ---------------------------------------------------------------- charts ---

def svg_line(series, width=760, height=260, pad=44, colours=None, labels=None):
    colours = colours or ["#2563eb", "#dc2626", "#16a34a"]
    all_y = [y for s in series for y in s]
    ymin, ymax = min(all_y), max(all_y)
    if ymax == ymin:
        ymax = ymin + 1
    n = max(len(s) for s in series)
    def x(i): return pad + (width - 2 * pad) * i / max(1, n - 1)
    def y(v): return height - pad - (height - 2 * pad) * (v - ymin) / (ymax - ymin)
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect x="0" y="0" width="{width}" height="{height}" fill="#fbfbfd"/>')
    for k in range(5):
        v = ymin + (ymax - ymin) * k / 4
        parts.append(f'<line x1="{pad}" y1="{y(v):.1f}" x2="{width-pad}" y2="{y(v):.1f}" stroke="#e5e7eb"/>')
        parts.append(f'<text x="{pad-6}" y="{y(v)+4:.1f}" font-size="10" fill="#6b7280" text-anchor="end">{v:,.0f}</text>')
    for si, s in enumerate(series):
        pts = " ".join(f"{x(i):.1f},{y(v):.1f}" for i, v in enumerate(s))
        parts.append(f'<polyline points="{pts}" fill="none" stroke="{colours[si % len(colours)]}" stroke-width="2"/>')
    if labels:
        for si, lab in enumerate(labels):
            parts.append(f'<text x="{pad + si*210}" y="18" font-size="12" fill="{colours[si % len(colours)]}">{lab}</text>')
    parts.append("</svg>")
    return "".join(parts)


def svg_scatter(xs, ys, width=760, height=300, pad=46, xlabel="", ylabel=""):
    xmin, xmax = min(xs), max(xs)
    ymin, ymax = min(ys), max(ys)
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect width="{width}" height="{height}" fill="#fbfbfd"/>')
    for k in range(5):
        gx = pad + (width - 2 * pad) * k / 4
        gy = height - pad - (height - 2 * pad) * k / 4
        parts.append(f'<line x1="{gx:.1f}" y1="{pad}" x2="{gx:.1f}" y2="{height-pad}" stroke="#eef0f4"/>')
        parts.append(f'<line x1="{pad}" y1="{gy:.1f}" x2="{width-pad}" y2="{gy:.1f}" stroke="#eef0f4"/>')
        parts.append(f'<text x="{gx:.1f}" y="{height-pad+14}" font-size="10" fill="#6b7280" text-anchor="middle">{xmin+(xmax-xmin)*k/4:,.0f}</text>')
        parts.append(f'<text x="{pad-6}" y="{gy+3:.1f}" font-size="10" fill="#6b7280" text-anchor="end">{ymin+(ymax-ymin)*k/4:,.0f}</text>')
    for xv, yv in zip(xs, ys):
        px = pad + (width - 2 * pad) * (xv - xmin) / max(1e-9, xmax - xmin)
        py = height - pad - (height - 2 * pad) * (yv - ymin) / max(1e-9, ymax - ymin)
        parts.append(f'<circle cx="{px:.1f}" cy="{py:.1f}" r="2.2" fill="#2563eb" fill-opacity="0.35"/>')
    parts.append(f'<line x1="{pad}" y1="{height-pad}" x2="{width-pad}" y2="{pad}" stroke="#9ca3af" stroke-dasharray="4 4"/>')
    parts.append(f'<text x="{width/2}" y="{height-8}" font-size="11" fill="#374151" text-anchor="middle">{xlabel}</text>')
    parts.append(f'<text x="12" y="{pad-8}" font-size="11" fill="#374151">{ylabel}</text>')
    parts.append("</svg>")
    return "".join(parts)


def svg_bars(buckets, counts, width=760, height=240, pad=40, colour="#2563eb"):
    mx = max(counts) or 1
    bw = (width - 2 * pad) / len(counts)
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect width="{width}" height="{height}" fill="#fbfbfd"/>')
    for i, (lab, c) in enumerate(zip(buckets, counts)):
        h = (height - 2 * pad) * c / mx
        parts.append(f'<rect x="{pad+i*bw+2:.1f}" y="{height-pad-h:.1f}" width="{bw-4:.1f}" height="{h:.1f}" fill="{colour}" fill-opacity="0.8"/>')
        parts.append(f'<text x="{pad+i*bw+bw/2:.1f}" y="{height-pad+14}" font-size="9" fill="#6b7280" text-anchor="middle">{lab}</text>')
        parts.append(f'<text x="{pad+i*bw+bw/2:.1f}" y="{height-pad-h-4:.1f}" font-size="9" fill="#374151" text-anchor="middle">{c}</text>')
    parts.append("</svg>")
    return "".join(parts)


# ------------------------------------------------------------------ main ---

def main():
    report, m1path, point, out = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
    title = sys.argv[5] if len(sys.argv) > 5 else Path(report).stem

    trades = build_trades(parse_deals(Path(report)))
    times, high, low, close = load_m1(Path(m1path), point)

    rows = []
    for t in trades:
        i0 = idx_of(times, t["t0"])
        i1 = idx_of(times, t["t1"])
        if i1 <= i0 or i1 >= len(close):
            continue
        hh = max(high[i0:i1 + 1])
        ll = min(low[i0:i1 + 1])
        if t["dir"] > 0:
            mfe = hh - t["entry"]
            mae = t["entry"] - ll
        else:
            mfe = t["entry"] - ll
            mae = hh - t["entry"]
        realised = t["dir"] * (t["exit"] - t["entry"])
        mfe_i = (int(max(range(i0, i1 + 1), key=lambda k: high[k])) if t["dir"] > 0
                 else int(min(range(i0, i1 + 1), key=lambda k: low[k])))
        t["mfe"] = mfe
        t["mae"] = mae
        t["realised"] = realised
        t["bars"] = i1 - i0
        t["mfe_bar"] = mfe_i - i0
        post = []
        for k in (5, 15, 30, 60, 120):
            j = i1 + k
            post.append(t["dir"] * (close[j] - t["exit"]) if j < len(close) else None)
        t["post"] = post
        rows.append(t)

    CONTRACT = 100.0
    n = len(rows)
    sum_real = sum(r["profit"] for r in rows)
    sum_mfe = sum(r["mfe"] * r["lot"] * CONTRACT for r in rows)
    sum_mae = sum(r["mae"] * r["lot"] * CONTRACT for r in rows)
    for r in rows:
        r["mfe_money"] = r["mfe"] * r["lot"] * CONTRACT
        r["mae_money"] = r["mae"] * r["lot"] * CONTRACT
    winners = [r for r in rows if r["realised"] > 0]
    losers = [r for r in rows if r["realised"] <= 0]
    win_capture = sum(r["profit"] / r["mfe_money"] for r in winners if r["mfe_money"] > 100) / max(1, len([r for r in winners if r["mfe_money"] > 100]))
    loss_giveback = sum(r["mae"] for r in losers)

    # equity curves
    eq_real, eq_mfe, eq_half = [], [], []
    a = b = c = 0.0
    for r in rows:
        a += r["profit"]
        b += r["mfe_money"]
        c += 0.5 * r["mfe_money"]
        eq_real.append(a)
        eq_mfe.append(b)
        eq_half.append(c)

    bucket_labels = ["<0", "0-25%", "25-50%", "50-75%", "75-100%", ">100%"]
    counts = [0] * 6
    for r in rows:
        cap = r["profit"] / r["mfe_money"] if r["mfe_money"] > 1.0 else 0
        i = 0 if cap < 0 else (1 if cap < 0.25 else (2 if cap < 0.5 else (3 if cap < 0.75 else (4 if cap <= 1.0 else 5))))
        counts[i] += 1

    post_avg = []
    for k in range(5):
        vals = [r["post"][k] for r in rows if r["post"][k] is not None]
        post_avg.append(sum(vals) / len(vals) if vals else 0.0)

    # counterfactual: what if the position had simply been held longer
    hold_rows = []
    for k in (5, 15, 30, 60, 120):
        tot = 0.0
        for r in rows:
            j = idx_of(times, r["t1"]) + k
            if j < len(close):
                tot += r["dir"] * (close[j] - r["entry"]) * r["lot"] * 100.0
        hold_rows.append((k, tot))

    mfe_bar_avg = sum(r["mfe_bar"] for r in rows) / max(1, n)
    hold_avg = sum(r["bars"] for r in rows) / max(1, n)

    html = [f"""<!doctype html><html lang="ru"><head><meta charset="utf-8">
<title>{title}</title><style>
body{{font-family:-apple-system,Segoe UI,Roboto,sans-serif;margin:0;padding:28px;background:#fff;color:#111827}}
h1{{font-size:22px;margin:0 0 4px}} h2{{font-size:15px;margin:28px 0 8px;color:#374151}}
.sub{{color:#6b7280;font-size:13px;margin-bottom:18px}}
.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:12px;margin:18px 0}}
.card{{border:1px solid #e5e7eb;border-radius:10px;padding:12px 14px}}
.k{{font-size:12px;color:#6b7280}} .v{{font-size:19px;font-weight:600;margin-top:2px}}
table{{border-collapse:collapse;font-size:13px;width:100%;max-width:900px}}
th,td{{border-bottom:1px solid #eee;padding:6px 8px;text-align:right}} th:first-child,td:first-child{{text-align:left}}
.note{{font-size:12px;color:#6b7280;max-width:820px;line-height:1.5}}
</style></head><body>
<h1>Сколько профита не добираем — {title}</h1>
<div class="sub">Сделок: {n}. Прибыль считается по фактическим выходам, MFE — лучшая цена за время удержания.</div>
"""]

    html.append('<div class="grid">')
    for k, v in (("Фактический результат", f"{sum_real:+,.0f}"),
                 ("MFE всех сделок (потолок)", f"{sum_mfe:+,.0f}"),
                 ("Недобрано (MFE − факт)", f"{sum_mfe - sum_real:+,.0f}"),
                 ("Доля удержанного", f"{sum_real / sum_mfe * 100:.1f}%" if sum_mfe else "—"),
                 ("Захват у прибыльных", f"{win_capture * 100:.1f}%"),
                 ("Средний MFE, $", f"{sum_mfe / n:,.0f}"),
                 ("Средняя просадка MAE, $", f"{sum_mae / n:,.0f}"),
                 ("Держим, баров M5", f"{hold_avg:.1f}"),
                 ("Пик MFE на баре", f"{mfe_bar_avg:.1f}")):
        html.append(f'<div class="card"><div class="k">{k}</div><div class="v">{v}</div></div>')
    html.append("</div>")

    html.append("<h2>Кривая: факт против потолка MFE</h2>")
    html.append(svg_line([eq_real, eq_mfe, eq_half], labels=["факт", "выход ровно на MFE", "выход на 50% MFE"]))
    html.append('<div class="note">Верхняя линия — недостижимый потолок: выход ровно в лучшей точке каждой сделки. Средняя — реалистичный ориентир для симметричного улучшения выходов.</div>')

    html.append("<h2>Сколько от доступного движения забирает сделка</h2>")
    html.append(svg_bars(bucket_labels, counts, colour="#0ea5e9"))
    html.append(f'<div class="note">Доля = факт / MFE. У {counts[0]} сделок цена вообще не пошла в сторону входа; {counts[4] + counts[5]} забрали почти всё доступное.</div>')

    html.append("<h2>Связь доступного и полученного (пункты цены)</h2>")
    xs = [r["mfe_money"] for r in rows]
    ys = [r["profit"] for r in rows]
    html.append(svg_scatter(xs, ys, xlabel="MFE, доступный ход", ylabel="фактический результат"))
    html.append('<div class="note">Точки ниже диагонали — недобор. Облако, вытянутое вдоль нуля, означает, что размер доступного хода почти не влияет на результат: выходы режут движение независимо от того, большое оно было или нет.</div>')

    html.append("<h2>Что цена делает после выхода (в сторону сделки)</h2>")
    labels5 = ["+5 мин", "+15 мин", "+30 мин", "+1 ч", "+2 ч"]
    html.append(svg_bars(labels5, [int(round(v)) for v in post_avg], colour="#22c55e"))
    html.append('<div class="note">Средний ход в сторону сделки после закрытия, в пунктах цены. Положительные столбцы — выход был преждевременным, отрицательные — правильным. ' +
                " ".join(f"{lab}: {v:+.2f}" for lab, v in zip(labels5, post_avg)) + "</div>")

    html.append("<h2>Если бы держали дольше (без учёта стопов)</h2><table>"
                "<tr><th>Дополнительное удержание</th><th>Итог, $</th><th>Разница к факту, $</th></tr>")
    for k, tot in hold_rows:
        html.append(f'<tr><td>+{k} мин</td><td>{tot:+,.0f}</td><td>{tot - sum_real:+,.0f}</td></tr>')
    html.append("</table>")
    html.append('<div class="note">Оценка сверху: та же точка входа, но выход позже по времени и без стопов. '
                'Показывает, сколько стоила дисциплина выходов, а не сколько можно было бы получить в реальности.</div>')

    html.append("<h2>Самые крупные недоборы</h2><table><tr><th>Вход</th><th>Направление</th><th>Факт</th><th>MFE</th><th>Доля</th><th>Баров</th></tr>")
    big = sorted([r for r in rows if r["mfe_money"] > 0], key=lambda r: -(r["mfe_money"] - r["profit"]))[:12]
    for r in big:
        html.append(f'<tr><td>{r["t0"]:%Y-%m-%d %H:%M}</td><td>{"лонг" if r["dir"] > 0 else "шорт"}</td>'
                    f'<td>{r["profit"]:+.0f}</td><td>{r["mfe_money"]:.0f}</td>'
                    f'<td>{r["profit"] / r["mfe_money"] * 100:.0f}%</td><td>{r["bars"]}</td></tr>')
    html.append("</table>")
    html.append("</body></html>")

    Path(out).write_text("\n".join(html), encoding="utf-8")
    print("hold:", ", ".join(f"+{k}m={t:+,.0f}" for k, t in hold_rows))
    print(f"trades={n} realised={sum_real:+.0f} mfe_money={sum_mfe:+.0f} "
          f"left={sum_mfe - sum_real:+.0f} capture={sum_real / sum_mfe * 100:.1f}% "
          f"win_capture={win_capture * 100:.1f}% post={['%+.2f' % v for v in post_avg]} -> {out}")


if __name__ == "__main__":
    main()
