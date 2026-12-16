#!/usr/bin/env python3
"""Headline metrics from a MetaTrader 5 Strategy Tester report (.htm), supporting EN & RU reports."""
from __future__ import annotations

import re
import sys
from pathlib import Path

ALIASES: dict[str, tuple[str, ...]] = {
    "Total Net Profit": ("Total Net Profit", "Чистая прибыль"),
    "Gross Profit": ("Gross Profit", "Общая прибыль"),
    "Gross Loss": ("Gross Loss", "Общий убыток"),
    "Profit Factor": ("Profit Factor", "Прибыльность"),
    "Expected Payoff": ("Expected Payoff", "Матожидание выигрыша"),
    "Recovery Factor": ("Recovery Factor", "Фактор восстановления"),
    "Sharpe Ratio": ("Sharpe Ratio", "Коэффициент Шарпа"),
    "Balance Drawdown Maximal": ("Balance Drawdown Maximal", "Максимальная просадка по балансу"),
    "Equity Drawdown Maximal": ("Equity Drawdown Maximal", "Максимальная просадка по средствам"),
    "Total Trades": ("Total Trades", "Всего трейдов"),
    "Total Deals": ("Total Deals", "Всего сделок"),
    "Short Trades (won %)": ("Short Trades (won %)", "Короткие трейды (% выигравших)"),
    "Long Trades (won %)": ("Long Trades (won %)", "Длинные трейды (% выигравших)"),
    "Profit Trades (% of total)": ("Profit Trades (% of total)", "Прибыльные трейды (% от всех)"),
    "Loss Trades (% of total)": ("Loss Trades (% of total)", "Убыточные трейды (% от всех)"),
    "Largest profit trade": ("Largest profit trade", "Самый большой прибыльный трейд"),
    "Largest loss trade": ("Largest loss trade", "Самый большой убыточный трейд"),
    "Average profit trade": ("Average profit trade", "Средний прибыльный трейд"),
    "Average loss trade": ("Average loss trade", "Средний убыточный трейд"),
    "Bars": ("Bars", "Бары"),
    "Ticks": ("Ticks", "Тики"),
}


def read_report(path: Path) -> str:
    data = path.read_bytes()
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16", errors="ignore")
    return data.decode("utf-8", errors="ignore")


def parse_pairs(raw: str) -> dict[str, str]:
    cells = [
        re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", cell)).strip()
        for cell in re.findall(r"<td[^>]*>(.*?)</td>", raw, re.S)
    ]
    raw_pairs: dict[str, str] = {}
    for i, cell in enumerate(cells[:-1]):
        if cell.endswith(":") and len(cell) < 60:
            value = cells[i + 1]
            if value and value != ":":
                raw_pairs.setdefault(cell.rstrip(":"), value)

    norm: dict[str, str] = dict(raw_pairs)
    for canonical, keys in ALIASES.items():
        for k in keys:
            if k in raw_pairs:
                norm[canonical] = raw_pairs[k]
                break
    return norm


def num(value: str) -> float:
    head = value.split("(")[0].strip()
    cleaned = re.sub(r"[^0-9.,\-]", "", head).replace(" ", "").replace(",", "")
    try:
        return float(cleaned)
    except ValueError:
        return float("nan")


def dd_pct(value: str) -> float:
    m = re.search(r"\(([0-9.,]+)\s*%\)", value)
    if m:
        try:
            return float(m.group(1).replace(",", ""))
        except ValueError:
            pass
    return num(value)


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    path = Path(sys.argv[1])
    pairs = parse_pairs(read_report(path))
    if not pairs:
        print(f"could not parse report: {path}")
        return 1

    order = [
        "Total Net Profit", "Gross Profit", "Gross Loss", "Profit Factor",
        "Expected Payoff", "Recovery Factor", "Sharpe Ratio",
        "Balance Drawdown Maximal", "Equity Drawdown Maximal",
        "Total Trades", "Total Deals", "Short Trades (won %)", "Long Trades (won %)",
        "Profit Trades (% of total)", "Loss Trades (% of total)",
        "Largest profit trade", "Largest loss trade",
        "Average profit trade", "Average loss trade",
        "Bars", "Ticks",
    ]
    shown = [(k, pairs[k]) for k in order if k in pairs]
    width = max(len(k) for k, _ in shown) if shown else 0
    print(f"== {path.name}")
    for key, value in shown:
        print(f"{key.ljust(width)}  {value}")

    pf = num(pairs.get("Profit Factor", "nan"))
    dd = dd_pct(pairs.get("Equity Drawdown Maximal", pairs.get("Balance Drawdown Maximal", "nan")))
    trades = num(pairs.get("Total Trades", "nan"))
    net = num(pairs.get("Total Net Profit", "nan"))

    checks = [
        ("profit factor >= 1.20", pf >= 1.20),
        ("max drawdown <= 15%", dd <= 15.0),
        ("trades >= 100", trades >= 100),
    ]
    print("\n== verdict")
    for label, ok in checks:
        print(f"[{'PASS' if ok else 'FAIL'}] {label}")
    print(f"net profit: {net:+.2f}")
    return 0 if all(ok for _, ok in checks) else 1


if __name__ == "__main__":
    raise SystemExit(main())
