# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-19 15:33:57 +03:00

## Условия замера

Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),
одинаковый нагрузчик (`loadgen`, Go net/http, keep-alive, 1 соединение = 1 keep-alive клиент),
по 5 повтора, медианы. Число одновременных соединений: 1, 64, 256.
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
| date | 2026-12-19 15:33:57 +03:00 |
| repeats | 5 |
| loadgens | 2 |
| pinCores | True |
| stackKb | 128 |
| loopWorkers | 0 |
| stealingLanes | False |
| poolCross | 4 |
| poolDepthTotal | 4 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 1 | convulsions | 16,182.2 | 0 | 518 | 0 |
| /ping | 1 | go | 13,665.4 | 0 | 529 | 0 |
| /ping | 64 | convulsions | 86,868.9 | 522 | 2,507 | 0 |
| /ping | 64 | go | 88,774.5 | 525 | 2,646 | 0 |
| /ping | 256 | convulsions | 84,242.4 | 3,029 | 6,356 | 0 |
| /ping | 256 | go | 83,754.8 | 3,064 | 7,055 | 0 |
| /json | 1 | convulsions | 16,246.8 | 0 | 529 | 0 |
| /json | 1 | go | 14,285.3 | 0 | 522 | 0 |
| /json | 64 | convulsions | 84,842.7 | 520 | 2,447 | 0 |
| /json | 64 | go | 88,478.4 | 524 | 2,710 | 0 |
| /json | 256 | convulsions | 83,433.2 | 3,044 | 6,732 | 0 |
| /json | 256 | go | 84,159.8 | 3,068 | 7,124 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 1 | 16,182.2 | 13,665.4 | 1.18 |
| /ping | 64 | 86,868.9 | 88,774.5 | 0.98 |
| /ping | 256 | 84,242.4 | 83,754.8 | 1.01 |
| /json | 1 | 16,246.8 | 14,285.3 | 1.14 |
| /json | 64 | 84,842.7 | 88,478.4 | 0.96 |
| /json | 256 | 83,433.2 | 84,159.8 | 0.99 |

## Проверки

- [x] pool_cross = domains, на соединение 0 (pool_cross=4, domains=4, pool_depth_total=4)
- [x] все прогоны без ошибок и ok=1 (60 прогонов)
- [x] все проверки пройдены

Сырые прогоны: `results.tsv`, `results.json`.
