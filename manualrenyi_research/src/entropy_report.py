"""Entropy Report: статистика по окнам 25/50/100/200."""
from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pandas as pd

import entropy as E
from features import model_feature_sets

LN6 = float(np.log(6.0))


def window_stats(close: np.ndarray, w: int, alpha: float = 0.5) -> dict:
    """Полная статистика по окну: счётчики паттернов, вероятности, энтропии."""
    pat = E.patterns_from_close(close)
    n = len(close)
    n_pat = w - 2
    if n_pat <= 0 or len(pat) < n_pat:
        return {}
    # скользящие счётчики паттернов по всем закрытым барам
    cum = np.zeros((6, len(pat) + 1), dtype=np.int64)
    for p in range(6):
        cum[p, 1:] = np.cumsum(pat == p)
    ends = np.arange(w - 1, n) - 2          # последний паттерн окна = k = i-2
    starts = ends - n_pat + 1
    valid = starts >= 0
    ends, starts = ends[valid], starts[valid]
    cnt = np.empty((len(ends), 6), dtype=np.int64)
    for p in range(6):
        cnt[:, p] = cum[p, ends + 1] - cum[p, starts]
    total = cnt.sum(axis=1, keepdims=True).astype(float)
    prob = cnt / total
    nz = cnt > 0
    with np.errstate(divide="ignore", invalid="ignore"):
        plogp = np.where(nz, prob * np.log(np.where(nz, prob, 1.0)), 0.0)
        h1 = -np.sum(plogp, axis=1) / LN6
        h_a = np.log(np.maximum(1e-12, np.sum(np.where(nz, prob ** alpha, 0.0), axis=1))) \
            / (1.0 - alpha) / LN6
    # количество нулевых частот и равных значений в окне
    zero_freq = np.sum(~nz, axis=1)
    equal = np.zeros(len(ends), dtype=np.int64)
    for j in range(len(ends)):
        s = starts[j]
        seg = close[s: s + n_pat + 2]
        ties = (seg[:-2] == seg[1:-1]) | (seg[1:-1] == seg[2:]) | (seg[:-2] == seg[2:])
        equal[j] = int(ties.sum())
    eff_patterns = np.exp(h_a * LN6)      # Hill number exp(H_raw)
    return {
        "window": w,
        "observations_per_window": n_pat,
        "bars": int(len(ends)),
        "mean_counts": {E.PATTERN_NAMES[p]: float(cnt[:, p].mean()) for p in range(6)},
        "mean_probabilities": {E.PATTERN_NAMES[p]: float(prob[:, p].mean()) for p in range(6)},
        "mean_renyi_H05_norm": float(h_a.mean()),
        "std_renyi_H05_norm": float(h_a.std()),
        "mean_shannon_H1_norm": float(h1.mean()),
        "std_shannon_H1_norm": float(h1.std()),
        "q05_renyi": float(np.quantile(h_a, 0.05)),
        "q50_renyi": float(np.quantile(h_a, 0.50)),
        "q95_renyi": float(np.quantile(h_a, 0.95)),
        "mean_zero_frequencies": float(zero_freq.mean()),
        "share_windows_with_zero_freq": float((zero_freq > 0).mean()),
        "mean_equal_values_in_window": float(equal.mean()),
        "share_windows_with_ties": float((equal > 0).mean()),
        "effective_patterns_exp_H": float(eff_patterns.mean()),
        "effective_sample_size": n_pat,
    }


def build_entropy_report(m5_path: Path, out_json: Path) -> list[dict]:
    df = pd.read_csv(m5_path)
    close = df["close"].to_numpy(float)
    rows = [window_stats(close, w) for w in (25, 50, 100, 200)]
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps(rows, indent=2, ensure_ascii=False), encoding="utf-8")
    return rows


if __name__ == "__main__":
    base = Path(__file__).resolve().parent.parent
    rows = build_entropy_report(base / "data/processed/eurusd_m5.csv",
                                base / "reports/tables/entropy_report.json")
    for r in rows:
        print(r["window"], r["observations_per_window"], r["mean_renyi_H05_norm"],
              r["mean_shannon_H1_norm"], r["mean_zero_frequencies"],
              r["mean_equal_values_in_window"], r["effective_patterns_exp_H"])
