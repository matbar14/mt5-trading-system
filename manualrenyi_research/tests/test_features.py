import numpy as np
import pandas as pd

import features as F
from entropy import original_pass


def test_feature_frame_columns_and_shapes(cfg, m5_small):
    cfg2 = dict(cfg)
    cfg2["windows"] = [25, 50, 100, 200]
    df = m5_small
    out = F.compute_features(df, cfg2)
    assert len(out) == len(df)
    for w in [25, 50, 100, 200]:
        for col in (f"renyi_w{w}", f"shannon_w{w}", f"normalized_variance_w{w}",
                    f"renyi_smooth_w{w}", f"shannon_smooth_w{w}"):
            assert col in out.columns
    assert "atr_percentile_2016" in out.columns
    assert "st_distance_atr" in out.columns
    assert out["renyi_w25"].dropna().between(0, 1 + 1e-9).all()
    assert out["supertrend_direction"].dropna().isin([-1, 1]).all()


def test_feature_sets_exist(cfg, m5_small):
    out = F.compute_features(m5_small, cfg)
    sets = F.model_feature_sets(cfg)
    for name, cols in sets.items():
        missing = [c for c in cols if c not in out.columns]
        assert not missing, f"{name} missing {missing}"
    assert len(sets["M3"]) == len(sets["M1"]) + len(sets["M2"])


def test_rolling_percentile_causal():
    x = np.arange(50, dtype=float)
    p = F._rolling_percentile_bins(x, 10)
    assert np.isnan(p[:9]).all()
    # в окне [0..9] текущее значение 9 — максимум -> percentile 0.95 (mid-rank)
    assert p[9] == np.float64(0.95)


def test_entropy_all_windows_on_same_bar(cfg, m5_small):
    out = F.compute_features(m5_small, cfg)
    # на последнем баре все окна должны быть не-NaN
    i = len(out) - 1
    for w in cfg["windows"]:
        assert np.isfinite(out.loc[i, f"renyi_w{w}"])
        assert np.isfinite(out.loc[i, f"normalized_variance_w{w}"])
