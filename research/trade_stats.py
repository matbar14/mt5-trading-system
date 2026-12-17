#!/usr/bin/env python3
"""Per-direction and per-day statistics from a MetaTrader 5 Strategy Tester report.

The report's Deals table carries one row per deal:
time | deal | symbol | type | entry | volume | price | order | commission | swap | profit | balance | comment

Usage: research/trade_stats.py <report.htm> [<report.htm> ...]
"""
from __future__ import annotations

import re
import sys
from collections import defaultdict
from pathlib import Path


def read_html(path: Path) -> str:
    data = path.read_bytes()
    return data.decode("utf-16", errors="ignore") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else data.decode("utf-8", errors="ignore")


def parse_deals(path: Path) -> list[dict]:
    raw = read_html(path)
    rows = re.findall(r"<tr[^>]*>(.*?)</tr>", raw, re.S)
    deals = []
    for row in rows:
        cells = [re.sub(r"\s+", " ", re.sub(r"<[^>]+>", "", c)).strip() for c in re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)]
        if len(cells) != 13:
            continue
        if cells[4] not in ("in", "out", "inout"):
            continue
        try:
            profit = float(cells[10].replace(" ", ""))
            commission = float(cells[8].replace(" ", ""))
            swap = float(cells[9].replace(" ", ""))
            volume = float(cells[5].split("/")[0])
        except ValueError:
            continue
        deals.append({
            "time": cells[0],
            "day": cells[0][:10],
            "type": cells[3],
            "entry": cells[4],
            "volume": volume,
            "profit": profit + commission + swap,
            "raw_profit": profit,
            "comment": cells[12],
        })
    return deals


def direction_stats(deals: list[dict]) -> dict[str, dict]:
    stats = {"long": defaultdict(float), "short": defaultdict(float)}
    for d in deals:
        if d["entry"] not in ("out", "inout"):
            continue
        side = "long" if d["type"] == "sell" else "short"
        bucket = stats[side]
        bucket["trades"] += 1
        bucket["net"] += d["profit"]
        if d["profit"] > 0:
            bucket["wins"] += 1
            bucket["gross_profit"] += d["profit"]
        else:
            bucket["losses"] += 1
            bucket["gross_loss"] += -d["profit"]
    return stats


def day_stats(deals: list[dict]) -> dict:
    daily = defaultdict(float)
    for d in deals:
        if d["entry"] in ("out", "inout"):
            daily[d["day"]] += d["profit"]
    if not daily:
        return {}
    values = list(daily.values())
    wins = [v for v in values if v > 0]
    losses = [v for v in values if v < 0]
    streak = cur = 0
    for day in sorted(daily):
        if daily[day] < 0:
            cur += 1
            streak = max(streak, cur)
        else:
            cur = 0
    return {
        "days": len(daily),
        "wins": len(wins),
        "losses": len(losses),
        "flat": len(values) - len(wins) - len(losses),
        "win_rate": len(wins) / len(daily) * 100,
        "best": max(values),
        "worst": min(values),
        "avg": sum(values) / len(values),
        "max_loss_streak": streak,
        "net": sum(values),
        "loss_days_total": sum(losses),
    }


def report(path: Path) -> None:
    deals = parse_deals(path)
    if not deals:
        print(f"{path.name}: no deals parsed")
        return
    print(f"== {path.name}  ({len(deals)} сделок-записей)")
    for side, s in direction_stats(deals).items():
        trades = int(s["trades"])
        if not trades:
            continue
        pf = s["gross_profit"] / s["gross_loss"] if s["gross_loss"] else float("inf")
        print(f"  {side:5s} trades={trades:4d}  win={s['wins'] / trades * 100:5.1f}%  "
              f"gross+= {s['gross_profit']:9.2f}  gross-= {-s['gross_loss']:9.2f}  "
              f"net={s['net']:9.2f}  PF={pf:4.2f}")
    d = day_stats(deals)
    print(f"  дни: всего {d['days']}, прибыльных {d['wins']}, убыточных {d['losses']} "
          f"({d['win_rate']:.1f}% прибыльных), в ноль {d['flat']}")
    print(f"  худший день {d['worst']:.2f}, лучший {d['best']:.2f}, средний {d['avg']:.2f}, "
          f"макс. серия убыточных дней {d['max_loss_streak']}")


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    for arg in sys.argv[1:]:
        path = Path(arg)
        if path.exists():
            report(path)
        else:
            print(f"missing: {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
