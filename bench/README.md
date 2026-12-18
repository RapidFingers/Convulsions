# Бенчмарки планировщика Convulsions

Каталог содержит замеры fiber-рантайма. Формат общий: `<name>.conv` (программа
на Convulsions), `run_bench.ps1` / `run_bench.sh` (сборка, матрица прогонов,
медианы), `results.json` + `results.md` (последние результаты).

| Бенчмарк | Что меряет | Гейтит этап |
|---|---|---|
| [`parallel_sort/`](parallel_sort/README.md) | параллельная сортировка слиянием против Nim; крупное зерно, ускорение seq→par | этап 1 — **зелёный**: анализ доказывает изоляцию сам |
| [`fiber_spawn/`](fiber_spawn/README.md) | µs на пару `spawn`+`await`, пинг-понг и пакет из 8 задач | этапы 3 и 5 — проверка «медиана `k=1` не растёт с числом воркеров» |
| [`channel_pingpong/`](channel_pingpong/README.md) | µs на пару `send`/`recv` и CPU «заблокированной» пары | этап 4 |
| [`echo_server/`](echo_server/README.md) | qps и p50/p99 эхо-сервера при 1/64/512 соединениях | этап 6: POSIX-прогон — **гейт** (рост qps и p99), Windows — регресс-контроль |
| [`timer_churn/`](timer_churn/README.md) | циклов `sleep(1)` в секунду из многих фибер; коалесинг команд и батчинг таймеров | этап 6 |
| [`error_path/`](error_path/README.md) | стоимость `!T`-вызова, `catch` на 1/4/13 ветвей, очистки 1/3/7 `defer`, ошибка `spawn`+`await`, ABI ошибки | этап 5 — приёмка Н11/Н14 и регресс happy path (>5 % к снимку `results_baseline.json`) |

## Единый раннер `cvn bench` и diff-режим

Помимо скриптов конкретных бенчмарков есть общий раннер:

```console
bin/cvn bench bench/fiber_spawn --runs=7 --warmup=2 --workers=4
bin/cvn bench bench/fiber_spawn --baseline build/cvn-bench-baseline.json --threshold=5
```

Он собирает `<каталог>/<имя каталога>.conv` в release, греет программу и
меряет `--runs` прогонов; пишет `cvn-bench.json` (схема `cvn-bench-1`:
окружение, выборка, медиана, MAD, выбросы) и с `--baseline` — diff-отчёт
`cvn-bench-diff.json` (схема `cvn-bench-diff-1`); регрессия медианы выше
`--threshold` процентов завершает команду кодом 3. Диффы бенчей входят в
CI-гейты (`Bench diff gate` / `Windows bench diff gate` в
`runtime-gates.yml`). Подробнее — `docs/AGENT_GUIDE.md`, раздел «Бенчмарки
`cvn bench`».

Сохранённый baseline для `fiber_spawn` (замер `--runs=5 --warmup=1
--workers=4`, медиана 30.41 ms): `bench/fiber_spawn/cvn-bench-baseline.json`.
Сравнение с ним:

```console
bin/cvn bench bench/fiber_spawn --runs=5 --warmup=1 --workers=4 `
  --baseline bench/fiber_spawn/cvn-bench-baseline.json --threshold=25
