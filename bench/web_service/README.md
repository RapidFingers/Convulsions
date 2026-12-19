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
`-Domains 4`, `-Loadgens 2 -PinCores`, `-StackKb 128`, `-LoopWorkers 4`, `-StealingLanes`,
`-SkipPoolCross`, `-SkipBuild`.

## Определение «стабильно» (ворота §7.6)

Победа считается устойчивой, только если одновременно выполнено:

- медиана по **≥ 5 прогонам** в одной сессии (каждый прогон — новый запуск сервиса),
  из них минимум 3 повтора на точку;
- межпрогонный разброс медиан qps **≤ 5 %** — иначе серия бракуется как шумная и в зачёт не идёт;
- машина, ОС, версии `cvn` / Go / `gcc` и флаги (`repeats`, `loadgens`, `pinCores`,
  `stackKb`, `loopWorkers`, `stealingLanes`) записаны в шапке `results.md`;
- победа подтверждена в **≥ 3 последовательных сериях** на той же машине;
- `errors = 0` у обеих реализаций и `pool_cross = domains` (на соединение 0).

Стандарт стенда: `-Repeats 5 -Loadgens 2 -PinCores -StackKb 128 -Workers 12 -Domains 4`
(дефолт рантайма стека остаётся 256 КБ; стенд собирается с `--stack-size=128`,
это видно в шапке `results.md` как `stackKb = 128`).

Профиль: `CVN_PROF=1 CVN_REPORT_DIR=<dir>` на debug-сборке
(`cvn build … --fiber-workers=12 --stack-size=128` без `--release`) пишет
`cvn-prof.json`; замер 19.12 показал основным горячим местом побайтовые вызовы
`slice.at()` в `http.conv` — заменены прямой адресацией через `ptrOffset`.

## Ручной запуск

```powershell
$env:BENCH_PORT = '18141'
$env:BENCH_DOMAINS = '4'
.\bench\web_service\build\web_service_conv.exe
# в другом терминале:
.\bench\web_service\build\loadgen.exe -url http://127.0.0.1:18141/ping -c 64 -n 200
```
