# Результаты: таймеры event loop (timer_churn)

Сгенерировано: 2026-12-08 16:19:39 +03:00

## Окружение

| Параметр | Значение |
|---|---|
| os | Майкрософт Windows 10 Pro |
| cpu | Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz |
| logicalCores | 12 |
| workers | 4 |
| convVersion | cvn 0.30.0 |
| gccVersion | gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| date | 2026-12-08 16:19:39 +03:00 |

## Медианы

| фибер | повторов | sleeps | sleep/s | wake_writes | loop_cmds | loop_rounds |
|---:|---:|---:|---:|---:|---:|---:|
| 64 | 3 | 8,128 | 4,064 | 8,129.0 | -1.0 | 8,257.0 |
| 256 | 3 | 32,274 | 16,137 | 32,275.0 | -1.0 | 32,403.0 |

`sleep/s` — сколько пар `sleep(1)`+пробуждение фибра успевает сделать за секунду;
`wake_writes` до этапа 6 было равно числу парковок, теперь — числу пачек.

## Проверки

- [x] все прогоны завершились и ok=1 — 6 прогонов
- [x] сон действительно происходил — sleeps > 0 во всех прогонах

Сравнение с baseline: skipped (baseline не задан (-Baseline)).

Сырые прогоны: `results_baseline.tsv`.
