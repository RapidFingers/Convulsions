# Результаты: echo_server на POSIX (event loop)

Сгенерировано: 2026-12-15 14:37:49 +0300 (tag: p43_steal_w12)

Компилятор: `cvn 0.31.0`
Сборка сервера: `/mnt/d/Workspace/NewStartups/Langs/Convulsions/bin/cvn_p43 build bench/echo_server/echo_server.conv --release --fiber-workers=12 --fiber-stealing-lanes`
Клиент: `gcc -O2 -o echo_client client.c -pthread`

| соединений | повторов | qps (медиана) | p50, µs | p99, µs |
|---:|---:|---:|---:|---:|
| 512 | 3 | 20367.224 | 21635.000 | 119343.000 |

## Проверки

- прогонов с errors>0 или ok!=1: 0;
- прогонов с неверным числом сообщений: 0;
- прогонов без метрик: 0;
- сравнение с baseline: skipped (базовый TSV не задан (BASELINE_TSV)).

Сырые прогоны: `results_posix_p43_steal_w12.tsv`.
