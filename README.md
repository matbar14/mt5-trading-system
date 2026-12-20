# MT5 Trading System — Мультиинструментальная система на основе взвешенной энтропии Реньи

Количественная торговая и советник-аналитическая система для MetaTrader 5 (`EURUSD`, `XAUUSD`, `BTCUSD`), построенная на **взвешенной знаковой декомпозиции энтропии Реньи ($H_{0.5}^{(w)}, D_{0.5}^{(w)}$)**, каузальном прогнозе сноса **`EDE-Flow`**, термодинамическом фильтре **анти-излёта**, сезонном фильтре штормов **`Hawkes`** и внутрибарном тиковом триггере пробоя (нормированном на `ATR(M5)`).

Флагманские компоненты:
- **[mq5/ManualRenyiAdvisor.mq5](mq5/ManualRenyiAdvisor.mq5) (`v2.30`)** — ручной read-only советник-помощник с человекопонятной HUD-панелью (сделки сам не открывает). Показывает вероятности выноса бокса, условный снос `EDE-Flow`, скрытое объёмное поглощение, квантильный конус целей, асимметричный фильтр ловушек и **спокойные входы без пробоя коробки** (`ВНУТРИ КОРОБКИ` и `ОТКАТ К EMA14`).
- **[mq5/SignedRenyiTickEA.mq5](mq5/SignedRenyiTickEA.mq5)** — автоматический исследовательский и торговый советник для прогонов на реальных тиках `MODEL=4` (`M5`, `M15`, `H1`, `H4`, авто-режим `24/7` для крипты).

---

## Ключевые математические результаты (OOS 2026)

Подробные отчёты лежат в [manualrenyi_research/reports/final/](manualrenyi_research/reports/final/) и таблицах [manualrenyi_research/reports/tables/](manualrenyi_research/reports/tables/).

1. **Исправлена ошибка зеркальной симметрии** в старых прототипах (`OrdinalTransitionEA.mq5`, `forward_info.py`): ранее бычьими считались паттерны `{0, 1, 5}`, смешивавшие чистый рост (`0`) с чистым обвалом (`5`). Истинные зеркальные пары при отражении цены $C \mapsto -C$: `(0 ↔ 5)`, `(2 ↔ 4)`, `(1 ↔ 3)`.
2. **Взвешенная знаковая декомпозиция Реньи ($D_{0.5}^{(w)}$):** каждый триплет закрытий $(C_{k-2}, C_{k-1}, C_k)$ взвешивается на энергию потока:
   $$w_k = \frac{|C_k - C_{k-1}| + |C_{k-1} - C_{k-2}|}{\text{ATR}_k} \cdot \text{clip}\!\left(\frac{V_k}{\text{EMA}_{50}(V)_k},\, 0.2,\, 5.0\right)$$
   Это дало `+0.08..+0.30 R` прироста над невзвешенной энтропией на всех проверенных связках.
3. **Анти-излёт (отсев ловушек):** пробой 10-барной границы при уже низкой `W25` энтропии в сторону пробоя означает позднюю кульминацию (ловушку). Отсечение истощённых выносов + фильтр `Hawkes` перевернуло тиковые прогоны из убытка в устойчивый плюс.
4. **Закон масштаба целей:** медиана модуля хода стабильна между `2025` и `2026` годами:
   $$|R(t, h)| \approx 0.40\sqrt{h}\cdot \text{ATR}(t)$$
5. **Спокойные входы на `H1` без погони за пробоем:**
   - **Ранний вход `ВНУТРИ КОРОБКИ`** (`0.55·CLV_vol10 + 0.45·D0.5_10 ≥ 0.28` + анти-излёт) — в плюсе **6 из 6** (`Train ≤ 2025` и `OOS 2026` на всех трёх инструментах).
   - **Спокойный `ОТКАТ К EMA14`** в активном тренде `SR05` — **`+41.5 R` на OOS 2026** (`XAUUSD PF 1.40`, `BTCUSD PF 1.47`, `EURUSD PF 1.08`).
6. **Калибровка вероятности первого выноса бокса:** прогноз `54% → факт 54–56%`, `63% → 65–67%`, `74% → 78–80%`, `87% → 92–93%`.

---

## Реальные тики MT5 `MODEL=4` (`2026.01.02–2026.12.11`, депозит `$10 000`, риск `0.8%`)

