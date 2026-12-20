"""Импорт EURUSD M1 CSV (экспорт MT5) и построение M5-выборки.

Формат исходника: time;open;high;low;close;tick_vol;spread
Время — брокерское (сервер Exness), храним как UTC-метку с отдельной
колонкой broker_time для аудита (согласно ТЗ).
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import pandas as pd

COLUMNS = ["broker_time", "open", "high", "low", "close", "tick_volume", "spread_points"]


def read_m1_csv(path: Path) -> pd.DataFrame:
    df = pd.read_csv(path, sep=";", parse_dates=["time"])
    df = df.rename(columns={"time": "broker_time", "tick_vol": "tick_volume",
                            "spread": "spread_points"})
    if list(df.columns) != COLUMNS:
        raise ValueError(f"unexpected columns: {list(df.columns)}")
    df["broker_time"] = pd.to_datetime(df["broker_time"])
    df["timestamp"] = df["broker_time"]  # storage timezone: UTC label
    return df[["timestamp", "broker_time", "open", "high", "low", "close",
               "tick_volume", "spread_points"]]


def aggregate_m5(m1: pd.DataFrame) -> pd.DataFrame:
    d = m1.copy()
    d["bucket"] = d["broker_time"].dt.floor("5min")
    g = (
        d.groupby("bucket", sort=True)
        .agg(
            open=("open", "first"),
            high=("high", "max"),
            low=("low", "min"),
            close=("close", "last"),
            tick_volume=("tick_volume", "sum"),
            spread_points=("spread_points", "last"),
            n_m1=("broker_time", "size"),
        )
        .reset_index()
        .rename(columns={"bucket": "broker_time"})
    )
    g["timestamp"] = g["broker_time"]
    return g[["timestamp", "broker_time", "open", "high", "low", "close",
              "tick_volume", "spread_points", "n_m1"]]


def validate_m5(m5: pd.DataFrame) -> dict:
    t = m5["broker_time"]
    dt = t.diff().dt.total_seconds().div(300.0)
    ohlc_bad = (
        (m5["high"] < m5[["open", "close"]].max(axis=1))
        | (m5["low"] > m5[["open", "close"]].min(axis=1))
        | (m5["high"] < m5["low"])
    )
    invalid_price = (m5[["open", "high", "low", "close"]] <= 0).any(axis=1)
    dup = t.duplicated()
    gaps = dt[dt > 1.0]
    return {
        "rows": int(len(m5)),
        "start": str(m5["broker_time"].iloc[0]),
        "end": str(m5["broker_time"].iloc[-1]),
        "duplicates": int(dup.sum()),
        "invalid_prices": int(invalid_price.sum()),
        "invalid_ohlc": int(ohlc_bad.sum()),
        "zero_tick_volume": int((m5["tick_volume"] <= 0).sum()),
        "zero_spread": int((m5["spread_points"] <= 0).sum()),
        "spread_gt_200_pts": int((m5["spread_points"] > 200).sum()),
        "missing_bars_vs_calendar": int((dt > 1.0).sum()),
        "weekend_gaps": int((dt > 1000.0).sum()),
        "intraday_gaps": int(((dt > 1.0) & (dt <= 1000.0)).sum()),
        "max_gap_bars": float(dt.max()) if len(dt) else 0.0,
        "mean_n_m1_per_m5": float(m5["n_m1"].mean()),
        "partial_buckets": int((m5["n_m1"] < 5).sum()),
    }


def build_m5(m1_path: Path, out_path: Path, quality_path: Path) -> pd.DataFrame:
    m1 = read_m1_csv(m1_path)
    m5 = aggregate_m5(m1)
    q = validate_m5(m5)
    q["m1_rows"] = int(len(m1))
    q["m1_duplicates"] = int(m1["broker_time"].duplicated().sum())
    q["m1_minutes_multi"] = int((m1["broker_time"] < m1["broker_time"].shift(1)).sum())
    out_path.parent.mkdir(parents=True, exist_ok=True)
    m5.to_csv(out_path, index=False)
    quality_path.parent.mkdir(parents=True, exist_ok=True)
    quality_path.write_text(json.dumps(q, indent=2, ensure_ascii=False), encoding="utf-8")
    return m5


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--m1", default="../../backtest/data/eurm1.csv")
    ap.add_argument("--out", default="../data/processed/eurusd_m5.csv")
    ap.add_argument("--quality", default="../reports/tables/data_quality.json")
    args = ap.parse_args()
    base = Path(__file__).resolve().parent
    build_m5((base / args.m1).resolve(), (base / args.out).resolve(),
             (base / args.quality).resolve())
    print(json.dumps(json.loads((base / args.quality).resolve().read_text()), indent=2))


if __name__ == "__main__":
    main()
