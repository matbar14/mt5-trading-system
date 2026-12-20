#!/usr/bin/env python3
"""Математика определения движения EURUSD M5.

Считает:
  1. Масштабирование |R(t,h)| = ATR_rel(t) * c_h  (медиана/квантили отношения).
  2. Условное |R|/ATR по терцилям Renyi и ATR (контроль ATR).
  3. Направление: средние R/ATR по SuperTrend direction, st_distance_atr,
     доходностям предыдущих баров.
  4. Исправленный тест остаточной независимости M1 vs Z: остаток y - E[y|X],
     E[y|X] = P(UP) - P(DOWN).
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd
import yaml
from scipy import stats

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "src"))
sys.path.insert(0, str(ROOT))

import run_research as rr
from baselines import CLASSES, DirectionModel
from features import model_feature_sets
from stats_utils import direction_metrics, holm_adjust, bh_fdr_adjust

T = ROOT / "reports/tables"


def main() -> None:
    cfg = rr.load_config(ROOT / "config/research.yaml")
    feat, labels = rr.ensure_data(cfg)
    out = {}

    # ---------- 1. scaling |R| = c_h * ATR_rel ----------
    scaling = {}
    for h in cfg["horizons"]:
        h = int(h)
        d = rr.attach_features(labels, feat, h)
        m = (d["label_complete"] == 1) & (d["data_quality"] == 1) & np.isfinite(d["atr_rel"])
        tr = d[m & (d["broker_time"] < "2024-01-01")]
        for name, sel in (
            ("validation", m & (d["broker_time"] >= "2025-01-01") & (d["broker_time"] < "2026-01-01")),
            ("test", m & (d["broker_time"] >= "2026-01-01")),
        ):
            g = d[sel]
            ratio = g["future_abs_return"].to_numpy(float) / g["atr_rel"].to_numpy(float)
            c = {
                "mean": float(np.mean(ratio)), "median": float(np.median(ratio)),
                "q75": float(np.quantile(ratio, 0.75)), "q90": float(np.quantile(ratio, 0.90)),
                "q95": float(np.quantile(ratio, 0.95)),
                "sqrt_h": float(np.sqrt(h)),
                "c_med_over_sqrt_h": float(np.median(ratio) / np.sqrt(h)),
                "spearman_atr_absrel": float(stats.spearmanr(g["atr_rel"], g["future_abs_return"]).statistic),
            }
            scaling.setdefault(str(h), {})[name] = c
    out["scaling"] = scaling

    # ---------- 2. |R|/ATR по Renyi x ATR (test) ----------
    ent_atr = {}
    for h in (1, 6, 24):
        d = rr.attach_features(labels, feat, h)
        m = (d["label_complete"] == 1) & (d["data_quality"] == 1)
        for split, lo, hi in (("validation", "2025-01-01", "2026-01-01"),
                              ("test", "2026-01-01", "2027-01-01")):
            sel = m & (d["broker_time"] >= lo) & (d["broker_time"] < hi)
            g = d[sel].dropna(subset=["renyi_norm_w25", "atr_rel"]).copy()
            qa = np.quantile(g["atr_rel"], [1 / 3, 2 / 3])
            qr = np.quantile(g["renyi_norm_w25"], [1 / 3, 2 / 3])
            g["ab"] = np.digitize(g["atr_rel"], qa)
            g["rb"] = np.digitize(g["renyi_norm_w25"], qr)
            g["ratio"] = g["future_abs_return"] / g["atr_rel"]
            cells = {}
            for ab in range(3):
                for rb in range(3):
                    c = g[(g["ab"] == ab) & (g["rb"] == rb)]
                    if len(c) < 100:
                        continue
                    cells[f"a{ab}_r{rb}"] = {
                        "n": int(len(c)),
                        "mean_absR": float(c["future_abs_return"].mean()),
                        "mean_ratio": float(c["ratio"].mean()),
                        "median_ratio": float(c["ratio"].median()),
                        "mean_dir": float(c["future_return"].mean()),
                        "p_up": float((c["direction_class"] == 1).mean()),
                    }
            # частичная корреляция Спирмена ratio ~ renny при фиксированном ATR
            part = {}
            for ab in range(3):
                c = g[g["ab"] == ab]
                if len(c) > 100:
                    part[f"atr_tercile_{ab}"] = {
                        "n": int(len(c)),
                        "spearman_ratio_renyi": float(stats.spearmanr(c["renyi_norm_w25"], c["ratio"]).statistic),
                        "p": float(stats.spearmanr(c["renyi_norm_w25"], c["ratio"]).pvalue),
                    }
            ent_atr.setdefault(str(h), {})[split] = {
                "atr_q": qa.tolist(), "renyi_q": qr.tolist(), "cells": cells,
                "partial": part,
            }
    out["entropy_atr_cells"] = ent_atr

    # ---------- 3. direction conditional means (test) ----------
    dir_stats = {}
    for h in (1, 6, 24):
        d = rr.attach_features(labels, feat, h)
        m = (d["label_complete"] == 1) & (d["data_quality"] == 1)
        g = d[m & (d["broker_time"] >= "2026-01-01")].copy()
        g["r_atr"] = g["future_return"] / g["atr_rel"]
        res = {}
        # SuperTrend direction
        res["st_direction"] = {
            str(int(k)): {"n": int(len(v)), "mean_r_atr": float(v["r_atr"].mean()),
                          "p_up": float((v["direction_class"] == 1).mean()),
                          "p_down": float((v["direction_class"] == -1).mean())}
            for k, v in g.groupby("supertrend_direction")
        }
        # st_distance_atr quintiles
        q = np.quantile(g["st_distance_atr"].dropna(), [0.1, 0.3, 0.5, 0.7, 0.9])
        g["stb"] = pd.cut(g["st_distance_atr"], [-np.inf, *q, np.inf], labels=False)
        res["st_distance_atr"] = {
            str(int(k)): {"n": int(len(v)), "mean_st_dist": float(v["st_distance_atr"].mean()),
                          "mean_r_atr": float(v["r_atr"].mean()),
                          "p_up": float((v["direction_class"] == 1).mean()),
                          "p_down": float((v["direction_class"] == -1).mean())}
            for k, v in g.groupby("stb")
        }
        # log_ret_1 quintiles (mean reversion/momentum)
        q = np.quantile(g["log_ret_1"].dropna(), [0.1, 0.3, 0.5, 0.7, 0.9])
        g["r1b"] = pd.cut(g["log_ret_1"], [-np.inf, *q, np.inf], labels=False)
        res["log_ret_1"] = {
            str(int(k)): {"n": int(len(v)), "mean_ret1": float(v["log_ret_1"].mean()),
                          "mean_r_atr": float(v["r_atr"].mean()),
                          "p_up": float((v["direction_class"] == 1).mean()),
                          "p_down": float((v["direction_class"] == -1).mean())}
            for k, v in g.groupby("r1b")
        }
        # Renyi quintiles direction
        q = np.quantile(g["renyi_norm_w25"].dropna(), [0.2, 0.4, 0.6, 0.8])
        g["hb"] = pd.cut(g["renyi_norm_w25"], [-np.inf, *q, np.inf], labels=False)
        res["renyi_quintiles"] = {
            str(int(k)): {"n": int(len(v)), "mean_renyi": float(v["renyi_norm_w25"].mean()),
                          "mean_absR": float(v["future_abs_return"].mean()),
                          "mean_r_atr": float(v["r_atr"].mean()),
                          "p_up": float((v["direction_class"] == 1).mean()),
                          "p_down": float((v["direction_class"] == -1).mean())}
            for k, v in g.groupby("hb")
        }
        dir_stats[str(h)] = res
    out["direction_conditional"] = dir_stats

    # ---------- 4. residual independence, proper E[y|X] ----------
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    resid = {}
    for h in cfg["horizons"]:
        h = int(h)
        d = rr.attach_features(labels, feat, h)
        splits = rr.make_splits(d, h, cfg)
        y_tr = d.loc[splits["train"], "direction_class"].astype(int).to_numpy()
        model = DirectionModel(kind="hgb", seed=seed).fit(
            d.loc[splits["train"], sets["M1"]].to_numpy(float), y_tr)
        for split in ("validation", "test"):
            X = d.loc[splits[split], sets["M1"]].to_numpy(float)
            p = model.predict_proba(X)
            # class order [-1, 0, 1] -> E[y|X] = p_up - p_down
            ey = p[:, 2] - p[:, 0]
            y = d.loc[splits[split], "direction_class"].astype(float).to_numpy()
            r = y - ey
            row = {"n": int(len(r))}
            for zc in ["renyi_norm_w25", "shannon_norm_w25", "normalized_variance_w25",
                       "st_distance_atr", "ordinal_pattern", "renyi_norm_w200"]:
                z = d.loc[splits[split], zc].to_numpy(float)
                ok = np.isfinite(r) & np.isfinite(z)
                rho, pv = stats.spearmanr(r[ok], z[ok])
                row[zc] = {"spearman": float(rho), "p": float(pv)}
            # magnitude residual: |R| - E[|R|] using ATR-only prediction (linear ratio)
            _ = None
            resid.setdefault(str(h), {})[split] = row
    out["residual_independence"] = resid

    (T / "movement_math.json").write_text(json.dumps(out, indent=2, ensure_ascii=False),
                                          encoding="utf-8")
    print("saved movement_math.json")

    # compact console summary
    print("\n=== scaling median |R|/ATR_rel and /sqrt(h) ===")
    for h, v in scaling.items():
        print(h, {k: (round(x["median"], 4), round(x["c_med_over_sqrt_h"], 4),
                     round(x["spearman_atr_absrel"], 3)) for k, x in v.items()})
    print("\n=== test residual independence (spearman, p) H=1,6,24 ===")
    for h in ("1", "6", "24"):
        row = resid[h]["test"]
        print(h, {k: (round(x["spearman"], 4), f"{x['p']:.2g}") for k, x in row.items() if k != "n"})
    print("\n=== entropy x atr cells H=6 test: mean_ratio by (atr_tercile, renyi_tercile) ===")
    cells = ent_atr["6"]["test"]["cells"]
    for k, v in cells.items():
        print(k, round(v["mean_ratio"], 3), "n", v["n"])
    print("partial", ent_atr["6"]["test"]["partial"])


if __name__ == "__main__":
    main()
