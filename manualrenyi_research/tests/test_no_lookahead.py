"""Обязательный тест No-Lookahead из ТЗ (раздел 19).

Для выбранного timestamp изменяем все данные после него. Признаки на этом
timestamp должны остаться абсолютно неизменными.
"""
import numpy as np
import pandas as pd

import features as F


def test_no_lookahead_future_perturbation(cfg, m5_small):
    df = m5_small.iloc[:2500].reset_index(drop=True)
    cut = 1500
    out1 = F.compute_features(df, cfg)
    df2 = df.copy()
    rng = np.random.default_rng(7)
    for col in ("open", "high", "low", "close"):
        df2.loc[cut + 1:, col] = df2.loc[cut + 1:, col] * (1.0 + rng.normal(0, 0.003, len(df2) - cut - 1))
    df2.loc[cut + 1:, "high"] = np.maximum(df2.loc[cut + 1:, "high"], df2.loc[cut + 1:, "close"])
    df2.loc[cut + 1:, "low"] = np.minimum(df2.loc[cut + 1:, "low"], df2.loc[cut + 1:, "close"])
    out2 = F.compute_features(df2, cfg)
    cols = [c for c in out1.columns if c not in ("timestamp", "broker_time", "symbol", "timeframe")]
    a = out1.loc[cut, cols].to_numpy(float)
    b = out2.loc[cut, cols].to_numpy(float)
    np.testing.assert_array_equal(np.nan_to_num(a, nan=-999.0), np.nan_to_num(b, nan=-999.0))


def test_no_lookahead_all_bars_before_cut(cfg, m5_small):
    df = m5_small.iloc[:1800].reset_index(drop=True)
    cut = 1200
    out1 = F.compute_features(df, cfg)
    df2 = df.copy()
    df2.loc[cut + 1:, ["open", "high", "low", "close"]] *= 1.05
    out2 = F.compute_features(df2, cfg)
    cols = ["atr", "renyi_w25", "shannon_w25", "normalized_variance_w25",
            "supertrend_direction", "atr_percentile_2016"]
    np.testing.assert_allclose(
        out1.loc[:cut, cols].to_numpy(float),
        out2.loc[:cut, cols].to_numpy(float),
        equal_nan=True, rtol=0, atol=0,
    )
