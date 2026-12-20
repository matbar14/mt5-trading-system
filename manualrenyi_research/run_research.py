#!/usr/bin/env python3
"""ManualRenyi Research — полный исследовательский пайплайн.

Запуск:
    python run_research.py [--config config/research.yaml] [--skip-permutation]
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

import numpy as np
import pandas as pd
import yaml

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "src"))

from baselines import (CLASSES, DirectionModel, MagnitudeModel,
                       unconditional_direction_proba)
from bootstrap import block_bootstrap_diff_ci
from costs import executable_returns, net_edge_by_direction
from direction import direction_experiment
from distribution import (TAU_GRID, QuantileDistributionModel, _score,
                          distribution_experiment)
from features import compute_features, model_feature_sets
from labels import compute_labels
from magnitude import QUANTILES, magnitude_experiment
from mt5_import import build_m5
from permutation import block_permutation_pvalue, cyclic_block_shift
from reporting import (direction_table, distribution_table, dump_json,
                       magnitude_table, significance_table, write_markdown_table)
from significance import (block_permutation_m3_vs_m1, direction_m1_m3_significance,
                          multiple_testing_table, residual_independence_test)
from stats_utils import (direction_losses, direction_metrics, holm_adjust,
                         bh_fdr_adjust)
from validation import validate_features, validate_labels
from walk_forward import (chronological_masks, purge_train_mask,
                          walk_forward_folds)


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def load_config(path: Path) -> dict:
    cfg = yaml.safe_load(path.read_text(encoding="utf-8"))
    required = ["symbol", "timeframe", "point", "windows", "horizons", "entropy",
                "original", "labels", "split", "models", "statistics"]
    for k in required:
        if k not in cfg:
            raise ValueError(f"missing config key: {k}")
    if cfg["entropy"]["alpha"] <= 0 or cfg["entropy"]["alpha"] > 2:
        raise ValueError("entropy.alpha out of range")
    for w in cfg["windows"]:
        if int(w) < 6:
            raise ValueError("window must be >= 6")
    for h in cfg["horizons"]:
        if int(h) < 1:
            raise ValueError("horizon must be >= 1")
    return cfg


def ensure_data(cfg: dict) -> tuple[pd.DataFrame, pd.DataFrame]:
    m5_path = ROOT / "data/processed/eurusd_m5.csv"
    feat_path = ROOT / "data/processed/features.csv"
    lab_path = ROOT / "data/labels/labels.csv"
    if not m5_path.exists():
        log("building M5 dataset from M1")
        m1_path = (ROOT / "config" / cfg["source"]["m1_csv"]).resolve()
        build_m5(m1_path, m5_path, ROOT / "reports/tables/data_quality.json")
    m5 = pd.read_csv(m5_path, parse_dates=["broker_time", "timestamp"])
    if not feat_path.exists():
        log("computing features (ORIGINAL + EXPERIMENTAL)")
        feat = compute_features(m5, cfg)
        feat.to_csv(feat_path, index=False)
    else:
        feat = pd.read_csv(feat_path, parse_dates=["broker_time", "timestamp"])
    if not lab_path.exists():
        log("computing labels")
        labels = compute_labels(feat, cfg)
        labels.to_csv(lab_path, index=False)
    else:
        labels = pd.read_csv(lab_path, parse_dates=["timestamp"])
    return feat, labels


def attach_features(labels: pd.DataFrame, feat: pd.DataFrame, horizon: int) -> pd.DataFrame:
    d = labels[labels["horizon"] == horizon].merge(
        feat, on="timestamp", how="left", suffixes=("", "_f"))
    return d


def make_splits(d: pd.DataFrame, horizon: int, cfg: dict) -> dict:
    m = (d["label_complete"] == 1) & d["direction_class"].isin([-1.0, 0.0, 1.0]) \
        & (d["data_quality"] == 1)
    masks = chronological_masks(d["broker_time"], cfg)
    train = purge_train_mask(d["broker_time"], masks["train"] & m.to_numpy(), horizon,
                             cfg["split"]["validation_start"])
    val = masks["validation"] & m.to_numpy()
    test = masks["test"] & m.to_numpy()
    # purge validation -> test
    val = purge_train_mask(d["broker_time"], val, horizon, cfg["split"]["test_start"])
    return {"train": train, "validation": val, "test": test}


def fit_direction_predictions(d: pd.DataFrame, splits: dict, cfg: dict,
                              horizon: int) -> dict:
    """Обучает M0-M3 на train и возвращает предсказания на val и test."""
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    kind = cfg["models"].get("direction_model", "hgb")
    out = {"horizon": horizon, "models": {}}
    y_tr = d.loc[splits["train"], "direction_class"].astype(int).to_numpy()
    p0 = unconditional_direction_proba(y_tr)
    out["M0_prior"] = p0
    for name in ("M1", "M2", "M3"):
        cols = sets[name]
        X_tr = d.loc[splits["train"], cols].to_numpy(float)
        model = DirectionModel(kind=kind, seed=seed).fit(X_tr, y_tr)
        pred = {}
        for split in ("train", "validation", "test"):
            X = d.loc[splits[split], cols].to_numpy(float)
            pred[split] = model.predict_proba(X)
        out["models"][name] = pred
    return out


def evaluate_direction_on_split(d: pd.DataFrame, preds: dict, split: str) -> dict:
    res = {"horizon": preds["horizon"], "split": split, "models": {}}
    mask = None
    y = d.loc[mask, "direction_class"].astype(int).to_numpy() if False else None
    return res


def build_direction_report(d: pd.DataFrame, preds: dict, splits: dict,
                           cfg: dict) -> dict:
    out = {"horizon": preds["horizon"], "n_train": int(splits["train"].sum()),
           "models": {}}
    y_tr = d.loc[splits["train"], "direction_class"].astype(int).to_numpy()
    y_val = d.loc[splits["validation"], "direction_class"].astype(int).to_numpy()
    y_test = d.loc[splits["test"], "direction_class"].astype(int).to_numpy()
    out["n_validation"] = int(len(y_val))
    out["n_test"] = int(len(y_test))
    out["class_prior_train"] = {str(int(c)): float((y_tr == c).mean()) for c in CLASSES}
    p0 = preds["M0_prior"]
    from stats_utils import calibration_curve_bins
    out["models"]["M0_validation"] = direction_metrics(y_val, np.tile(p0, (len(y_val), 1)))
    out["models"]["M0_test"] = direction_metrics(y_test, np.tile(p0, (len(y_test), 1)))
    for name in ("M1", "M2", "M3"):
        mv = direction_metrics(y_val, preds["models"][name]["validation"])
        mv["calibration"] = calibration_curve_bins(y_val, preds["models"][name]["validation"])
        mt = direction_metrics(y_test, preds["models"][name]["test"])
        mt["calibration"] = calibration_curve_bins(y_test, preds["models"][name]["test"])
        out["models"][name + "_validation"] = mv
        out["models"][name + "_test"] = mt
    return out


def magnitude_report(d: pd.DataFrame, splits: dict, cfg: dict, horizon: int) -> dict:
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    res = {"horizon": horizon, "n_train": int(splits["train"].sum()),
           "n_validation": int(splits["validation"].sum()),
           "n_test": int(splits["test"].sum()), "models": {}}
    y_tr = d.loc[splits["train"], "future_abs_return"].to_numpy(float)
    for split in ("validation", "test"):
        y = d.loc[splits[split], "future_abs_return"].to_numpy(float)
        med0 = float(np.median(y_tr)); mean0 = float(np.mean(y_tr))
        from stats_utils import magnitude_metrics, quantile_metrics
        res["models"][f"M0_{split}"] = {
            "median_pred": magnitude_metrics(y, np.full_like(y, med0)),
            "mean_pred": magnitude_metrics(y, np.full_like(y, mean0)),
            "quantiles": {str(q): quantile_metrics(y, np.full_like(y, float(np.quantile(y_tr, q))), q)
                          for q in QUANTILES},
        }
    for name in ("M1", "M2", "M3"):
        cols = sets[name]
        X_tr = d.loc[splits["train"], cols].to_numpy(float)
        mean_model = MagnitudeModel(loss="mean", seed=seed).fit(X_tr, y_tr)
        q_models = {q: MagnitudeModel(loss="quantile", quantile=q, seed=seed).fit(X_tr, y_tr)
                    for q in QUANTILES}
        for split in ("validation", "test"):
            y = d.loc[splits[split], "future_abs_return"].to_numpy(float)
            X = d.loc[splits[split], cols].to_numpy(float)
            entry = {"mean_pred": magnitude_metrics(y, mean_model.predict(X))}
            q_preds = {}
            for q in QUANTILES:
                pq = q_models[q].predict(X)
                q_preds[str(q)] = pq
                entry[f"quantile_{q}"] = quantile_metrics(y, pq, q)
            entry["median_pred"] = magnitude_metrics(y, q_preds["0.5"])
            entry["vol_error"] = {
                "mae_median": entry["median_pred"]["MAE"],
                "spearman_median": entry["median_pred"]["spearman"],
            }
            res["models"][f"{name}_{split}"] = entry
    return res


def distribution_report(d: pd.DataFrame, splits: dict, cfg: dict, horizon: int) -> dict:
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    res = {"horizon": horizon, "n_train": int(splits["train"].sum()),
           "n_validation": int(splits["validation"].sum()),
           "n_test": int(splits["test"].sum()), "models": {}}
    y_tr = d.loc[splits["train"], "future_return"].to_numpy(float)
    q0 = np.quantile(y_tr, TAU_GRID)
    for split in ("validation", "test"):
        y = d.loc[splits[split], "future_return"].to_numpy(float)
        delta = d.loc[splits[split], "label_threshold"].to_numpy(float)
        q0_mat = np.tile(q0, (len(y), 1))
        res["models"][f"M0_{split}"] = _score(q0_mat, TAU_GRID, y, delta)
    for name in ("M1", "M3"):
        cols = sets[name]
        X_tr = d.loc[splits["train"], cols].to_numpy(float)
        model = QuantileDistributionModel(seed=seed).fit(X_tr, y_tr)
        for split in ("validation", "test"):
            y = d.loc[splits[split], "future_return"].to_numpy(float)
            delta = d.loc[splits[split], "label_threshold"].to_numpy(float)
            X = d.loc[splits[split], cols].to_numpy(float)
            q = model.predict_quantiles(X)
            res["models"][f"{name}_{split}"] = _score(q, TAU_GRID, y, delta)
    return res


def significance_report(d: pd.DataFrame, preds: dict, splits: dict, cfg: dict,
                        horizon: int, run_permutation: bool = True) -> dict:
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    out = {"horizon": horizon, "splits": {}}
    max_lag = int(cfg["statistics"].get("dm_max_lag", 24))
    for split in ("validation", "test"):
        y = d.loc[splits[split], "direction_class"].astype(int).to_numpy()
        p1 = preds["models"]["M1"][split]
        p3 = preds["models"]["M3"][split]
        sig = direction_m1_m3_significance(d, y, p1, p3, horizon, cfg, seed=seed)
        # условная проверка независимости: остатки вероятностного прогноза M1
        # и ключевые энтропийные признаки Z
        from sklearn.metrics import log_loss
        # pred prob of realized class -> residual against 0.5? используем Brier residual
        y_idx = np.searchsorted(np.array(CLASSES), y)
        p_true = p1[np.arange(len(y)), y_idx]
        z_cols = ["renyi_norm_w25", "shannon_norm_w25", "normalized_variance_w25",
                  "st_distance_atr", "ordinal_pattern"]
        resid = {}
        for zc in z_cols:
            z = d.loc[splits[split], zc].to_numpy(float)
            r = residual_independence_test(y.astype(float), p_true, z,
                                           block=48, reps=300, seed=seed)
            resid[zc] = r
        sig["residual_independence"] = resid

        if run_permutation and split == "validation":
            cols_m1 = sets["M1"]
            cols_z = sets["M2"]
            data = {
                "X1_tr": d.loc[splits["train"], cols_m1].to_numpy(float),
                "X1_te": d.loc[splits[split], cols_m1].to_numpy(float),
                "Z_tr": d.loc[splits["train"], cols_z].to_numpy(float),
                "Z_te": d.loc[splits[split], cols_z].to_numpy(float),
                "y_tr": d.loc[splits["train"], "direction_class"].astype(int).to_numpy(),
            }
            reps = int(cfg["statistics"].get("permutation_reps", 100))
            sig["block_permutation"] = block_permutation_m3_vs_m1(
                data, y, cols_m1, sets["M3"], cols_z, horizon, cfg,
                block=48, reps=min(reps, 60), seed=seed)
        out["splits"][split] = sig
    return out


def costs_report(d: pd.DataFrame, preds: dict, splits: dict, cfg: dict,
                 horizon: int) -> dict:
    point = float(cfg["point"])
    c = d["close"].to_numpy(float)
    sp = d["spread"].to_numpy(float)
    res = {"horizon": horizon, "splits": {}}
    for split in ("validation", "test"):
        y = d.loc[splits[split], "direction_class"].astype(int).to_numpy()
        fut_ret = d.loc[splits[split], "future_return"].to_numpy(float)
        spread_rel = d.loc[splits[split], "spread_rel"].to_numpy(float) if "spread_rel" in d else d.loc[splits[split], "spread"].to_numpy(float) * point / d.loc[splits[split], "close"].to_numpy(float)
        p1 = preds["models"]["M1"][split]
        p3 = preds["models"]["M3"][split]
        out = {}
        for name, p in (("M1", p1), ("M3", p3)):
            # сигнал: argmax класса != 0; вероятность класса > 0.40
            pred_class = np.array(CLASSES)[np.argmax(p, axis=1)]
            conf = np.max(p, axis=1)
            sig = np.where(conf >= 0.40, pred_class, 0)
            edge = net_edge_by_direction(fut_ret, spread_rel, sig, horizon, point)
            out[name] = edge
        # исполнимая доходность Bid/Ask по сигналу M3
        close_all = d["close"].to_numpy(float)
        half = 0.5 * sp * point
        bid = close_all - half
        ask = close_all + half
        idx = np.where(splits[split])[0]
        pred_class = np.array(CLASSES)[np.argmax(p3, axis=1)]
        conf = np.max(p3, axis=1)
        sig = np.where(conf >= 0.40, pred_class, 0)
        n = len(close_all)
        exec_ret = np.full(n, np.nan)
        if horizon < n:
            long_m = sig == 1
            short_m = sig == -1
            exec_ret[idx[long_m]] = np.log(bid[idx[long_m] + horizon] / ask[idx[long_m]])
            exec_ret[idx[short_m]] = np.log(ask[idx[short_m] + horizon] / bid[idx[short_m]])
        valid = np.isfinite(exec_ret[idx]) & (sig != 0)
        out["executable_m3"] = {
            "n_trades": int(valid.sum()),
            "mean_net_return": float(np.mean(exec_ret[idx][valid])) if valid.any() else np.nan,
            "positive_share": float(np.mean(exec_ret[idx][valid] > 0)) if valid.any() else np.nan,
        }
        res["splits"][split] = out
    return res


def walk_forward_report(feat: pd.DataFrame, labels: pd.DataFrame, cfg: dict) -> dict:
    sets = model_feature_sets(cfg)
    seed = int(cfg["split"]["random_seed"])
    out = {}
    for h in cfg["horizons"]:
        d = attach_features(labels, feat, int(h))
        m = (d["label_complete"] == 1) & d["direction_class"].isin([-1.0, 0.0, 1.0])
        folds = walk_forward_folds(d["broker_time"], cfg, int(h))
        fold_rows = []
        for f in folds:
            tr = np.zeros(len(d), dtype=bool); tr[f["train_idx"]] = True
            te = np.zeros(len(d), dtype=bool); te[f["test_idx"]] = True
            tr &= m.to_numpy(); te &= m.to_numpy()
            if tr.sum() < 500 or te.sum() < 100:
                continue
            y_tr = d.loc[tr, "direction_class"].astype(int).to_numpy()
            y_te = d.loc[te, "direction_class"].astype(int).to_numpy()
            row = {"fold": f["fold"], "test_start": f["test_start"],
                   "test_end": f["test_end"], "n_train": int(tr.sum()),
                   "n_test": int(te.sum())}
            for name in ("M1", "M3"):
                cols = sets[name]
                model = DirectionModel(kind="hgb", seed=seed).fit(
                    d.loc[tr, cols].to_numpy(float), y_tr)
                p = model.predict_proba(d.loc[te, cols].to_numpy(float))
                met = direction_metrics(y_te, p)
                row[f"{name}_log_loss"] = met["log_loss"]
                row[f"{name}_mcc"] = met["mcc"]
            fold_rows.append(row)
        out[int(h)] = fold_rows
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=str(ROOT / "config/research.yaml"))
    ap.add_argument("--skip-permutation", action="store_true")
    ap.add_argument("--skip-walk-forward", action="store_true")
    args = ap.parse_args()
    cfg = load_config(Path(args.config))
    tables = ROOT / "reports/tables"
    final = ROOT / "reports/final"
    tables.mkdir(parents=True, exist_ok=True)
    final.mkdir(parents=True, exist_ok=True)

    feat, labels = ensure_data(cfg)
    log(f"features={feat.shape} labels={labels.shape}")

    # ---- data quality ----
    dq = {
        "features": validate_features(feat, cfg),
        "labels": validate_labels(labels, cfg),
    }
    dump_json(dq, tables / "data_quality.json")

    direction_results = []
    magnitude_results = []
    distribution_results = []
    significance_results = []
    costs_results = []
    regime_results = []

    for h in cfg["horizons"]:
        h = int(h)
        log(f"=== horizon {h} ===")
        d = attach_features(labels, feat, h)
        splits = make_splits(d, h, cfg)

        # ---- direction ----
        t0 = time.time()
        preds = fit_direction_predictions(d, splits, cfg, h)
        dir_rep = build_direction_report(d, preds, splits, cfg)
        direction_results.append(dir_rep)
        log(f"direction done {time.time()-t0:.1f}s "
            f"M1={dir_rep['models']['M1_validation']['log_loss']:.5f} "
            f"M3={dir_rep['models']['M3_validation']['log_loss']:.5f}")

        # ---- magnitude ----
        t0 = time.time()
        mag_rep = magnitude_report(d, splits, cfg, h)
        magnitude_results.append(mag_rep)
        log(f"magnitude done {time.time()-t0:.1f}s "
            f"M1 MAE={mag_rep['models']['M1_validation']['median_pred']['MAE']:.7f}")

        # ---- distribution ----
        t0 = time.time()
        dist_rep = distribution_report(d, splits, cfg, h)
        distribution_results.append(dist_rep)
        log(f"distribution done {time.time()-t0:.1f}s "
            f"M1 CRPS={dist_rep['models']['M1_validation']['CRPS']:.7f} "
            f"M3 CRPS={dist_rep['models']['M3_validation']['CRPS']:.7f}")

        # ---- significance ----
        t0 = time.time()
        sig_rep = significance_report(d, preds, splits, cfg, h,
                                      run_permutation=not args.skip_permutation)
        significance_results.append(sig_rep)
        log(f"significance done {time.time()-t0:.1f}s")

        # ---- costs ----
        costs_results.append(costs_report(d, preds, splits, cfg, h))

        # ---- regimes ----
        if cfg["models"].get("regimes", True):
            from regimes import regime_report
            regime_results.append(regime_report(d, splits, cfg, h))

    # ---- multiple testing across horizons (validation DM log_loss & brier) ----
    dm_rows = []
    for sr in significance_results:
        h = sr["horizon"]
        for split in ("validation", "test"):
            for metric in ("log_loss", "brier"):
                m = sr["splits"][split]["metrics"][metric]
                dm = m["dm"]
                dm_rows.append({"horizon": h, "split": split, "metric": metric,
                                "dm_stat": dm["dm_stat"], "p_two_sided": dm["p_two_sided"],
                                "mean_diff": dm["mean_diff"],
                                "mean_loss_m1": m["mean_loss_m1"],
                                "mean_loss_m3": m["mean_loss_m3"]})
    for split in ("validation", "test"):
        for metric in ("log_loss", "brier"):
            idx = [i for i, r in enumerate(dm_rows)
                   if r["split"] == split and r["metric"] == metric]
            ps = [dm_rows[i]["p_two_sided"] for i in idx]
            holm = holm_adjust(ps)
            bh = bh_fdr_adjust(ps)
            for j, i in enumerate(idx):
                dm_rows[i]["p_holm"] = holm[j]
                dm_rows[i]["p_bh_fdr"] = bh[j]
    dump_json(dm_rows, tables / "significance_multiple_testing.json")

    # ---- walk-forward ----
    wf = {}
    if not args.skip_walk_forward:
        t0 = time.time()
        wf = walk_forward_report(feat, labels, cfg)
        dump_json(wf, tables / "walk_forward.json")
        log(f"walk-forward done {time.time()-t0:.1f}s")

    # ---- save detailed reports ----
    dump_json(direction_results, tables / "direction_results.json")
    dump_json(magnitude_results, tables / "magnitude_results.json")
    dump_json(distribution_results, tables / "distribution_results.json")
    dump_json(significance_results, tables / "significance_results.json")
    dump_json(costs_results, tables / "costs_results.json")
    dump_json(regime_results, tables / "regimes_results.json")

    # ---- markdown tables ----
    write_markdown_table(direction_table(direction_results),
                         tables / "direction_summary.md", "Direction prediction")
    write_markdown_table(magnitude_table(magnitude_results),
                         tables / "magnitude_summary.md", "Magnitude prediction")
    write_markdown_table(distribution_table(distribution_results),
                         tables / "distribution_summary.md", "Conditional distribution")
    write_markdown_table(pd.DataFrame(dm_rows),
                         tables / "significance_summary.md", "Statistical significance")
    log("reports written")


if __name__ == "__main__":
    main()
