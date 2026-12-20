"""Блочный бутстрэп (moving block bootstrap) для зависимых временных рядов.

Реализован через префиксные суммы блочных средних: O(n_blocks) на реплику.
"""
from __future__ import annotations

import numpy as np


def block_sums(x: np.ndarray, block: int) -> tuple[np.ndarray, int]:
    """Суммы всех движущихся блоков длины block (до n-block+1 штук)."""
    x = np.asarray(x, dtype=np.float64)
    c = np.concatenate([[0.0], np.cumsum(x)])
    return c[block:] - c[:-block], block


def moving_block_mean(x: np.ndarray, block: int, reps: int,
                      rng: np.random.Generator) -> np.ndarray:
    """Быстрая moving-block bootstrap выборка средних длины len(x)."""
    x = np.asarray(x, dtype=np.float64)
    n = len(x)
    block = max(1, min(int(block), n))
    sums, b = block_sums(x, block)
    n_blocks_total = len(sums)
    n_draw = int(np.ceil(n / float(b)))
    out = np.empty(reps)
    for r in range(reps):
        starts = rng.integers(0, n_blocks_total, size=n_draw)
        # среднее по блокам (каждый блок длины b), а не сумма/n
        out[r] = np.sum(sums[starts]) / float(n_draw * b)
    return out


def block_bootstrap_mean_ci(x: np.ndarray, block: int = 24, reps: int = 1000,
                            seed: int = 42, alpha: float = 0.05) -> dict:
    x = np.asarray(x, dtype=float)
    n = len(x)
    if n < 2:
        return {"mean": float(np.mean(x)) if n else np.nan, "ci_lo": np.nan,
                "ci_hi": np.nan, "se": np.nan, "reps": 0}
    rng = np.random.default_rng(seed)
    means = moving_block_mean(x, block, reps, rng)
    lo, hi = np.quantile(means, [alpha / 2.0, 1.0 - alpha / 2.0])
    return {"mean": float(np.mean(x)), "se": float(np.std(means, ddof=1)),
            "ci_lo": float(lo), "ci_hi": float(hi), "reps": int(reps),
            "block": int(block)}


def block_bootstrap_diff_ci(a: np.ndarray, b: np.ndarray, block: int = 24,
                            reps: int = 1000, seed: int = 42,
                            alpha: float = 0.05) -> dict:
    """Блочный бутстрэп разности mean(a)-mean(b) с общими индексами блоков."""
    a = np.asarray(a, float)
    b = np.asarray(b, float)
    d = a - b
    n = len(d)
    if n < 2:
        return {"diff": np.nan, "ci_lo": np.nan, "ci_hi": np.nan, "p_two_sided": np.nan}
    rng = np.random.default_rng(seed)
    diffs = moving_block_mean(d, block, reps, rng)
    lo, hi = np.quantile(diffs, [alpha / 2.0, 1.0 - alpha / 2.0])
    centered = diffs - np.mean(diffs)
    p = float((1.0 + np.sum(np.abs(centered) >= abs(np.mean(d)))) / (reps + 1.0))
    return {"diff": float(np.mean(d)), "se": float(np.std(diffs, ddof=1)),
            "ci_lo": float(lo), "ci_hi": float(hi), "p_two_sided": p,
            "block": int(block), "reps": int(reps)}


def block_bootstrap_mean(x: np.ndarray, block: int, reps: int,
                         seed: int = 42) -> np.ndarray:
    rng = np.random.default_rng(seed)
    return moving_block_mean(x, block, reps, rng)
