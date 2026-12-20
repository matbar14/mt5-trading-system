import numpy as np
import pytest

import stats_utils as S
import bootstrap as B
import permutation as P
import walk_forward as W
import pandas as pd


def test_direction_metrics_perfect_prediction():
    y = np.array([-1, 0, 1, 1, 0, -1])
    proba = np.eye(3)[np.searchsorted([-1, 0, 1], y)]
    m = S.direction_metrics(y, proba)
    assert m["log_loss"] == pytest.approx(0.0, abs=1e-9)
    assert m["brier_score"] == pytest.approx(0.0, abs=1e-9)
    assert m["balanced_accuracy"] == pytest.approx(1.0)
    assert m["mcc"] == pytest.approx(1.0)


def test_direction_metrics_brier_definition():
    y = np.array([1, 1])
    p = np.array([[0.5, 0.5, 0.0], [0.5, 0.5, 0.0]])
    m = S.direction_metrics(y, p)
    # one-hot [-1,0,1]: class 1 -> [0,0,1]; squared distances 0.25+0.25+1=1.5 per obs
    assert m["brier_score"] == pytest.approx(1.5)
    assert m["brier_score_per_class"] == pytest.approx(0.5)


def test_dm_zero_when_equal_losses():
    rng = np.random.default_rng(0)
    x = rng.normal(size=1000)
    dm = S.diebold_mariano(x, x, max_lag=10)
    assert dm["dm_stat"] == 0.0 or np.isnan(dm["dm_stat"]) or abs(dm["dm_stat"]) < 1e-9


def test_dm_detects_shift():
    rng = np.random.default_rng(1)
    a = rng.normal(0, 1, 2000) + 0.5
    b = rng.normal(0, 1, 2000)
    dm = S.diebold_mariano(a, b, max_lag=10)
    assert dm["dm_stat"] > 3
    assert dm["p_one_sided_b_better"] < 0.01


def test_holm_and_bh_monotone():
    p = [0.01, 0.04, 0.03, 0.5]
    h = S.holm_adjust(p)
    b = S.bh_fdr_adjust(p)
    assert all(0 <= v <= 1 for v in h + b)
    assert h[0] == pytest.approx(0.04)
    assert b[0] <= b[2] <= b[3]
    # BH sorted: 0.01*4=0.04; 0.03*4/2=0.06; 0.04*4/3=0.0533; 0.5*4/4=0.5
    assert b[0] == pytest.approx(0.04)
    assert b[1] == pytest.approx(0.0533333333, abs=1e-6)
    assert b[2] == pytest.approx(0.0533333333, abs=1e-6)


def test_block_bootstrap_ci_covers_mean():
    rng = np.random.default_rng(42)
    x = rng.normal(-1e-4, 1e-3, 10000)
    res = B.block_bootstrap_mean_ci(x, block=24, reps=500, seed=1)
    assert res["ci_lo"] < x.mean() < res["ci_hi"]


def test_block_bootstrap_fast_matches_mean():
    rng = np.random.default_rng(5)
    x = rng.normal(0.2, 1.0, 5000)
    means = B.moving_block_mean(x, 20, 300, np.random.default_rng(6))
    assert abs(means.mean() - x.mean()) < 0.03


def test_pinball_loss_definition():
    y = np.array([1.0, -1.0])
    q = np.array([0.0, 0.0])
    loss = S.pinball_loss(y, q, 0.9)
    assert loss[0] == pytest.approx(0.9)
    assert loss[1] == pytest.approx(0.1)


def test_pit_uniform_for_true_quantiles():
    rng = np.random.default_rng(0)
    y = rng.normal(size=20000)
    taus = np.linspace(0.05, 0.95, 19)
    from scipy.stats import norm
    q = np.tile(norm.ppf(taus), (len(y), 1))
    pit = S.pit_values(y, q, taus)
    assert abs(pit.mean() - 0.5) < 0.02


def test_cyclic_block_shift_preserves_values():
    n = 10
    idx = P.cyclic_block_shift(n, 3, 3)
    assert sorted(idx.tolist()) == list(range(n))


def test_purge_removes_horizon_overlap():
    t = pd.date_range("2024-12-01", periods=200, freq="5min")
    mask = np.ones(len(t), dtype=bool)
    boundary = "2024-12-02 00:00:00"
    purged = W.purge_train_mask(pd.Series(t), mask, 24, boundary)
    t_ok = t[purged]
    assert ((t_ok + pd.Timedelta(minutes=24 * 5)) <= pd.Timestamp(boundary)).all()
