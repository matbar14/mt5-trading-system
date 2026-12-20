import numpy as np
import pandas as pd

import features as F
import labels as L


def test_labels_future_return_formula(cfg, m5_small):
    df = m5_small
    out = F.compute_features(df, cfg)
    lab = L.compute_labels(out, cfg)
    for h in cfg["horizons"]:
        g = lab[(lab["horizon"] == h) & (lab["label_complete"] == 1)]
        k = g.index[0]
        c = out["close"].to_numpy()
        idx = int(g.loc[k, "timestamp"] == out["timestamp"]) if False else None
        expected = np.log(c[h] / c[0])
        assert g.loc[k, "future_return"] == np.float64(expected) or abs(g.loc[k, "future_return"] - np.log(c[h] / c[0])) < 1e-12


def test_direction_classes_partition(cfg, m5_small):
    out = F.compute_features(m5_small, cfg)
    lab = L.compute_labels(out, cfg)
    g = lab[(lab["horizon"] == 3) & (lab["label_complete"] == 1)]
    r = g["future_return"].to_numpy()
    d = g["label_threshold"].to_numpy()
    cls = g["direction_class"].to_numpy()
    assert np.all(cls[r > d] == 1)
    assert np.all(cls[r < -d] == -1)
    assert np.all(cls[(r >= -d) & (r <= d)] == 0)


def test_one_label_per_timestamp_horizon(cfg, m5_small):
    out = F.compute_features(m5_small, cfg)
    lab = L.compute_labels(out, cfg)
    dup = lab.duplicated(subset=["timestamp", "horizon"]).sum()
    assert dup == 0


def test_labels_only_complete_when_future_exists(cfg, m5_small):
    out = F.compute_features(m5_small, cfg)
    lab = L.compute_labels(out, cfg)
    last_ts = out["timestamp"].iloc[-1]
    g = lab[(lab["timestamp"] == last_ts) & (lab["horizon"] == 1)]
    assert g["label_complete"].iloc[0] == 0
    assert np.isnan(g["future_return"].iloc[0])
