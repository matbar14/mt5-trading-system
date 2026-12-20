#!/usr/bin/env python3
"""Отдельный запуск анализа по рыночным режимам (использует готовые data/features)."""
from __future__ import annotations

import sys
from pathlib import Path

import pandas as pd
import yaml

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "src"))
sys.path.insert(0, str(ROOT))

import run_research as rr
from regimes import regime_report
from reporting import dump_json


def main() -> None:
    cfg = rr.load_config(ROOT / "config/research.yaml")
    feat, labels = rr.ensure_data(cfg)
    results = []
    for h in cfg["horizons"]:
        h = int(h)
        d = rr.attach_features(labels, feat, h)
        splits = rr.make_splits(d, h, cfg)
        results.append(regime_report(d, splits, cfg, h))
        print("regimes horizon", h, "done")
    dump_json(results, ROOT / "reports/tables/regimes_results.json")
    print("saved regimes_results.json")


if __name__ == "__main__":
    main()
