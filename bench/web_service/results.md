# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-19 16:12:15 +03:00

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
| date | 2026-12-19 16:12:15 +03:00 |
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
| /ping | 1 | convulsions | 16,905.7 | 0 | 525 | 0 |
| /ping | 1 | go | 14,367.8 | 0 | 520 | 0 |
| /ping | 64 | convulsions | 87,686.3 | 519 | 2,515 | 0 |
| /ping | 64 | go | 91,061.3 | 519 | 2,663 | 0 |
| /ping | 256 | convulsions | 88,016.9 | 2,818 | 5,788 | 0 |
| /ping | 256 | go | 88,053.5 | 2,830 | 6,647 | 0 |
| /json | 1 | convulsions | 16,717.4 | 0 | 527 | 0 |
| /json | 1 | go | 14,357.2 | 0 | 534 | 0 |
| /json | 64 | convulsions | 81,473.3 | 537 | 2,305 | 0 |
| /json | 64 | go | 91,027.9 | 521 | 2,555 | 0 |
| /json | 256 | convulsions | 87,705.2 | 2,821 | 5,962 | 0 |
| /json | 256 | go | 87,516.0 | 2,812 | 6,971 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 1 | 16,905.7 | 14,367.8 | 1.18 |
| /ping | 64 | 87,686.3 | 91,061.3 | 0.96 |
| /ping | 256 | 88,016.9 | 88,053.5 | 1.00 |
| /json | 1 | 16,717.4 | 14,357.2 | 1.16 |
| /json | 64 | 81,473.3 | 91,027.9 | 0.90 |
| /json | 256 | 87,705.2 | 87,516.0 | 1.00 |

## Проверки

- [x] pool_cross = domains, на соединение 0 (pool_cross=4, domains=4, pool_depth_total=4)
- [x] все прогоны без ошибок и ok=1 (60 прогонов)
- [x] все проверки пройдены

Сырые прогоны: `results.tsv`, `results.json`.
