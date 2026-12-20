"""Хронологическое разделение данных, purging/embargo и walk-forward."""
from __future__ import annotations

import numpy as np
import pandas as pd


def chronological_masks(broker_time: pd.Series, cfg: dict,
                        embargo_bars: int | None = None) -> dict:
    """Маски train/validation/test по датам из research.yaml.

    Между соседними периодами добавляется embargo (и purge по горизонту
    выполняет вызывающий код: train-строки с t+h, залезающим в test, удаляются).
    """
    sp = cfg["split"]
    t = pd.to_datetime(broker_time)
    train = (t >= pd.Timestamp(sp["train_start"])) & (t <= pd.Timestamp(sp["train_end"]))
    val = (t >= pd.Timestamp(sp["validation_start"])) & (t <= pd.Timestamp(sp["validation_end"]))
    test = (t >= pd.Timestamp(sp["test_start"])) & (t <= pd.Timestamp(sp["test_end"]))
    out = {"train": train.to_numpy(), "validation": val.to_numpy(), "test": test.to_numpy()}

    if embargo_bars and embargo_bars > 0:
        # сдвиг границы вперёд для val/test
        idx = np.arange(len(t))
        for name, start_col, end_prev in (
            ("validation", "validation_start", "train"),
            ("test", "test_start", "validation"),
        ):
            start_ts = pd.Timestamp(sp[start_col])
            start_pos = int(np.searchsorted(t.to_numpy(), start_ts.to_numpy()))
            begin = max(0, start_pos - int(embargo_bars))
            for k in ("train", "validation", "test"):
                pass
            out[name] = out[name].copy()
            out[name][begin:start_pos] = False
        # train: обрезаем последние embargo баров перед validation_start
        start_ts = pd.Timestamp(sp["validation_start"])
        pos = int(np.searchsorted(t.to_numpy(), start_ts.to_numpy()))
        out["train"] = out["train"].copy()
        out["train"][max(0, pos - int(embargo_bars)):pos] = False
    return out


def purge_train_mask(times: pd.Series, train_mask: np.ndarray,
                     horizon: int, boundary_ts: str) -> np.ndarray:
    """Удаляет из train наблюдения, чей горизонт t+h заходит за boundary_ts."""
    t = pd.to_datetime(times).to_numpy()
    horizon_ns = np.timedelta64(int(horizon) * 5, "m")
    boundary = np.datetime64(pd.Timestamp(boundary_ts))
    ok = train_mask.copy()
    ok[ok] &= (t[ok] + horizon_ns) <= boundary
    return ok


def walk_forward_folds(times: pd.Series, cfg: dict, horizon: int) -> list[dict]:
    """Скользящие фолды внутри train/validation: расширяющееся окно.

    Возвращает список {train_idx, test_idx, fold}. Каждый фолд обучается на
    всём прошлом и тестируется на следующем блоке из `step_bars`.
    """
    t = pd.to_datetime(times).to_numpy()
    sp = cfg["split"]
    wf = cfg.get("walk_forward", {})
    n_folds = int(wf.get("n_folds", 4))
    min_train_days = int(wf.get("min_train_days", 180))
    step_days = int(wf.get("step_days", 120))
    start = np.datetime64(pd.Timestamp(sp["train_start"]))
    end = np.datetime64(pd.Timestamp(sp["test_end"]))
    folds = []
    cur = start + np.timedelta64(min_train_days, "D")
    fold = 0
    embargo = int(sp.get("embargo_bars", 24)) + int(horizon)
    while cur < end and fold < n_folds:
        nxt = min(cur + np.timedelta64(step_days, "D"), end)
        tr = (t >= start) & ((t + np.timedelta64(int(horizon) * 5, "m")) <= cur - np.timedelta64(embargo * 5, "m"))
        te = (t >= cur) & (t < nxt)
        if tr.sum() > 1000 and te.sum() > 100:
            folds.append({"train_idx": np.where(tr)[0], "test_idx": np.where(te)[0],
                          "fold": fold, "train_start": str(start), "test_start": str(cur),
                          "test_end": str(min(nxt, end))})
            fold += 1
        cur = nxt
    return folds
