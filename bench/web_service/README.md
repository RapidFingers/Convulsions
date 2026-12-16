# Бенчмарк веб-сервиса: Convulsions vs Go

Каталог сравнивает один и тот же простой HTTP-сервис на двух языках:

| Файл | Что это |
|---|---|
| `convulsions/web_service.conv` | сервис на Convulsions: один модуль, accept-цикл и автобаланс по динамическому пулу `lane` |
| `convulsions/conn.conv` | общая реализация соединения: быстрый путь `/ping` и `/json`, готовые `Response` |
| `go/main.go` | идентичный сервис на Go (`net/http`) |
| `loadgen/main.go` | общий нагрузчик для обоих (Go `net/http`, keep-alive) |
| `pilot_domains.ps1` | пилот числа активных доменов (1..64) на 64/256 соединениях |
| `run_bench.ps1` | сборка + матрица прогонов + медианы + `results.md/json/tsv` |
| `plan-uskoreniya-fiber-convulsions.html` | рабочий план оптимизации с отметками о выполнении |

Эндпоинты одинаковы:
- `GET /ping` → `200 text/plain` `pong`
- `GET /json` → `200 application/json` `{"message":"pong"}`

Параметры окружения сервиса:
- `BENCH_PORT` — порт (по умолчанию `8080`);
- `BENCH_DOMAINS` — сколько доменов-лейнов использовать, 1..64 (по умолчанию `4`).

## Запуск

```powershell
# из корня репозитория Convulsions
pwsh -File bench/web_service/run_bench.ps1 -Workers 12 -Domains 4
```

Скрипт собирает оба сервиса (`cvn build --release --fiber-workers=$Workers` и
`go build`), собирает нагрузчик и гоняет матрицу `conns = 1, 64, 256` по
3 повтора для `/ping` и `/json`. Сервисы запускаются по одному (не одновременно).
Итог — `results.md` (условия, медианы, отношение qps и примечания).

Полезные флаги: `-Conns 1,64,256`, `-Msgs 200`, `-Repeats 3`, `-Workers 12`,
`-Domains 4`, `-Loadgens 2 -PinCores`, `-StackKb 128`, `-LoopWorkers 4`, `-StealingLanes`, `-SkipBuild`.

## Ручной запуск

```powershell
$env:BENCH_PORT = '18141'
$env:BENCH_DOMAINS = '4'
.\bench\web_service\build\web_service_conv.exe
# в другом терминале:
.\bench\web_service\build\loadgen.exe -url http://127.0.0.1:18141/ping -c 64 -n 200
```
