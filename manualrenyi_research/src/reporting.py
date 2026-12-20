"""Формирование отчётов (JSON и markdown-таблицы)."""
from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pandas as pd


def _json_default(obj):
    if isinstance(obj, (np.integer,)):
        return int(obj)
    if isinstance(obj, (np.floating,)):
        return float(obj)
    if isinstance(obj, (np.bool_,)):
        return bool(obj)
    if isinstance(obj, np.ndarray):
        return obj.tolist()
    if isinstance(obj, (pd.Timestamp,)):
        return str(obj)
    raise TypeError(f"not serializable: {type(obj)}")


def dump_json(obj, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False, default=_json_default),
                    encoding="utf-8")


def direction_table(results: list[dict]) -> pd.DataFrame:
    rows = []
    for r in results:
        models = r.get("models", {})
        for key, m in models.items():
            if "_" not in key:
                continue
            name, split = key.rsplit("_", 1)
            rows.append({
                "horizon": r["horizon"], "model": name, "split": split,
                "log_loss": m["log_loss"], "brier": m["brier_score"],
                "balanced_accuracy": m["balanced_accuracy"], "mcc": m["mcc"],
                "accuracy": m["accuracy"],
            })
    return pd.DataFrame(rows)


def magnitude_table(results: list[dict]) -> pd.DataFrame:
    rows = []
    for r in results:
        for key, m in r.get("models", {}).items():
            if "_" not in key:
                continue
            name, split = key.rsplit("_", 1)
            med = m["median_pred"]
            mean = m["mean_pred"]
            def qloss(q):
                if f"quantile_{q}" in m:
                    return m[f"quantile_{q}"]["quantile_loss"]
                return m.get("quantiles", {}).get(q, {}).get("quantile_loss")
            rows.append({
                "horizon": r["horizon"], "model": name, "split": split,
                "MAE_median": med["MAE"], "RMSE_median": med["RMSE"],
                "spearman_median": med["spearman"],
                "MAE_mean": mean["MAE"], "RMSE_mean": mean["RMSE"],
                "spearman_mean": mean["spearman"],
                "q50_loss": qloss("0.5"), "q75_loss": qloss("0.75"),
                "q90_loss": qloss("0.9"), "q95_loss": qloss("0.95"),
            })
    return pd.DataFrame(rows)


def distribution_table(results: list[dict]) -> pd.DataFrame:
    rows = []
    for r in results:
        for key, m in r.get("models", {}).items():
            if "_" not in key:
                continue
            name, split = key.rsplit("_", 1)
            cov = m.get("coverage", {})
            rows.append({
                "horizon": r["horizon"], "model": name, "split": split,
                "CRPS": m["CRPS"],
                "pit_ks_stat": m["pit_ks_stat"],
                "pit_ks_pvalue": m["pit_ks_pvalue"],
                "cov50": cov.get("50", {}).get("coverage"),
                "cov80": cov.get("80", {}).get("coverage"),
                "cov90": cov.get("90", {}).get("coverage"),
                "mean_PIT": m["mean_PIT"],
            })
    return pd.DataFrame(rows)


def significance_table(results: list[dict]) -> pd.DataFrame:
    rows = []
    for r in results:
        h = r["horizon"]
        for metric, m in r.get("metrics", {}).items():
            dm = m["dm"]
            row = {
                "horizon": h, "metric": metric,
                "mean_loss_m1": m["mean_loss_m1"], "mean_loss_m3": m["mean_loss_m3"],
                "mean_diff": dm["mean_diff"], "dm_stat": dm["dm_stat"],
                "p_one_sided": dm["p_one_sided_b_better"],
                "p_two_sided": dm["p_two_sided"],
            }
            for bs in m.get("bootstrap", []):
                if bs["block"] == 48:
                    row["bs_ci_lo"] = bs["ci_lo"]
                    row["bs_ci_hi"] = bs["ci_hi"]
                    row["bs_p_two"] = bs["p_two_sided"]
            rows.append(row)
    return pd.DataFrame(rows)


def write_markdown_table(df: pd.DataFrame, path: Path, title: str = "") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = []
    if title:
        lines.append(f"# {title}\n")
    if df.empty:
        lines.append("_нет данных_")
    else:
        cols = list(df.columns)
        lines.append("| " + " | ".join(cols) + " |")
        lines.append("|" + "|".join(["---"] * len(cols)) + "|")
        for _, row in df.iterrows():
            vals = []
            for c in cols:
                v = row[c]
                if isinstance(v, float):
                    vals.append(f"{v:.6g}")
                else:
                    vals.append(str(v))
            lines.append("| " + " | ".join(vals) + " |")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
