# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-19 15:35:36 +03:00

## Условия замера

Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),
одинаковый нагрузчик (`loadgen`, Go net/http, keep-alive, 1 соединение = 1 keep-alive клиент),
по 5 повтора, медианы. Число одновременных соединений: 256.
Запросов на соединение: 200. Конкурентные сервисы не запускаются одновременно.

| Параметр | Значение |
|---|---|
| os | Microsoft Windows 11 Pro |
| cpu | AMD Ryzen 5 5600 6-Core Processor |
| physicalCores | 6 |
| logicalCores | 12 |
| workers | 12 |
| convDomains | 4 |
| convVersion | cvn 0.31.0 |
| goVersion | go version go1.27.5 windows/amd64 |
| gccVersion | gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| date | 2026-12-19 15:35:36 +03:00 |
| repeats | 5 |
| loadgens | 2 |
| pinCores | True |
| stackKb | 128 |
| loopWorkers | 4 |
| stealingLanes | False |
| poolCross | 4 |
| poolDepthTotal | 4 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 256 | convulsions | 80,432.7 | 3,083 | 6,519 | 0 |
| /ping | 256 | go | 83,588.8 | 3,052 | 7,324 | 0 |
| /json | 256 | convulsions | 80,776.0 | 3,075 | 6,997 | 0 |
| /json | 256 | go | 84,561.0 | 3,040 | 7,216 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 256 | 80,432.7 | 83,588.8 | 0.96 |
| /json | 256 | 80,776.0 | 84,561.0 | 0.96 |

## Проверки

- [x] pool_cross = domains, на соединение 0 (pool_cross=4, domains=4, pool_depth_total=4)
- [x] все прогоны без ошибок и ok=1 (20 прогонов)
- [x] все проверки пройдены

Сырые прогоны: `results.tsv`, `results.json`.