```

## POSIX-прогон (этап 6)

Правки event loop 6.1 — это epoll/eventfd, то есть POSIX-ветка. Она
проверяется в Linux/WSL, а не на Windows (там сокеты обслуживает IOCP).
Сборка компилятора для Linux — Nim 2.2 + gcc:

```sh
mkdir -p ~/.local/nim && cd ~/.local/nim
curl -sL https://nim-lang.org/download/nim-2.2.0-linux_x64.tar.xz | tar -xJ --strip-components=1
cd /path/to/Convulsions
~/.local/nim/bin/nim c -d:release --path:src -o:bin/cvn src/cvn.nim
```

Дальше:

```sh
sh tests/rt/run_posix.sh                       # C-юниты рантайма + strace-проверка syscall'ов
cd bench/echo_server && sh run_bench.sh        # гейт этапа 6 на POSIX
```

`tests/rt/run_posix.sh` обязателен после любой правки POSIX-ветки: до этапа 6
она не собиралась под `-std=c11` (не были выставлены feature-макросы glibc),
и это не проявлялось на Windows-сборке.

## Что смотреть при регрессии

`parallel_sort` — единственный бенчмарк, который проверяет не только время,
но и сам факт параллельности: проверка «параллельный режим быстрее
последовательного (>=1.2x)» краснеет, если задачи снова начали уходить в
serial lane. Причину видно без бенчмарка:

```console
bin/cvn build bench/parallel_sort/parallel_sort.conv --emit-c=out --dump-isolation
```

`--dump-isolation` печатает вердикт по каждому spawn-сайту и причину отказа
(`unknown-region`, `overlapping-regions`, `parent-touches-window`,
`callee-not-safe`). См. `docs/LANGUAGE.md` §9.1.

Если программа объявляет домены (`{.pool.}`), ту же роль играет
`--dump-pools`: таблица доменов и их размеров, процедуры по доменам и
кросс-пуловые сайты. Причина блокировки лейна видна по watchdog'у
(`CVN_WATCHDOG_MS` в debug-сборке), см. `docs/LANGUAGE.md` §9.3.

`echo_server`/`timer_churn` — гейт этапа 6. Их проверки привязаны к счётчикам
`CVN_STATS=1`: `fd_waits`/`fd_regs` (один регистрационный syscall на парковку),
`fd_probes`/`fd_lookups` (O(1) поиска fd), `loop_cmds`/`wake_writes`
(коалесинг пробуждений). Расшифровка — в `README.md` самих бенчмарков.

## Правила замеров

- Число воркеров — **флаг сборки** (`--fiber-workers`), а не параметр запуска,
  поэтому скрипт пересобирает бинарник на каждую точку матрицы (кроме
  `echo_server`: серверу нужен один воркер, а матрица — по числу соединений).
- Медиана не менее чем по трём повторам; в `results.json` рядом с медианой
  лежат min/max — на шумной машине разброс доходит до 2×.
- Программы печатают метрики строками `key=value`; скрипт парсит их, считает
  медианы и падает с кодом 1, если метрик нет или проверки не сошлись.
- Сравнивать надо пары «до/после» в одном прогоне, а не абсолютные числа
  между сессиями.
- `bench/fiber_spawn` падает, если медиана `k=1` растёт с числом воркеров
  (приёмка этапа 5): порог `2 × median(w=min) + 0.3 µs`, подробности — в
  `results.md` в разделе «Проверки». Результаты `bench/parallel_sort`
  перезамерены после этапа 5 (сравнение — в `FIBER-PLAN.md` §5).
- `echo_server`/`timer_churn` сравниваются с baseline-снимком
  (`-Tag baseline` / `TAG=baseline`), а не с числами из чужой сессии.
- Этап 7 (домены-пулы) **не добавляет бенчмарк**: его приёмка — не время, а
  детерминированный барьер изоляции лейнов (`tests/fixtures/pool_isolation.conv`
  и `tests/rt/test_pool.c`). Численная сторона этапа 7 — это отсутствие
  регрессии у существующих бенчмарков: программы без `{.pool.}` живут в одном
  домене (`pools=1` в `cvn-stats`), и `fiber_spawn`/`parallel_sort`/
  `channel_pingpong` перезамерены после этапа 7 (сравнение — в
  `FIBER-PLAN.md`, раздел этапа 7).

## Связанное

План оптимизаций и обоснование приоритетов — [`../FIBER-PLAN.md`](../FIBER-PLAN.md).
Счётчики рантайма для отладки: `CVN_STATS=1` печатает в `stderr` одну строку
`cvn-stats ...` (спавны, запуски по линиям, парковки, переключения, обороты
event loop, fd-ожидания, команды loop'а).
