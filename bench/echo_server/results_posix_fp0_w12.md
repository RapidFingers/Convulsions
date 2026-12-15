# Результаты: echo_server на POSIX (event loop)

Сгенерировано: 2026-12-15 09:20:32 +0300 (tag: fp0_w12)

Компилятор: `cvn 0.31.0`
Сборка сервера: `/mnt/d/Workspace/NewStartups/Langs/Convulsions/bin/cvn_fp0 build bench/echo_server/echo_server.conv --release --fiber-workers=12`
Клиент: `gcc -O2 -o echo_client client.c -pthread`

| соединений | повторов | qps (медиана) | p50, µs | p99, µs |
|---:|---:|---:|---:|---:|
| 1 | 3 | 15424.482 | 61.000 | 98.000 |
| 64 | 3 | 24548.198 | 2535.000 | 3136.000 |
| 512 | 3 | 21162.856 | 21385.000 | 100005.000 |

## Проверки

- прогонов с errors>0 или ok!=1: 0;
- прогонов с неверным числом сообщений: 0;
- прогонов без метрик: 0;
- сравнение с baseline: skipped (базовый TSV не задан (BASELINE_TSV)).

Сырые прогоны: `results_posix_fp0_w12.tsv`.