> Каждая строка — отдельный прогон со стартовым депозитом `$10 000` на реальных тиках Exness. На одном общем счёте `$10 000` доходности складываются (как и риск совместной просадки).

| ТФ / Режим | `EURUSD` | `XAUUSD` | `BTCUSD` |
|---|---|---|---|
| **`H1` AntiExhaust + `PureST`** | **`+$3 035.11`** (`PF 2.00`, `DD 8.05%`, `56`) | **`+$1 631.20`** (`PF 1.35`, `DD 10.16%`, `92`) | **`+$5 808.03`** (`PF 1.42`, `DD 21.17%`, `207`) |
| **`H1` AntiExhaust + `Stage`** | **`+$456.86`** (`PF 1.19`, `DD 5.45%`, `104`) | **`+$308.95`** (`PF 1.10`, `DD 5.74%`, `155`) | **`+$1 810.21`** (`PF 1.14`, `DD 6.48%`, `570`) |
| **`M15` AntiExhaust + `PureST`** | **`+$1 997.46`** (`PF 1.21`, `DD 17.49%`, `196`) | `-$1 234.72` (`PF 0.87`, `DD 25.73%`, `244`) | **`+$6 237.92`** (`PF 1.15`, `DD 44.27%`, `643`) |
| **`M15` Тиковый + `Stage` (без гейта)** | `-$1 086` (`PF 0.90`, `459`) | **`+$1 520.11`** (`PF 1.11`, `DD 5.21%`, `639`) | `-$4 725` (`PF 0.89`, `2 469`) |
| **`H4` AntiExhaust + `PureST`** | `-$267.87` (`PF 0.87`, `40`) | `-$496.92` (`PF 0.80`, `55`) | `-$58.28` (`PF 0.99`, `87`) |
| **`H4` AntiExhaust + `Stage`** | `+$6.13` (`PF 1.00`, `74`) | `+$296.67` (`PF 1.13`, `93`) | `+$259.02` (`PF 1.07`, `191`) |

**Вывод:** оптимальный рабочий таймфрейм всей системы — **`H1`** (все `6/6` прогонов в плюсе).

---

## Рекомендуемые настройки `ManualRenyiAdvisor v2.30` по таймфреймам

Автоматически подстраиваются:
- `InpAutoTFSettings = true`: `M5` → `ST 4.5 / H 0.90`, `M15+` → `ST 3.5 / H 0.92`.
- `InpAutoCrypto247 = true`: на `BTC/ETH/SOL` и др. крипте авто-режим `24/7`.
- Тиковый бурст `InpTickMoveM5ATR = 0.85` всегда нормирован на `ATR(M5)`.

| Параметр | `H1` *(лучший ТФ)* | `M15` | `M5` | `H4` |
|---|---|---|---|---|
| `InpAutoTFSettings` | `true` (`ST 3.5 / H 0.92`) | `true` (`ST 3.5 / H 0.92`) | `true` (`ST 4.5 / H 0.90`) | `false` (`InpSTMult=3.0`) |
| `InpEnableCalmEntries` | `true` *(EMA14 + бокс)* | `true` | `false` | `true` |
| `InpEnableTickBurst` | `false` *(спокойно)* или `true` | `true` | `false` *(только XAU)* | `false` |
| `InpSignMode` | `MODE_DUAL_AUTO` | `MODE_DUAL_AUTO` | `MODE_TREND_ONLY` | `MODE_DUAL_AUTO` |
| `InpBaseRiskPct` | `0.5–0.8%` *(3 пары: `0.4–0.5%`)* | `0.5–0.8%` | `0.25–0.5%` | `0.5%` |
| `InpUseSession` *(FX/XAU)* | `true` (`6–20` / `7–17`) | `true` (`7–17`) | `true` (`12–20 MSK`) | `false` |
| `InpHawkesStorm` | `12.0` | `12.0` | `12.0` | `0` *(выкл.)* |

**Готовые пресеты:**
- **Спокойный `H1` без пробоев:** `InpEnableCalmEntries=true`, `InpEnableTickBurst=false`, `InpBaseRiskPct=0.5`, `InpTier2Mult=1.0`.
- **Полный `H1` (3 пары на одном счёте):** `InpEnableCalmEntries=true`, `InpEnableTickBurst=true`, `InpBaseRiskPct=0.4`, `InpTier2Mult=1.25`.

---

## Структура репозитория

