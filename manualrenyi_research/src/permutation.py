"""Блочный permutation test дополнительной зависимости Y от Z при условии X.

Нулевая гипотеза: Y(t,h) не зависит от Z(t) при условии X(t).
Схема:
  1. Обучаем базовую модель на X (M1) и расширенную на X+Z (M3).
  2. Считаем на тесте разность потерь d_t = L(M1)_t - L(M3)_t.
  3. Нулевое распределение: Z блочно циклически сдвигается относительно
     (X,Y) с шагом-блоком и для каждого сдвига переобучаем/оцениваем M3 на
     тех же данных (или используем фиксированные out-of-fold предсказания).
  4. p-value = доля сдвигов с mean(d_perm) >= mean(d_obs).

Это сохраняет автокорреляцию Z и Y и не перемешивает отдельные свечи.
"""
from __future__ import annotations

import numpy as np

from stats_utils import direction_metrics


def cyclic_block_shift(n: int, block: int, shift: int) -> np.ndarray:
    """Индексы для блочного циклического сдвига длины n."""
    block = max(1, int(block))
    # разбиваем на блоки, меняем их порядок циклически
    n_blocks = int(np.ceil(n / float(block)))
    perm_blocks = np.roll(np.arange(n_blocks), shift)
    idx = np.concatenate([np.arange(b * block, min((b + 1) * block, n))
                          for b in perm_blocks])
    return idx[:n]


def block_permutation_pvalue(obs_stat: float,
                             perm_stats: np.ndarray,
                             alternative: str = "greater") -> float:
    perm_stats = np.asarray(perm_stats, float)
    if alternative == "greater":
        return float((1.0 + np.sum(perm_stats >= obs_stat)) / (len(perm_stats) + 1.0))
    if alternative == "less":
        return float((1.0 + np.sum(perm_stats <= obs_stat)) / (len(perm_stats) + 1.0))
    return float((1.0 + np.sum(np.abs(perm_stats) >= abs(obs_stat))) / (len(perm_stats) + 1.0))
