import numpy as np
import pytest

import entropy as E


def test_pattern_codes_equal_closes():
    # a==b==c -> 0
    assert E.pattern_code(1.0, 1.0, 1.0) == 0
    # a==b>c -> 4
    assert E.pattern_code(1.0, 1.0, 0.5) == 4
    # a>b==c -> 3
    assert E.pattern_code(1.0, 0.5, 0.5) == 3
    # a<=b, b>c, a<=c -> 1
    assert E.pattern_code(1.0, 2.0, 1.5) == 1
    # a>b, a<=c -> 2
    assert E.pattern_code(1.0, 0.5, 2.0) == 2
    # strictly descending -> 5
    assert E.pattern_code(3.0, 2.0, 1.0) == 5


def test_vectorized_patterns_match_scalar():
    rng = np.random.default_rng(1)
    c = np.round(1.1 + np.cumsum(rng.normal(0, 1e-4, 500)), 5)
    v = E.patterns_from_close(c)
    s = [E.pattern_code(c[k], c[k + 1], c[k + 2]) for k in range(len(c) - 2)]
    assert v.tolist() == s


def test_renyi_shannon_uniform_and_degenerate():
    counts = np.array([10, 10, 10, 10, 10, 10])
    r, s = E.renyi_shannon_from_counts(counts, 0.5)
    assert r == pytest.approx(1.0, abs=1e-12)
    assert s == pytest.approx(1.0, abs=1e-12)
    counts = np.array([60, 0, 0, 0, 0, 0])
    r, s = E.renyi_shannon_from_counts(counts, 0.5)
    assert r == pytest.approx(0.0, abs=1e-12)
    assert s == pytest.approx(0.0, abs=1e-12)


def test_renyi_alpha_one_equals_shannon():
    counts = np.array([5, 3, 2, 1, 0, 1])
    r, s = E.renyi_shannon_from_counts(counts, 1.0)
    assert r == pytest.approx(s, abs=1e-12)


def test_dirichlet_smoothing_reduces_concentration():
    counts = np.array([23, 0, 0, 0, 0, 0])
    r0, s0 = E.renyi_shannon_from_counts(counts, 0.5)
    rs, ss = E.renyi_shannon_smoothed(counts, 0.5, 0.5)
    assert r0 == pytest.approx(0.0, abs=1e-12)
    assert rs > r0 and ss > s0
    assert 0.0 <= rs <= 1.0 and 0.0 <= ss <= 1.0


def test_calc_norm_var_matches_reference_formula():
    rng = np.random.default_rng(2)
    c = 1.1 + np.cumsum(rng.normal(0, 1e-4, 100))
    atr = np.full(100, 1e-4)
    end, win = 60, 25
    ks = np.arange(end - (win - 1) + 1, end + 1)
    z = (c[ks] - c[ks - 1]) / atr[ks]
    mu = z.mean()
    expected = np.mean((z - mu) ** 2)
    assert E.calc_norm_var_window(c, atr, end, win, 1e-5) == pytest.approx(expected)


def test_wilder_atr_warmup_and_recursion():
    h = np.array([10.0, 11.0, 12.0, 13.0, 14.0])
    l = np.array([9.0, 9.5, 10.0, 11.0, 12.0])
    c = np.array([9.5, 10.5, 11.5, 12.5, 13.5])
    o = np.array([9.2, 9.5, 10.5, 11.5, 12.5])
    atr = E.wilder_atr_scalar(h, l, c, o, 3)
    tr = [1.0, max(1.5, 0.5, 0.0), max(2.0, 1.0, 0.5), 2.0, 2.0]
    assert atr[0] == pytest.approx(tr[0])
    assert atr[1] == pytest.approx((tr[0] + tr[1]) / 2)
    assert atr[2] == pytest.approx((tr[0] + tr[1] + tr[2]) / 3)
    assert atr[3] == pytest.approx((atr[2] * 2 + tr[3]) / 3)
    assert atr[4] == pytest.approx((atr[3] * 2 + tr[4]) / 3)


def test_supertrend_matches_reference_on_random():
    rng = np.random.default_rng(3)
    n = 200
    c = 1.1 + np.cumsum(rng.normal(0, 1e-4, n))
    h = c + np.abs(rng.normal(0, 5e-5, n))
    l = c - np.abs(rng.normal(0, 5e-5, n))
    o = np.r_[c[0], c[:-1]]
    atr = E.wilder_atr_scalar(h, l, c, o, 14)
    dir1, val1 = E.supertrend_scalar(h, l, c, atr, 4.5, 14)
    # explicit reference loop
    upper = lower = 0.0
    d = 1
    for i in range(n):
        hl = 0.5 * (h[i] + l[i])
        ru, rl = hl + 4.5 * atr[i], hl - 4.5 * atr[i]
        if i < 14:
            upper, lower = ru, rl
            d = 1 if c[i] >= hl else -1
        else:
            pu, pl, pd = upper, lower, d
            upper = min(ru, pu) if c[i - 1] <= pu else ru
            lower = max(rl, pl) if c[i - 1] >= pl else rl
            if pd == 1 and c[i] < lower: d = -1
            elif pd == -1 and c[i] > upper: d = 1
        assert dir1[i] == d
        assert val1[i] == pytest.approx(lower if d > 0 else upper)
