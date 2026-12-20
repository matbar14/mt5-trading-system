import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

import pytest
import numpy as np


@pytest.fixture(scope="session")
def cfg():
    import yaml
    return yaml.safe_load((ROOT / "config/research.yaml").read_text(encoding="utf-8"))


@pytest.fixture(scope="session")
def m5_small():
    import pandas as pd
    p = ROOT / "data/processed/eurusd_m5.csv"
    if p.exists():
        df = pd.read_csv(p, parse_dates=["broker_time", "timestamp"])
        return df.iloc[:6000].reset_index(drop=True)
    rng = np.random.default_rng(0)
    n = 1500
    t = pd.date_range("2024-01-01", periods=n, freq="5min")
    c = 1.10 + np.cumsum(rng.normal(0, 1e-4, n))
    o = np.r_[c[0], c[:-1]]
    h = np.maximum(o, c) + np.abs(rng.normal(0, 5e-5, n))
    l = np.minimum(o, c) - np.abs(rng.normal(0, 5e-5, n))
    return pd.DataFrame({
        "timestamp": t, "broker_time": t, "open": o, "high": h, "low": l, "close": c,
        "tick_volume": rng.integers(1, 200, n), "spread_points": rng.integers(4, 20, n),
        "n_m1": np.full(n, 5),
    })
