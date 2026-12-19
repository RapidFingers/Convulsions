# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-19 17:29:15 +03:00

## Условия замера

Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),
нагрузчик `loadgen_raw` (Go, сырой TCP: один предсобранный запрос, keep-alive, разбор Content-Length вручную),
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
| date | 2026-12-19 17:29:15 +03:00 |
| repeats | 5 |
| loadgens | 2 |
| rawLoadgen | True |
| pinCores | True |
| stackKb | 128 |
| loopWorkers | 0 |
| stealingLanes | False |
| poolCross | 4 |
| poolDepthTotal | 4 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 1 | convulsions | 26,007.8 | 0 | 526 | 0 |
| /ping | 1 | go | 21,682.3 | 0 | 516 | 0 |
| /ping | 64 | convulsions | 111,635.4 | 515 | 1,140 | 0 |
| /ping | 64 | go | 163,611.9 | 0 | 2,284 | 0 |
| /ping | 256 | convulsions | 122,360.0 | 1,571 | 3,135 | 0 |
| /ping | 256 | go | 170,918.5 | 1,032 | 9,136 | 0 |
| /json | 1 | convulsions | 27,512.6 | 0 | 541 | 0 |
| /json | 1 | go | 21,679.5 | 0 | 516 | 0 |
| /json | 64 | convulsions | 105,324.6 | 515 | 1,103 | 0 |
| /json | 64 | go | 163,253.4 | 0 | 2,216 | 0 |
| /json | 256 | convulsions | 133,015.4 | 1,565 | 3,043 | 0 |
| /json | 256 | go | 171,368.2 | 1,024 | 9,159 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 1 | 26,007.8 | 21,682.3 | 1.20 |
| /ping | 64 | 111,635.4 | 163,611.9 | 0.68 |
| /ping | 256 | 122,360.0 | 170,918.5 | 0.72 |
| /json | 1 | 27,512.6 | 21,679.5 | 1.27 |
| /json | 64 | 105,324.6 | 163,253.4 | 0.65 |
| /json | 256 | 133,015.4 | 171,368.2 | 0.78 |

## Проверки

- [x] pool_cross = domains, на соединение 0 (pool_cross=4, domains=4, pool_depth_total=4)
- [x] все прогоны без ошибок и ok=1 (60 прогонов)
- [x] все проверки пройдены

Сырые прогоны: `results.tsv`, `results.json`.
