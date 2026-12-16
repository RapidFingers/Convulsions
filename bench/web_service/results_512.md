# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-16 15:44:34 +03:00

## Условия замера

Одинаковые эндпоинты (`/ping` — text/plain `pong`, `/json` — `{"message":"pong"}`),
одинаковый нагрузчик (`loadgen`, Go net/http, keep-alive, 1 соединение = 1 keep-alive клиент),
по 2 повтора, медианы. Число одновременных соединений: 512.
Запросов на соединение: 200. Конкурентные сервисы не запускаются одновременно.

| Параметр | Значение |
|---|---|
| os | Майкрософт Windows 10 Pro |
| cpu | Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz |
| physicalCores | 6 |
| logicalCores | 12 |
| workers | 12 |
| convDomains | 4 |
| convVersion | cvn 0.31.0 |
| goVersion | go version go1.27.5 windows/amd64 |
| gccVersion | gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| date | 2026-12-16 15:44:34 +03:00 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 512 | convulsions | 66,390.4 | 6,986 | 31,638 | 0 |
| /ping | 512 | go | 68,175.6 | 7,868 | 24,726 | 0 |
| /json | 512 | convulsions | 74,799.3 | 6,400 | 16,930 | 0 |
| /json | 512 | go | 65,021.3 | 8,546 | 18,984 | 56 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 512 | 66,390.4 | 68,175.6 | 0.97 |
| /json | 512 | 74,799.3 | 65,021.3 | 1.15 |

## Проверки

- [ ] все прогоны без ошибок и ok=1 (8 прогонов)

Сырые прогоны: `results.tsv`, `results.json`.
