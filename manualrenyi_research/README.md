# ManualRenyi Research

Исследовательская система для проверки предсказательной информации в
состоянии рынка EURUSD M5: направление, величина движения и полное условное
распределение будущей доходности. Математика ORIGINAL перенесена из
`mq5/ManualRenyiAdvisor.mq5` без изменения формул.

## Структура

```
manualrenyi_research/
  config/research.yaml      все параметры исследования
  data/
    raw/                    исходные данные (внешние)
    processed/              eurusd_m5.csv, features.csv
    labels/                 labels.csv
    mt5_export/             выгрузка из ManualRenyiResearch.mq5
  src/
    mt5_import.py           импорт M1 CSV -> M5, проверка качества
    validation.py           контроль целостности признаков и меток
    entropy.py              ORIGINAL Renyi/Shannon/NV/ATR/SuperTrend + Dirichlet
    features.py             рыночные, волатильностные, энтропийные, структурные признаки
    labels.py               горизонты H=1,2,3,6,12,24; классы направления; |R|
    baselines.py            M0-M3 модели направления и величины
    direction.py            эксперимент по направлению
    magnitude.py            эксперимент по величине движения
    distribution.py         модель полного условного распределения (квантильная сетка)
    costs.py                mid-price и Bid/Ask исполнимая доходность
    stats_utils.py          метрики, Diebold-Mariano (HAC), Holm, BH-FDR
    bootstrap.py            moving block bootstrap
    permutation.py          блочная перестановка Z относительно X,Y
    walk_forward.py         хронологические сплиты, purging, embargo, walk-forward
    significance.py         DM + bootstrap + permutation + остаточная независимость
    regimes.py              анализ по рыночным режимам
    reporting.py            JSON/Markdown отчёты
  tests/                    pytest (entropy, features, labels, no-lookahead, statistics)
  reports/
    tables/                 json/md таблицы и сводки
    final/                  итоговый отчёт
  run_research.py           полный пайплайн
  requirements.txt
```

## Запуск

```bash
python3 -m venv .venv_research
.venv_research/bin/pip install -r requirements.txt
.venv_research/bin/python run_research.py --config config/research.yaml
.venv_research/bin/python -m pytest tests/ -q
```

Полный прогон на EURUSD M5 2022–2026 (~368k баров) занимает ~20 минут:
квантильная модель распределения обучается 9 раз на горизонт (3 модели ×
квантили), блочная перестановка переобучает M3.

Параметры запуска:

- `--skip-permutation` — пропустить блочно-перестановочный тест (быстрее на ~10 мин);
- `--skip-walk-forward` — пропустить walk-forward.

## Формулы ORIGINAL (1:1 с ManualRenyiAdvisor.mq5)

Ординальные паттерны по тройке `close[k], close[k+1], close[k+2]`:

| код | условие |
|---|---|
| 0 | `a<=b && b<=c` |
| 1 | `a<=b && b>c && a<=c` |
| 2 | `a>b && a<=c` |
| 3 | `a>b && a>c && b<=c` |
| 4 | `a<=b && b>c && a>c` |
| 5 | `a>b && a>c && b>c` |

Окно из `W` закрытых баров даёт `N = W - 2` троек.

```
H_1_norm   = ( -Σ p_i ln p_i ) / ln 6
H_0.5_norm = ( ln( max(1e-12, Σ p_i^0.5) ) / (1 - 0.5) ) / ln 6 = 2 ln(Σ√p_i) / ln 6
```

Dirichlet-сглаживание (EXPERIMENTAL): `p_i = (n_i + a) / (N + 6a)`, `a = 0.5`.

Normalized Variance (W=25 -> 24 доходности):

```
z_k = (close[k] - close[k-1]) / max(ATR[k], point)
NV  = (1 / (W-1)) * Σ (z_k - mean(z))^2
```

Wilder ATR (period 14): первые 14 баров — SMA-затравка `ΣTR/(i+1)`, далее
`ATR_i = (ATR_{i-1}*13 + TR_i)/14`.

