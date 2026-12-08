# timer_churn: таймеры event loop

Бенчмарк этапа 6: N фибер спят по `sleep(1)` одновременно. Проверяет, что
loop разбирает истёкшие таймеры **пачкой** и будит задачи под одним захватом
`g_lock`, а команды парковки не пишут в wake-fd на каждую пару.

| Файл | Что это |
|---|---|
| `timer_churn.conv` | N `churner`-фибер в цикле `sleep(1)` до общего дедлайна |
| `run_bench.ps1` | сборка, матрица, проверки по `cvn-stats`, `results.json/md` |
| `results*.{md,json,tsv}` | результаты (baseline и после) |

## Запуск

```powershell
cd bench/timer_churn
pwsh -File run_bench.ps1 -Tag baseline    # снимок до правок рантайма
pwsh -File run_bench.ps1                  # после
pwsh -File run_bench.ps1 -Baseline results_baseline.tsv
```

Параметры: `-Fibers 64,256`, `-Ms 2000`, `-Repeats 3`.

## Метрики

Программа печатает `fibers=`, `sleeps=`, `elapsed_ms=`, `sleeps_per_sec=`,
`ok=1`. Скрипт всегда запускает её с `CVN_STATS=1` и дополнительно читает
строку `cvn-stats`, из которой берёт `loop_cmds`, `wake_writes`, `loop_rounds`.

## Проверки (приёмка этапа 6)

- `ok=1` и `sleeps > 0` во всех прогонах;
- `loop_cmds >= sleeps` — каждая парковка прошла через очередь команд
  (до этапа 6 команды аллоцировались `calloc`'ом, счётчика не было);
- `wake_writes × 2 <= loop_cmds` — коалесинг: до этапа 6 каждая парковка писала
  в wake-pipe ровно один раз (`wake_writes ≈ sleeps`);
- `wake_writes <= loop_rounds + 2` — запись не опережает разбор;
- при заданном baseline: `sleeps_per_sec` не упал ниже 0.9× baseline.

Абсолютное значение `sleeps_per_sec` ограничено гранулярностью системного
таймера (на Windows `sleep(1)` фактически ~15.6 мс), поэтому интересует не оно,
а отношение `wake_writes / loop_cmds` и отсутствие регрессии.
