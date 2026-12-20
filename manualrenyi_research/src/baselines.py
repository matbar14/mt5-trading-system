"""Контрольные модели и вероятностные предсказания."""
from __future__ import annotations

import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingClassifier, HistGradientBoostingRegressor
from sklearn.linear_model import LogisticRegression
from sklearn.preprocessing import StandardScaler

CLASSES = (-1, 0, 1)


def _class_indices(y: np.ndarray) -> np.ndarray:
    return np.searchsorted(np.asarray(CLASSES), y)


class DirectionModel:
    """Многоклассовая модель направления с вероятностями всех трёх классов."""

    def __init__(self, kind: str = "hgb", seed: int = 42, n_jobs: int = 2):
        self.kind = kind
        self.seed = seed
        self.n_jobs = n_jobs
        self.model = None
        self.scaler = None

    def fit(self, X: np.ndarray, y: np.ndarray) -> "DirectionModel":
        X = np.asarray(X, dtype=np.float64)
        y = np.asarray(y, dtype=int)
        if self.kind == "logistic":
            self.scaler = StandardScaler()
            Xs = np.nan_to_num(self.scaler.fit_transform(X), nan=0.0)
            self.model = LogisticRegression(max_iter=300, solver="lbfgs",
                                            random_state=self.seed)
            self.model.fit(Xs, y)
        else:
            self.model = HistGradientBoostingClassifier(
                max_iter=120, max_depth=4, learning_rate=0.05,
                min_samples_leaf=200, l2_regularization=1.0,
                random_state=self.seed,
            )
            self.model.fit(X, y)
        return self

    def predict_proba(self, X: np.ndarray) -> np.ndarray:
        X = np.asarray(X, dtype=np.float64)
        if self.kind == "logistic":
            Xs = np.nan_to_num(self.scaler.transform(X), nan=0.0)
            p = self.model.predict_proba(Xs)
        else:
            p = self.model.predict_proba(X)
        out = np.full((len(X), 3), 1e-9, dtype=np.float64)
        for j, c in enumerate(self.model.classes_):
            idx = CLASSES.index(int(c))
            out[:, idx] = p[:, j]
        out /= out.sum(axis=1, keepdims=True)
        return out


class MagnitudeModel:
    """Модель условного среднего / квантиля A(t,h)."""

    def __init__(self, loss: str = "absolute_error", quantile: float = 0.5,
                 seed: int = 42):
        self.loss = loss
        self.quantile = quantile
        self.seed = seed
        self.model = None

    def fit(self, X: np.ndarray, y: np.ndarray) -> "MagnitudeModel":
        if self.loss == "mean":
            self.model = HistGradientBoostingRegressor(
                loss="squared_error", max_iter=120, max_depth=4,
                learning_rate=0.05, min_samples_leaf=200,
                l2_regularization=1.0, random_state=self.seed,
            )
        else:
            self.model = HistGradientBoostingRegressor(
                loss="quantile", quantile=self.quantile, max_iter=120,
                max_depth=4, learning_rate=0.05, min_samples_leaf=200,
                l2_regularization=1.0, random_state=self.seed,
            )
        self.model.fit(np.asarray(X, dtype=np.float64), np.asarray(y, dtype=np.float64))
        return self

    def predict(self, X: np.ndarray) -> np.ndarray:
        return self.model.predict(np.asarray(X, dtype=np.float64))


def unconditional_direction_proba(y_train: np.ndarray) -> np.ndarray:
    counts = np.array([(y_train == c).sum() for c in CLASSES], dtype=float)
    return counts / counts.sum()


def unconditional_quantile(y_train: np.ndarray, q: float) -> float:
    return float(np.quantile(y_train, q))