SuperTrend (M5): `mult = 4.5`, `HL = (high+low)/2`, обе полосы обновляются
всегда:
```
rawU = HL + m*ATR, rawL = HL - m*ATR
upper_i = close_{i-1} <= upper_{i-1} ? min(rawU, upper_{i-1}) : rawU
lower_i = close_{i-1} >= lower_{i-1} ? max(rawL, lower_{i-1}) : rawL
dir_i = -1 если prev_dir=+1 и close < lower; +1 если prev_dir=-1 и close > upper
```

Окно расчёта ATR/SuperTrend в ORIGINAL — `max(140+14+25+60, 260) = 260`
баров, включая текущий формирующийся бар, т.е. 259 закрытых баров,
заканчивающихся на оцениваемом баре. Python воспроизводит это окно.

## Метки

- `R(t,h) = ln(Close(t+h)/Close(t))`, `A(t,h) = |R(t,h)|`;
- `UP: R > δ`, `DOWN: R < -δ`, `FLAT: |R| <= δ`;
- динамический порог: `δ = max(spread_rel, k * ATR_rel * sqrt(h))`, `k = 0.25`;
- горизонт — h-й следующий бар M5; разрывы > h*5+30 минут помечаются
  `data_quality = 0`.

## Модели

- M0 — безусловное распределение (приоритет классов / квантили train);
- M1 — обычные рыночные признаки (доходности, ATR, волатильность, объём, спред, время);
- M2 — только ManualRenyi (Renyi, Shannon, ordinal patterns, NV, SuperTrend);
- M3 — M1 + M2.

Направление — `HistGradientBoostingClassifier` (вероятности трёх классов).
Величина — `HistGradientBoostingRegressor` (mean и квантили 0.50/0.75/0.90/0.95).
Распределение — 9 квантильных регрессий по сетке `tau = 0.01..0.99`, из
которых считаются медиана, мат. ожидание, P(R>0), P(R<0), P(FLAT),
квантили, P(|R|>δ), CVaR(5%), CRPS, PIT, coverage.

## Разделение данных

Хронологическое, без перемешивания:

- train: 2022-01-01…2024-12-31;
- validation: 2025-01-01…2025-12-31;
- test: 2026-01-01…2026-12-31;
- purging: из train удаляются строки с `t + h > validation_start`;
- embargo: 24 бара между периодами;
- walk-forward: 4 расширяющихся фолда внутри train.

## Статистические тесты

- Diebold-Mariano с HAC-дисперсией (Newey-West, lag 48) для разности
  per-observation потерь M1 vs M3;
- moving block bootstrap разности потерь (длины блоков 6/12/24/48/288);
- блочная перестановка Z относительно (X,Y) с переобучением M3;
- проверка независимости остатка M1 от Z (Spearman, блочная перестановка);
- поправки Holm и Benjamini-Hochberg FDR по семейству горизонтов.

## MQL5-сборщик

`mq5/ManualRenyiResearch.mq5` — read-only сборщик:

- обязательные функции: `InitializeResearch`, `CalculateOriginalRenyi`,
  `CalculateOrdinalPatterns` (внутри `CalcOrdinalEntropy`),
  `CalculateExperimentalWindows`, `CalculateMarketFeatures`,
  `CaptureClosedBar`, `WriteFeatureSnapshot`, `UpdateFutureLabels`,
  `ValidateDataIntegrity`, `FinalizeResearch`;
- окна 25/50/100/200 считаются на одном и том же закрытом баре;
- дубликаты исключаются по timestamp / (timestamp, horizon);
- режимы полной выгрузки и инкрементального обновления;
- запись в `MQL5\Files` (Common): `features.csv`, `labels.csv`, `data_quality.csv`.

## Результаты

Основной вывод исследования и ограничения — в
[reports/final/final_report.md](reports/final/final_report.md) и
[reports/final/original_match_report.md](reports/final/original_match_report.md).
