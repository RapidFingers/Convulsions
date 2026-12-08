# Результаты: echo_server на POSIX (event loop)

Сгенерировано: 2026-12-08 16:14:11 +0300 (tag: baseline)

Компилятор: `cvn 0.30.0`
Сборка сервера: `/mnt/d/Workspace/NewStartups/Langs/Convulsions/bin/cvn build bench/echo_server/echo_server.conv --release --fiber-workers=1`
Клиент: `gcc -O2 -o echo_client client.c -pthread`

| соединений | повторов | qps (медиана) | p50, µs | p99, µs |
|---:|---:|---:|---:|---:|
| 1 | 3 | 10670.081 | 92.000 | 142.000 |
| 64 | 3 | 21151.627 | 2916.000 | 3725.000 |
| 512 | 3 | 13182.115 | 34562.000 | 91936.000 |

## Проверки

- прогонов с errors>0 или ok!=1: 0;
- прогонов с неверным числом сообщений: 0;
- прогонов без метрик: 0;
- сравнение с baseline: skipped (базовый TSV не задан (BASELINE_TSV)).

Сырые прогоны: `results_posix_baseline.tsv`.
