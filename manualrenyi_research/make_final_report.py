#!/usr/bin/env python3
"""Сборка итогового отчёта из результатов пайплайна."""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd

ROOT = Path(__file__).resolve().parent
T = ROOT / "reports/tables"
F = ROOT / "reports/final"


def load(name):
    p = T / name
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else None


def fmt(x, nd=5):
    if x is None:
        return "—"
    if isinstance(x, (int, np.integer)):
        return str(int(x))
    try:
        xf = float(x)
    except Exception:
        return str(x)
    if not np.isfinite(xf):
        return "—"
    if xf == 0:
        return "0"
    ax = abs(xf)
    if ax < 1e-3:
        return f"{xf:.3e}"
    return f"{xf:.{nd}f}"


def table_from_rows(rows: list[list[str]], header: list[str]) -> str:
    out = ["| " + " | ".join(header) + " |",
           "|" + "|".join(["---"] * len(header)) + "|"]
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    return "\n".join(out)


def main() -> None:
    dirs = load("direction_results.json") or []
    mags = load("magnitude_results.json") or []
    dists = load("distribution_results.json") or []
    sigs = load("significance_results.json") or []
    costs = load("costs_results.json") or []
    dm_mt = load("significance_multiple_testing.json") or []
    wf = load("walk_forward.json") or {}
    dq = load("data_quality.json") or {}
    ent = load("entropy_report.json") or []
    regs = load("regimes_results.json") or []

    lines = []
    A = lines.append
    A("# ManualRenyi Research — итоговый отчёт")
    A("")
    A("## 1. Данные и качество")
    A("")
    if dq:
        f = dq.get("features", {})
        l = dq.get("labels", {})
        A(f"- наблюдений (M5-баров): **{f.get('rows', '—')}**")
        A(f"- дубликаты timestamp: {f.get('duplicates_timestamp', '—')}")
        A(f"- некорректные цены: {f.get('invalid_prices', '—')}, OHLC: {f.get('invalid_ohlc', '—')}")
        A(f"- нулевые объёмы: {f.get('zero_volume', '—')}")
        A(f"- пропуски ATR/энтропии (warm-up): {f.get('missing_atr', '—')}")
        if l:
            A(f"- строк меток: {l.get('rows', '—')}")
            A("")
            A("| горизонт | строк | завершено | плохое качество | классы (-1/0/+1) |")
            A("|---|---:|---:|---:|---|")
            for h, v in sorted(l.get("horizons", {}).items(), key=lambda x: int(x[0])):
                cc = v.get("class_counts", {})
                A(f"| {h} | {v['rows']} | {v['complete']} | {v['bad_quality']} | "
                  f"{cc.get('-1', 0)} / {cc.get('0', 0)} / {cc.get('1', 0)} |")
    A("")
    A("## 2. Энтропийный отчёт (окна)")
    A("")
    if ent:
        rows = []
        for e in ent:
            rows.append([
                e["window"], e["observations_per_window"], e["bars"],
                fmt(e["mean_renyi_H05_norm"], 4), fmt(e["mean_shannon_H1_norm"], 4),
                fmt(e["mean_zero_frequencies"], 3), fmt(e["mean_equal_values_in_window"], 3),
                fmt(e["effective_patterns_exp_H"], 3),
            ])
        A(table_from_rows(rows, ["W", "N=W-2", "баров", "Renyi H0.5", "Shannon H1",
                                 "нулевых частот", "равных значений", "exp(H)"]))
        A("")
        for e in ent:
            A(f"- W={e['window']}: средние вероятности паттернов "
              + ", ".join(f"{k}={v:.3f}" for k, v in e["mean_probabilities"].items()))
    A("")
    A("## 3. Модель направления (validation 2025 и test 2026)")
    A("")
    if dirs:
        for split in ("validation", "test"):
            A(f"### {split}")
            A("")
            rows = []
            for r in dirs:
                for mname in ("M0", "M1", "M2", "M3"):
                    m = r["models"].get(f"{mname}_{split}")
                    if not m:
                        continue
                    rows.append([r["horizon"], mname, fmt(m["log_loss"], 5),
                                 fmt(m["brier_score"], 5), fmt(m["balanced_accuracy"], 4),
                                 fmt(m["mcc"], 4), fmt(m["accuracy"], 4)])
            A(table_from_rows(rows, ["H", "модель", "LogLoss", "Brier", "BalAcc", "MCC", "Accuracy"]))
            A("")
    A("## 4. Модель величины движения")
    A("")
    if mags:
        for split in ("validation", "test"):
            A(f"### {split}")
            A("")
            rows = []
            for r in mags:
                for mname in ("M0", "M1", "M2", "M3"):
                    m = r["models"].get(f"{mname}_{split}")
                    if not m:
                        continue
                    def qloss(q):
                        if f"quantile_{q}" in m:
                            return m[f"quantile_{q}"]["quantile_loss"]
                        return m.get("quantiles", {}).get(q, {}).get("quantile_loss")
                    rows.append([r["horizon"], mname, fmt(m["median_pred"]["MAE"], 7),
                                 fmt(m["median_pred"]["spearman"], 4),
                                 fmt(m["mean_pred"]["MAE"], 7),
                                 fmt(m["mean_pred"]["spearman"], 4),
                                 fmt(qloss("0.9"), 7), fmt(qloss("0.95"), 7)])
            A(table_from_rows(rows, ["H", "модель", "MAE med", "Spearman med",
                                     "MAE mean", "Spearman mean", "QL 0.90", "QL 0.95"]))
            A("")
    A("## 5. Условное распределение")
    A("")
    if dists:
        for split in ("validation", "test"):
            A(f"### {split}")
            A("")
            rows = []
            for r in dists:
                for mname in ("M0", "M1", "M3"):
                    m = r["models"].get(f"{mname}_{split}")
                    if not m:
                        continue
                    cov = m.get("coverage", {})
                    rows.append([r["horizon"], mname, fmt(m["CRPS"], 7),
                                 fmt(m["pit_ks_stat"], 4), fmt(m["pit_ks_pvalue"], 4),
                                 fmt(cov.get("50", {}).get("coverage"), 3),
                                 fmt(cov.get("80", {}).get("coverage"), 3),
                                 fmt(cov.get("90", {}).get("coverage"), 3)])
            A(table_from_rows(rows, ["H", "модель", "CRPS", "PIT KS", "PIT p",
                                     "cov50", "cov80", "cov90"]))
            A("")
    A("## 6. Статистическая значимость (M3 vs M1)")
    A("")
    if dm_mt:
        rows = []
        for d in dm_mt:
            rows.append([d["horizon"], d["split"], d["metric"], fmt(d["dm_stat"], 3),
                         fmt(d["p_two_sided"], 4), fmt(d.get("p_holm"), 4),
                         fmt(d.get("p_bh_fdr"), 4), fmt(d["mean_loss_m1"], 5),
                         fmt(d["mean_loss_m3"], 5)])
        A(table_from_rows(rows, ["H", "split", "метрика", "DM", "p", "p Holm", "p BH-FDR",
                                 "loss M1", "loss M3"]))
        A("")
    if sigs:
        A("### Block bootstrap и permutation")
        A("")
        rows = []
        for s in sigs:
            h = s["horizon"]
            for split in ("validation", "test"):
                sp = s["splits"][split]
                for metric in ("log_loss", "brier"):
                    m = sp["metrics"][metric]
                    bs = next((b for b in m["bootstrap"] if b["block"] == 48), None)
                    rows.append([h, split, metric, fmt(m["dm"]["dm_stat"], 3),
                                 fmt(bs["ci_lo"] if bs else None, 4),
                                 fmt(bs["ci_hi"] if bs else None, 4),
                                 fmt(bs["p_two_sided"] if bs else None, 4)])
        A(table_from_rows(rows, ["H", "split", "метрика", "DM", "BS CI lo", "BS CI hi", "BS p"]))
        A("")
        A("Блочная перестановка Z (validation):")
        A("")
        rows = []
        for s in sigs:
            bp = s["splits"]["validation"].get("block_permutation")
            if bp:
                rows.append([s["horizon"], fmt(bp["obs_stat"], 5), fmt(bp["perm_mean"], 5),
                             fmt(bp["perm_std"], 5), fmt(bp["p_value"], 3), bp["block"], bp["reps"]])
        A(table_from_rows(rows, ["H", "obs", "perm mean", "perm std", "p", "block", "reps"]))
        A("")
    A("## 7. Издержки")
    A("")
    if costs:
        rows = []
        for c in costs:
            h = c["horizon"]
            for split in ("validation", "test"):
                sp = c["splits"][split]
                for mname in ("M1", "M3"):
                    m = sp[mname]
                    rows.append([h, split, mname, m["n_trades"], fmt(m["gross_mean"], 6),
                                 fmt(m["cost_mean"], 6), fmt(m["net_mean"], 6)])
                ex = sp.get("executable_m3", {})
                rows.append([h, split, "M3 Bid/Ask", ex.get("n_trades"),
                             "—", "—", fmt(ex.get("mean_net_return"), 6)])
        A(table_from_rows(rows, ["H", "split", "модель", "сделок", "gross", "cost", "net"]))
        A("")
        A("Модель — argmax вероятности класса с confidence >= 0.40; доходность — mid "
          "close-to-close минус полный спред, а для исполнимой строки — Bid/Ask "
          "с учётом половины спреда на входе и выходе.")
    A("")
    A("## 8. Walk-forward")
    A("")
    if wf:
        rows = []
        for h, folds in wf.items():
            for f in folds:
                rows.append([h, f["fold"], f["test_start"][:10], f["test_end"][:10],
                             f["n_train"], f["n_test"], fmt(f["M1_log_loss"], 5),
                             fmt(f["M3_log_loss"], 5), fmt(f["M1_mcc"], 4), fmt(f["M3_mcc"], 4)])
        A(table_from_rows(rows, ["H", "fold", "start", "end", "n_tr", "n_te",
                                 "M1 LL", "M3 LL", "M1 MCC", "M3 MCC"]))
        A("")
    A("## 9. Режимы рынка")
    A("")
    if regs:
        for rr in regs:
            A(f"### H={rr['horizon']}")
            A("")
            rows = []
            for mname in ("M1", "M3"):
                ent_m = rr["regimes"].get(mname, {})
                for rname, sub in ent_m.items():
                    for rv, vals in sub.get("test", {}).items():
                        rows.append([mname, rname, rv, vals["n"],
                                     fmt(vals["direction_log_loss"], 5),
                                     fmt(vals["direction_mcc"], 4),
                                     fmt(vals["magnitude_MAE"], 7),
                                     fmt(vals["magnitude_spearman"], 4)])
            A(table_from_rows(rows, ["model", "режим", "значение", "n", "LL", "MCC",
                                     "MAE", "Spearman"]))
            A("")
    A("## 10. Выводы и ограничения")
    A("")
    A(Path(F / "conclusions.md").read_text(encoding="utf-8")
      if (F / "conclusions.md").exists() else "_выводы формируются вручную_")
    (F / "final_report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("written", F / "final_report.md")


if __name__ == "__main__":
    main()
