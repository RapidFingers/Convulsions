# Результаты: echo_server на Windows (регресс-контроль)

Сгенерировано: 2026-12-08 16:19:29 +03:00

## Окружение

| Параметр | Значение |
|---|---|
| os | Майкрософт Windows 10 Pro |
| cpu | Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz |
| physicalCores | 6 |
| logicalCores | 12 |
| workers | 1 |
| convVersion | cvn 0.30.0 |
| gccVersion | gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| date | 2026-12-08 16:19:29 +03:00 |

## Медианы

| соединений | повторов | qps | p50, µs | p99, µs |
|---:|---:|---:|---:|---:|
| 1 | 3 | 11,702.2 | 70 | 202 |
| 64 | 3 | 52,739.1 | 1,167 | 1,799 |
| 512 | 3 | 43,325.2 | 11,119 | 16,166 |

Сокеты на Windows обслуживает IOCP, поэтому правки POSIX-loop здесь не
ожидаются: цель прогона — отсутствие регрессии.

## Проверки

- [x] все прогоны без ошибок и ok=1 — 9 прогонов
- [x] клиент и сервер согласны по числу сообщений — msgs == conns*Msgs == server_msgs
- [x] qps и p99 измеримы — метрики есть во всех прогонах

Сравнение с baseline: skipped (baseline не задан (-Baseline)).

Сырые прогоны: `results_windows_baseline.tsv`.
