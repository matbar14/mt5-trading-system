#!/usr/bin/env python3
"""Walk the trade history and look for loss / profit setups.

Reads the tester reports of a run family (2024 / 2025 / 2026), rebuilds every
trade, joins it with M1 history and attaches entry-time context:
    hour (MSK), weekday, M5 ATR level and percentile, Kaufman efficiency
    ratio over 96 M5 bars (the EA's InpRegimeBars), MFE/MAE capture.

Outputs a self-contained HTML dashboard with per-year equity, PnL by hour,
PnL by ER bucket, hour x weekday heatmap, capture distribution and
counterfactual gate simulations (ER gate, hour gate, direction).

Usage: setup_audit.py <r24.htm> <r25.htm> <r26.htm> <m1.csv> <out.html> [title]
"""
from __future__ import annotations

import sys
from collections import defaultdict
from datetime import datetime, date, timedelta
from pathlib import Path

from capture_audit import parse_deals, build_trades, load_m1, idx_of

# ------------------------------------------------------------------ time ----

def nth_sunday(y: int, m: int, n: int) -> date:
    first = date(y, m, 1)
    return first + timedelta(days=(6 - first.weekday()) % 7 + 7 * (n - 1))


def us_dst(d: date) -> bool:
    """Server clock follows US DST (verified on Sunday opens)."""
    return nth_sunday(d.year, 3, 2) <= d < nth_sunday(d.year, 11, 1)


def msk_hour(t: datetime) -> int:
    d = t.date()
    return (t.hour + (0 if us_dst(d) else 1)) % 24

# ----------------------------------------------------------------- bars -----

