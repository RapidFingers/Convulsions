# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-19 15:37:32 +03:00

## Условия замера

Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),
одинаковый нагрузчик (`loadgen`, Go net/http, keep-alive, 1 соединение = 1 keep-alive клиент),
по 3 повтора, медианы. Число одновременных соединений: 512.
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
| date | 2026-12-19 15:37:32 +03:00 |
| repeats | 3 |
| loadgens | 2 |
| pinCores | True |
| stackKb | 128 |
| loopWorkers | 0 |
| stealingLanes | True |
| poolCross | 4 |
| poolDepthTotal | 3 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 512 | convulsions | 73,351.4 | 6,976 | 16,054 | 0 |
| /ping | 512 | go | 76,324.5 | 6,947 | 13,715 | 0 |
| /json | 512 | convulsions | 71,704.2 | 7,037 | 16,264 | 0 |
| /json | 512 | go | 76,271.0 | 6,831 | 19,153 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 512 | 73,351.4 | 76,324.5 | 0.96 |
| /json | 512 | 71,704.2 | 76,271.0 | 0.94 |

## Проверки

- [x] pool_cross = domains, на соединение 0 (pool_cross=4, domains=4, pool_depth_total=3)
- [x] все прогоны без ошибок и ok=1 (12 прогонов)
- [x] все проверки пройдены

Сырые прогоны: `results.tsv`, `results.json`.