```text
mq5/
  ManualRenyiAdvisor.mq5     ручной read-only советник с HUD-панелью (v2.30)
  SignedRenyiTickEA.mq5      тиковый советник Signed Renyi + анти-излёт (MODEL=4)
  ManualRenyiResearch.mq5    исследовательский логгер признаков в CSV
  ImpulseStopFlipV2.mq5      импульсно-тиковый канон (XAUUSD)
  US500ORB.mq5               Opening Range Breakout + Hawkes
  TrendPulse.mq5             ранний базовый H1 трендовый советник
  Indicators/                EntropyStateDrift, RenyiEntropyUtility, PermutationEntropy
manualrenyi_research/
  run_signed_renyi_multi.py          OOS-тест Flow-Weighted Signed Renyi (EUR/XAU/BTC)
  run_direction_candidates_multi.py  сравнение 5 направленных архитектур
  audit_yesterday_and_prebreakout.py аудит старых модулей и прогноза выноса бокса
  verify_hud_predictors.py           калибровка EDE-Flow и вероятностей бокса
  run_h1_h4_oos.py                   OOS-сравнение H1 против H4
  run_h1_nonbreakout_test.py         сравнение спокойных входов H1 (без пробоя)
  reports/final/                     итоговые отчёты и выводы
  reports/tables/                    JSON-таблицы всех прогонов
research/
  run_srt_matrix.py          матрица реальных тиков M5 vs M15
  run_m15_final_sweep.py     финальный срез M15 (AntiExhaust)
  run_h1_h4_realtick.py      тиковые прогоны MODEL=4 на H1 и H4
  report.py                  парсер XML/HTM отчётов тестера MT5
scripts/
  build.sh                   сборка MetaEditor'ом под Wine
  run_srt.sh                 запуск SignedRenyiTickEA в тестере Exness (~/.mt5exn)
  backtest.sh / backtest_exn.sh  headless-прогон MT5
docs/                        спецификации и разборы (strategy-spec, deposit-acceleration)
```

---

## Wine-инстансы, сборка и бэктесты

- `~/.mt5` — основной рабочий терминал (сюда только копируются готовые `.ex5`).
- `~/.mt5exn` — изолированный инстанс Exness с реальными тиками `2026` для `MODEL=4`.
- `~/.mt5dev` — изолированный dev-инстанс для компиляции и дополнительных прогонов.

### Быстрая компиляция одного советника

```bash
cp mq5/ManualRenyiAdvisor.mq5 ~/.mt5/drive_c/mqbuild/ManualRenyiAdvisor.mq5
WINEPREFIX=~/.mt5 WINEDEBUG=-all wine "$HOME/.mt5/drive_c/Program Files/MetaTrader 5/MetaEditor64.exe" \
  "/compile:C:\mqbuild\ManualRenyiAdvisor.mq5" "/inc:C:\mqlroot" "/log:C:\mqbuild\ManualRenyiAdvisor.log"
```

### Запуск тикового бэктеста `MODEL=4` (`SignedRenyiTickEA`)

> Важно: при передаче `InpTF` в `ini`-файл MT5 для `H1`/`H4` используйте enum-коды `16385` (`PERIOD_H1`) и `16388` (`PERIOD_H4`), а не минуты.

```bash
MODEL=4 scripts/run_srt.sh h1_eur_anti EURUSD H1 2026.01.02 2026.12.11 10000 \
  InpTF=16385 InpEntryMode=2 InpRenyiGate=4 InpExitMode=2 InpSTMult=3.5 InpCloseOutSession=false
```

### Python OOS-тесты

```bash
.venv_research/bin/python manualrenyi_research/run_h1_h4_oos.py
.venv_research/bin/python manualrenyi_research/run_h1_nonbreakout_test.py
```

---

## Статус

- [x] Экспорт `EURUSD`, `XAUUSD`, `BTCUSD` и аудит всех вчерашних энтропийных модулей
- [x] Flow-Weighted Signed Rényi ($D_{0.5}^{(w)}$), анти-излёт и `Hawkes` фильтр
- [x] Верификация на реальных тиках Exness `MODEL=4` (`M5`, `M15`, `H1`, `H4`)
- [x] Спокойные входы на `H1` без пробоя (`ВНУТРИ КОРОБКИ` и `ОТКАТ К EMA14`)
- [x] Человекопонятная HUD-панель `ManualRenyiAdvisor v2.30` (сборка `0 errors, 0 warnings`)
- [ ] Проверка устойчивости `H1` на истории `2023–2025` и форвард на демо