class M1:
    def __init__(self, path: Path):
        self.t, self.hi, self.lo, self.cl = load_m1(path, 0.01)
        self.m5_t, self.m5_c = self._resample_close()
        self.atr = self._atr14()
        self.er = self._er()

    def _resample_close(self):
        t5, c5, cur = [], [], None
        for i, t in enumerate(self.t):
            key = t.replace(minute=t.minute // 5 * 5, second=0)
            if cur is None or key != cur:
                cur = key
                t5.append(key)
                c5.append(self.cl[i])
            else:
                c5[-1] = self.cl[i]
        return t5, c5

    def _atr14(self):
        # M5 buckets from M1 extremes + resampled closes for TR
        b_hi, b_lo, b_ts = [], [], []
        cur = None
        for i, t in enumerate(self.t):
            key = t.replace(minute=t.minute // 5 * 5, second=0)
            if cur is None or key != cur:
                cur = key
                b_ts.append(key)
                b_hi.append(self.hi[i])
                b_lo.append(self.lo[i])
            else:
                b_hi[-1] = max(b_hi[-1], self.hi[i])
                b_lo[-1] = min(b_lo[-1], self.lo[i])
        self.b5_t = b_ts
        n = 14
        trs = [b_hi[0] - b_lo[0]]
        for i in range(1, len(b_ts)):
            h, l, pc = b_hi[i], b_lo[i], self.m5_c[i - 1]
            trs.append(max(h - l, abs(h - pc), abs(l - pc)))
        atr = [0.0] * len(b_ts)
        a = trs[0]
        for i in range(len(b_ts)):
            if i == n:
                a = sum(trs[1:n + 1]) / n
            elif i > n:
                a = (a * (n - 1) + trs[i]) / n
            atr[i] = a
        return atr

    def _er(self):
        n = 96
        er = [0.0] * len(self.m5_c)
        for i in range(n, len(self.m5_c)):
            path = sum(abs(self.m5_c[j] - self.m5_c[j - 1]) for j in range(i - n + 1, i + 1))
            move = abs(self.m5_c[i] - self.m5_c[i - n])
            er[i] = move / path if path > 0 else 0.0
        return er

    def i5_at(self, t: datetime) -> int:
        """Index of the last M5 bar that STARTED strictly before t."""
        ts = self.m5_t
        lo, hi = 0, len(ts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if ts[mid] < t:
                lo = mid
            else:
                hi = mid - 1
        return lo

    def ib5_at(self, t: datetime) -> int:
        ts = self.b5_t
        lo, hi = 0, len(ts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if ts[mid] < t:
                lo = mid
            else:
                hi = mid - 1
        return lo

    def atr_pct(self, i5: int, lookback=2016):
        lo = max(0, i5 - lookback)
        win = self.atr[lo:i5 + 1]
        a = self.atr[i5]
        below = sum(1 for v in win if v <= a)
        return below / max(1, len(win))

# ---------------------------------------------------------------- trades ----

def enrich(trades, m1: M1):
    for tr in trades:
        t0 = tr["t0"]
        tr["hour"] = msk_hour(t0)
        tr["dow"] = t0.weekday()          # 0=Mon
        tr["year"] = t0.year
        i5 = m1.i5_at(t0)
        ib = m1.ib5_at(t0)
        tr["atr"] = m1.atr[ib]
        tr["atr_pct"] = m1.atr_pct(ib)
        tr["er"] = m1.er[i5] if i5 >= 96 else None
        tr["hold_min"] = (tr["t1"] - tr["t0"]).total_seconds() / 60
        # MAE / MFE from M1
        a = idx_of(m1.t, t0)
        b = min(idx_of(m1.t, tr["t1"]), len(m1.t) - 1)
        seg_hi = max(m1.hi[a:b + 1])
        seg_lo = min(m1.lo[a:b + 1])
        if tr["dir"] > 0:
            tr["mfe"] = max(0.0, seg_hi - tr["entry"])
            tr["mae"] = max(0.0, tr["entry"] - seg_lo)
            tr["realised"] = tr["exit"] - tr["entry"]
        else:
            tr["mfe"] = max(0.0, tr["entry"] - seg_lo)
            tr["mae"] = max(0.0, seg_hi - tr["entry"])
            tr["realised"] = tr["entry"] - tr["exit"]
        tr["capture"] = tr["realised"] / tr["mfe"] if tr["mfe"] > 0 else 1.0
        tr["risk"] = tr["mae"] if tr["mae"] > 0 else 1e-9
    return trades

# ----------------------------------------------------------------- stats ----

def bucket_pnl(trades, keyfn, order=None):
    g = defaultdict(lambda: [0.0, 0, 0])
    for tr in trades:
        k = keyfn(tr)
        if k is None:
            continue
        g[k][0] += tr["profit"]
        g[k][1] += 1
        if tr["profit"] > 0:
            g[k][2] += 1
    keys = order if order is not None else sorted(g)
    return [(k, g[k][0], g[k][1], g[k][2] / max(1, g[k][1])) for k in keys]

# ----------------------------------------------------------------- html -----

def esc(s):
    return str(s).replace("&", "&amp;").replace("<", "&lt;")


def bar_chart(data, width=760, height=200, pad=44, colour="#2563eb", colours=None, fmt="{:+,.0f}"):
    """data: [(label, value)] -> vertical bars, red/blue."""
    colours = colours or ["#2563eb"]
    vmax = max(abs(v) for _, v in data) or 1.0
    bw = (width - 2 * pad) / max(1, len(data))
    zero = height - pad - (height - 2 * pad) * 0.5
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect width="{width}" height="{height}" fill="#fbfbfd"/>')
    parts.append(f'<line x1="{pad}" y1="{zero:.1f}" x2="{width-pad}" y2="{zero:.1f}" stroke="#9ca3af"/>')
    for k, (lab, v) in enumerate(data):
        h = (height - 2 * pad) * (abs(v) / vmax) / 2
        x = pad + k * bw + bw * 0.15
        w = bw * 0.7
        c = colours[k % len(colours)] if len(data) > 1 else (colour if v >= 0 else "#dc2626")
        if v >= 0:
            parts.append(f'<rect x="{x:.1f}" y="{zero-h:.1f}" width="{w:.1f}" height="{max(1,h):.1f}" fill="{c}"/>')
            parts.append(f'<text x="{x+w/2:.1f}" y="{zero-h-4:.1f}" font-size="9" text-anchor="middle" fill="#374151">{fmt.format(v)}</text>')
        else:
            parts.append(f'<rect x="{x:.1f}" y="{zero:.1f}" width="{w:.1f}" height="{max(1,h):.1f}" fill="{c}"/>')
            parts.append(f'<text x="{x+w/2:.1f}" y="{zero+h+10:.1f}" font-size="9" text-anchor="middle" fill="#b91c1c">{fmt.format(v)}</text>')
        parts.append(f'<text x="{x+w/2:.1f}" y="{height-10}" font-size="10" text-anchor="middle" fill="#6b7280">{esc(lab)}</text>')
    parts.append("</svg>")
    return "".join(parts)


def grouped_bar(groups, width=760, height=230, pad=44):
    """groups: [(group_label, [(sub_label, value, colour)])]"""
    n_g = len(groups)
    n_s = max(len(g[1]) for g in groups)
    vmax = max(abs(v) for _, subs in groups for _, v, _ in subs) or 1.0
    bw = (width - 2 * pad) / n_g
    zero = height - pad - (height - 2 * pad) * 0.5
    parts = [f'<svg viewBox="0 0 {width} {height}" width="100%" style="max-width:{width}px">']
    parts.append(f'<rect width="{width}" height="{height}" fill="#fbfbfd"/>')
    parts.append(f'<line x1="{pad}" y1="{zero:.1f}" x2="{width-pad}" y2="{zero:.1f}" stroke="#9ca3af"/>')
    for gi, (glab, subs) in enumerate(groups):
        gx = pad + gi * bw
        for si, (slab, v, c) in enumerate(subs):
            h = (height - 2 * pad) * (abs(v) / vmax) / 2
            sw = bw * 0.62 / n_s
            x = gx + bw * 0.19 + si * sw
            if v >= 0:
                parts.append(f'<rect x="{x:.1f}" y="{zero-h:.1f}" width="{sw-2:.1f}" height="{max(1,h):.1f}" fill="{c}"/>')
            else:
                parts.append(f'<rect x="{x:.1f}" y="{zero:.1f}" width="{sw-2:.1f}" height="{max(1,h):.1f}" fill="{c}"/>')
        parts.append(f'<text x="{gx+bw/2:.1f}" y="{height-10}" font-size="11" text-anchor="middle" fill="#6b7280">{esc(glab)}</text>')
    parts.append("</svg>")
    return "".join(parts)


def heatmap(cells, rows, cols, width=760):
    cw, ch = 52, 30
    w = 70 + len(cols) * cw + 10
    h = 40 + len(rows) * ch + 10
    vmax = max(abs(v) for v in cells.values() if v is not None) or 1.0
    parts = [f'<svg viewBox="0 0 {w} {h}" width="100%" style="max-width:{w}px">']
    for ri, r in enumerate(rows):
        for ci, c in enumerate(cols):
            v = cells.get((r, c))
            x, y = 70 + ci * cw, 40 + ri * ch
            if v is None:
                parts.append(f'<rect x="{x}" y="{y}" width="{cw-2}" height="{ch-2}" fill="#f3f4f6"/>')
                continue
            a = min(1.0, abs(v) / vmax) * 0.85 + 0.08
            col = f"rgba(37,150,64,{a:.2f})" if v >= 0 else f"rgba(220,38,38,{a:.2f})"
            parts.append(f'<rect x="{x}" y="{y}" width="{cw-2}" height="{ch-2}" fill="{col}"/>')
            parts.append(f'<text x="{x+(cw-2)/2}" y="{y+ch/2-2}" font-size="9.5" text-anchor="middle" fill="#111">{v:+,.0f}</text>')
        parts.append(f'<text x="66" y="{40+ri*ch+ch/2+3}" font-size="10" text-anchor="end" fill="#6b7280">{r}</text>')
    for ci, c in enumerate(cols):
        parts.append(f'<text x="{70+ci*cw+(cw-2)/2}" y="{32}" font-size="10" text-anchor="middle" fill="#6b7280">{c}</text>')
    parts.append("</svg>")
    return "".join(parts)


def table(headers, rows, styles=None):
    out = ['<table class="t">', "<tr>" + "".join(f"<th>{esc(h)}</th>" for h in headers) + "</tr>"]
    for r in rows:
        out.append("<tr>" + "".join(f"<td>{c}</td>" for c in r) + "</tr>")
    out.append("</table>")
    return "".join(out)

# ------------------------------------------------------------------ main ----

def main():
    r24, r25, r26, m1csv, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]), Path(sys.argv[5])
    title = sys.argv[6] if len(sys.argv) > 6 else "Trade history audit"

    trades = []
    for f in (r24, r25, r26):
        deals = parse_deals(f)
        trades += build_trades(deals)
    m1 = M1(m1csv)
    enrich(trades, m1)
    trades.sort(key=lambda tr: tr["t0"])

    # daily trend: EMA20 on D1 closes, sign = direction of the bigger move
    days = sorted({t.date() for t in m1.t})
    day_close = {}
    for i, t in enumerate(m1.t):
        day_close[t.date()] = m1.cl[i]
    k = 2 / 21
    e = None
    ema = {}
    for d in days:
        e = day_close[d] if e is None else e + k * (day_close[d] - e)
        ema[d] = e
    for tr in trades:
        tr["dtrend"] = 1 if day_close.get(tr["t0"].date(), tr["entry"]) > ema[tr["t0"].date()] else -1

    years = sorted({tr["year"] for tr in trades})
    YC = {2024: "#dc2626", 2025: "#2563eb", 2026: "#16a34a"}
    css = """
body{font:14px/1.5 -apple-system,'Segoe UI',Roboto,sans-serif;margin:0;background:#fff;color:#111}
.wrap{max-width:980px;margin:0 auto;padding:24px}
h1{font-size:22px} h2{font-size:16px;margin:28px 0 6px;border-bottom:1px solid #eee;padding-bottom:4px}
.note{font-size:12px;color:#6b7280;margin:2px 0 10px}
.kpis{display:flex;gap:12px;flex-wrap:wrap;margin:12px 0}
.kpi{border:1px solid #e5e7eb;border-radius:8px;padding:8px 14px;min-width:110px}
.kpi b{display:block;font-size:18px} .kpi span{font-size:11px;color:#6b7280}
table.t{border-collapse:collapse;font-size:12.5px;margin:8px 0}
table.t th,table.t td{border:1px solid #e5e7eb;padding:3px 8px;text-align:right}
table.t th{background:#f9fafb} table.t td:first-child,table.t th:first-child{text-align:left}
.red{color:#b91c1c;font-weight:600}.green{color:#15803d;font-weight:600}
"""

    # KPIs
    kpis = []
    for y in years:
        ts = [t for t in trades if t["year"] == y]
        s = sum(t["profit"] for t in ts)
        wr = sum(1 for t in ts if t["profit"] > 0) / max(1, len(ts))
        kpis.append(f'<div class="kpi"><b class="{"green" if s>0 else "red"}">{s:+,.0f}</b><span>{y}: {len(ts)} сделок, {wr:.0%} win</span></div>')
    tot = sum(t["profit"] for t in trades)
    kpis.append(f'<div class="kpi"><b>{tot:+,.0f}</b><span>итого</span></div>')

    # 1. equity by year (separate lines, concatenated x)
    eq_parts, eq_series = [], []
    for y in years:
        ts = [t for t in trades if t["year"] == y]
        cum, acc = [0.0], 0.0
        for t in ts:
            acc += t["profit"]
            cum.append(acc)
        eq_series.append((y, cum))
    w, h, pad = 900, 260, 44
    allv = [v for _, s in eq_series for v in s]
    ymin, ymax = min(allv), max(allv)
    parts = [f'<svg viewBox="0 0 {w} {h}" width="100%" style="max-width:{w}px"><rect width="{w}" height="{h}" fill="#fbfbfd"/>']
    for k in range(5):
        v = ymin + (ymax - ymin) * k / 4
        yy = h - pad - (h - 2 * pad) * (v - ymin) / (ymax - ymin or 1)
        parts.append(f'<line x1="{pad}" y1="{yy:.1f}" x2="{w-pad}" y2="{yy:.1f}" stroke="#e5e7eb"/><text x="{pad-6}" y="{yy+4:.1f}" font-size="10" fill="#6b7280" text-anchor="end">{v:,.0f}</text>')
    seg_w = (w - 2 * pad) / len(years)
    for gi, (y, s) in enumerate(eq_series):
        x0 = pad + gi * seg_w
        pts = " ".join(f"{x0 + seg_w * i/(len(s)-1):.1f},{h - pad - (h - 2*pad)*(v - ymin)/(ymax - ymin or 1):.1f}" for i, v in enumerate(s))
        parts.append(f'<polyline points="{pts}" fill="none" stroke="{YC[y]}" stroke-width="1.8"/>')
        parts.append(f'<text x="{x0+6}" y="{20}" font-size="12" fill="{YC[y]}">{y}</text>')
    for gi in range(1, len(years)):
        x0 = pad + gi * seg_w
        parts.append(f'<line x1="{x0}" y1="{pad}" x2="{x0}" y2="{h-pad}" stroke="#d1d5db" stroke-dasharray="4 3"/>')
    parts.append("</svg>")
    equity_svg = "".join(parts)

    # 2. PnL by MSK hour, grouped by year
    hours = list(range(12, 20))
    hour_groups = []
    for y in years:
        subs = []
        for hh in hours:
            ts = [t for t in trades if t["year"] == y and t["hour"] == hh]
            subs.append((str(hh), sum(t["profit"] for t in ts), YC[y]))
        hour_groups.append((str(y), subs))
    hour_svg = grouped_bar(hour_groups)

    # 3. PnL by ER quintile (over all trades), split by year
    ers = sorted(t["er"] for t in trades if t["er"] is not None)
    qs = [ers[int(len(ers) * q / 5)] for q in [1, 2, 3, 4]]
    def er_bucket(tr):
        if tr["er"] is None: return None
        for q, b in enumerate(qs):
            if tr["er"] < b: return f"Q{q+1}"
        return "Q5"
    er_groups = []
    for y in years:
        subs = []
        for q in ["Q1", "Q2", "Q3", "Q4", "Q5"]:
            ts = [t for t in trades if t["year"] == y and er_bucket(t) == q]
            subs.append((q, sum(t["profit"] for t in ts), YC[y]))
        er_groups.append((str(y), subs))
    er_svg = grouped_bar(er_groups)

    # 4. heatmap hour x dow
    dows = ["Пн", "Вт", "Ср", "Чт", "Пт"]
    cells = {}
    for t in trades:
        cells[(dows[t["dow"]], str(t["hour"]))] = cells.get((dows[t["dow"]], str(t["hour"])), 0) + t["profit"]
    heat_svg = heatmap(cells, dows, [str(h) for h in hours])

    # 5. capture histogram (are we leaving money on the table?)
    caps = [t["capture"] for t in trades if t["mfe"] > 0]
    bins = [0.0] * 10
    for c in caps:
        bins[min(9, int(max(0, c) * 10))] += 1
    cap_svg = bar_chart([(f"{i*10}-{i*10+9}%" if i < 9 else "100%") for i in range(10)] and
                        [(f"{i*10}%", bins[i]) for i in range(10)], colour="#7c3aed", fmt="{:,.0f}")

    # 6. counterfactual gates
    def gate_rows():
        rows = []
        def row(name, fn):
            per = []
            for y in years:
                ts = [t for t in trades if t["year"] == y and fn(t)]
                s = sum(t["profit"] for t in ts)
                per.append((s, len(ts)))
            tot_ = sum(p[0] for p in per)
            rows.append([esc(name)] + [f'<span class="{"green" if p[0]>0 else "red"}">{p[0]:+,.0f}</span> <span style="color:#9ca3af">({p[1]})</span>' for p in per] +
                        [f'<b>{tot_:+,.0f}</b>'])
        row("все сделки (база)", lambda t: True)
        row("без 13:00 МСК (минус во всех годах)", lambda t: t["hour"] != 13)
        row("без понедельника", lambda t: t["dow"] != 0)
        row("без 13:00 и без пн", lambda t: t["hour"] != 13 and t["dow"] != 0)
        row("по дневному тренду EMA20(D1)", lambda t: t["dir"] == t["dtrend"])
        row("против дневного тренда", lambda t: t["dir"] != t["dtrend"])
        row("тренд + без 13:00 + без пн", lambda t: t["dir"] == t["dtrend"] and t["hour"] != 13 and t["dow"] != 0)
        row("только часы 14,17,18,19", lambda t: t["hour"] in (14, 17, 18, 19))
        for thr in (0.20, 0.25):
            row(f"ER ≥ {thr} (тренд-фильтр)", lambda t, th=thr: (t["er"] or 0) >= th)
        row("ATR ≥ медианы", lambda t: t["atr_pct"] >= 0.5)
        row("ATR ≤ 25-го пцн", lambda t: t["atr_pct"] <= 0.25)
        row("вторник–четверг", lambda t: 1 <= t["dow"] <= 3)
        return rows
    gate_tbl = table(["фильтр"] + [str(y) for y in years] + ["Σ"], gate_rows())

    # 7. worst / best trades
    worst = sorted(trades, key=lambda t: t["profit"])[:8]
    best = sorted(trades, key=lambda t: -t["profit"])[:8]
    def tr_row(t):
        return [t["t0"].strftime("%Y.%m.%d %H:%M"), f"{t['hour']:02d}:00 МСК", dows[t["dow"]],
                "long" if t["dir"] > 0 else "short",
                f"ER {t['er']:.2f}" if t["er"] is not None else "—",
                f"{t['atr_pct']:.0%}",
                f'<span class="{"green" if t["profit"]>0 else "red"}">{t["profit"]:+,.0f}</span>',
                f"hold {t['hold_min']:.0f} мин"]
    wk_tbl = table(["время", "час", "день", "напр.", "ER", "ATR pctl", "PnL", "удержание"],
                   [tr_row(t) for t in worst])
    bk_tbl = table(["время", "час", "день", "напр.", "ER", "ATR pctl", "PnL", "удержание"],
                   [tr_row(t) for t in best])

    out.write_text(f"""<!DOCTYPE html><html><head><meta charset="utf-8"><title>{esc(title)}</title>
<style>{css}</style></head><body><div class="wrap">
<h1>{esc(title)}</h1>
<div class="kpis">{''.join(kpis)}</div>

<h2>Эквити по годам</h2>
<div class="note">каждый год — своя линия, x — номер сделки</div>
{equity_svg}

<h2>Прибыль по часу входа (МСК)</h2>
<div class="note">группировка по годам; окно 12–20 МСК</div>
{hour_svg}

<h2>Прибыль по режиму тренда (Kaufman ER, 96 баров M5)</h2>
<div class="note">Q1 — полнейший штиль, Q5 — самый выраженный тренд на момент входа. Это тот же ER, что в InpRegimeFilter</div>
{er_svg}

<h2>Тепловая карта: день недели × час (МСК), суммарный PnL</h2>
{heat_svg}

<h2>Доля захвата движения (realised / MFE)</h2>
<div class="note">сколько от доступного хода реально забирает выход: много сделок слева = ранние стопы/тейки съедают ход</div>
{cap_svg}

<h2>Контрфактические фильтры</h2>
<div class="note">PnL (число сделок) после применения фильтра к уже существующим сделкам — оценка сверху</div>
{gate_tbl}

<h2>Худшие сделки</h2>
{wk_tbl}
<h2>Лучшие сделки</h2>
{bk_tbl}
</div></body></html>""")
    print(f"written {out} ({len(trades)} trades)")


if __name__ == "__main__":
    main()
