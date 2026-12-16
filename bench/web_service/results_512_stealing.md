# Сравнение производительности: веб-сервис на Convulsions vs Go

Сгенерировано: 2026-12-16 15:45:50 +03:00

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
| date | 2026-12-16 15:45:50 +03:00 |

## Медианы

| Эндпоинт | Соединений | Реализация | qps | p50, µs | p99, µs | ошибок |
|---|---:|---|---:|---:|---:|---:|
| /ping | 512 | convulsions | 83,693.7 | 5,424 | 17,197 | 0 |
| /ping | 512 | go | 80,238.9 | 5,976 | 20,444 | 21 |
| /json | 512 | convulsions | 79,712.8 | 5,550 | 21,808 | 0 |
| /json | 512 | go | 76,672.0 | 7,136 | 17,822 | 0 |

## Отношение qps (Convulsions / Go)

| Эндпоинт | Соединений | qps Convulsions | qps Go | Convulsions/Go |
|---|---:|---:|---:|---:|
| /ping | 512 | 83,693.7 | 80,238.9 | 1.04 |
| /json | 512 | 79,712.8 | 76,672.0 | 1.04 |

## Проверки

- [ ] все прогоны без ошибок и ok=1 (8 прогонов)

Сырые прогоны: `results.tsv`, `results.json`.
