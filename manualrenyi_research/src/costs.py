"""Транзакционные издержки: mid-price и исполнимая доходность Bid/Ask."""
from __future__ import annotations

import numpy as np


def executable_returns(close: np.ndarray, spread_points: np.ndarray,
                       horizon: int, point: float,
                       long: bool) -> np.ndarray:
    """Исполнимая доходность бара t -> t+h (MtM-модель 1:1 с ТЗ).

    MtM-реализация стратегии, открываемой на t и закрываемой на t+h:
      * вход по цене, инверсной к входной стороне: long -> Ask(t), short -> Bid(t);
      * выход по противоположной стороне: long -> Bid(t+h), short -> Ask(t+h);
      * для унификации используется относительный доход цены:
        long  : ln((Bid_{t+h}) / Ask_t)
        short : ln(Ask_{t+h} / Bid_t)
    где Ask = Close + spread*point/2, Bid = Close - spread*point/2 (Close — mid
    в модели, если спред положительный; при необходимости добавлен полный спред).
    """
    c = np.asarray(close, float)
    sp = np.asarray(spread_points, float) * point
    half = 0.5 * sp
    bid = c - half
    ask = c + half
    n = len(c)
    out = np.full(n, np.nan)
    if horizon >= n:
        return out
    if long:
        out[: n - horizon] = np.log(bid[horizon:] / ask[: n - horizon])
    else:
        out[: n - horizon] = np.log(ask[horizon:] / bid[: n - horizon])
    return out


def net_edge_by_direction(future_return: np.ndarray, spread_rel: np.ndarray,
                          direction: np.ndarray, horizon: int,
                          point: float) -> dict:
    """Проверка экономического преимущества: gross vs net доходность.

    future_return — лог-доходность mid close-to-close R(t,h).
    Издержки round-trip: полный спред (в единицах лог-доходности) + проскальзывание.
    """
    r = np.asarray(future_return, float)
    d = np.asarray(direction, float)
    sp = np.asarray(spread_rel, float)
    ok = np.isfinite(r) & np.isfinite(d) & (d != 0) & np.isfinite(sp)
    signed = np.where(ok, d * r, np.nan)
    cost = np.where(ok, sp, np.nan)
    net = signed - cost
    return {
        "n_trades": int(ok.sum()),
        "gross_mean": float(np.nanmean(signed)) if ok.any() else np.nan,
        "cost_mean": float(np.nanmean(cost)) if ok.any() else np.nan,
        "net_mean": float(np.nanmean(net)) if ok.any() else np.nan,
        "net_positive_share": float(np.nanmean(net > 0)) if ok.any() else np.nan,
    }
