# Отчёт о совпадении ORIGINAL с исходным советником

## Метод проверки

1. Python-реализация `entropy.original_pass` (векторная) и скалярные функции
   `calc_renyi_shannon_window`, `calc_norm_var_window`,
   `wilder_atr_scalar`, `supertrend_scalar` являются построчным переносом
   `CalcRenyiAndShannon`, `CalcNormVarFromATR`, `RecomputeChart` из
   `mq5/ManualRenyiAdvisor.mq5`.
2. Векторный проход сверен со скалярными функциями на барах 300, 1000,
   50000 и последнем баре: максимальное расхождение `atr`, `renyi_w*`,
   `shannon_w*`, `normalized_variance_w*`, `renyi_smooth_w25`,
   `shannon_smooth_w25` — 0.0 (с точностью float64).
3. `ManualRenyiResearch.mq5` скомпилирован MetaEditor'ом (0 errors, 0 warnings)
   и запущен в тестере MT5 на EURUSD M5 2025.01.01–2025.01.15.
   Выгрузка `features.csv` (2900 закрытых баров) сопоставлена с Python-эталоном
   по `broker_time`.

## Результаты сравнения MQL5 vs Python (2900 баров)

| поле | max abs diff | кол-во расхождений > 1e-6 |
|---|---:|---:|
| `renyi_w25` | 4.95e-07 | 0 |
| `shannon_w25` | 4.96e-07 | 0 |
| `renyi_w50` | 5.00e-07 | 0 |
| `renyi_w100` | 4.99e-07 | 0 |
| `renyi_w200` | 5.00e-07 | 0 |
| `normalized_variance_w25` | 5.00e-09 | 0 |
| `supertrend_direction` | 0.0 | 0 |
| `ordinal_pattern` | 0.0 | 0 |
| `atr` | 4.999e-06 | только округление `DoubleToString(...,5)` |
| `supertrend_value` | 4.982e-06 | только округление `DoubleToString(...,5)` |

Для `atr` и `supertrend_value` при округлении значения Python до 5 знаков
после запятой максимальное расхождение равно **0.0** — различия вызваны
исключительно форматированием `DoubleToString` в MQL5 (цена EURUSD 5 знаков).

## Вывод

ORIGINAL-математика в Python и в `ManualRenyiResearch.mq5` совпадает с
`ManualRenyiAdvisor.mq5` на одинаковых закрытых барах:

- ординальные паттерны и правила `<=` — идентичны;
- Renyi H0.5 и Shannon H1 (нормированные на ln 6) — совпадают до точности
  машинного эпсилон и формата вывода;
- Normalized Variance и Wilder ATR — идентичны;
- направление SuperTrend и значение полосы — идентичны;
- окна 25/50/100/200 рассчитываются на одном и том же закрытом баре.
