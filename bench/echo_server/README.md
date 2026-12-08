# echo_server: qps и p99 эхо-сервера

Бенчмарк этапа 6: проверяет, что event loop не становится узким местом на
сотнях соединений. Сервер — программа на Convulsions (одна serial lane плюс
поток loop'а), клиент — отдельный процесс (`client.c`, один блокирующий поток
на соединение), чтобы клиентская работа не делила воркер с сервером.

| Файл | Что это |
|---|---|
| `echo_server.conv` | сервер: `accept` + `discard spawn handle`, `WaitGroup` |
| `client.c` | нагрузчик: N потоков, K пар «запрос → эхо», RTT через QPC/монотонные часы |
| `run_bench.sh` | сборка и матрица на POSIX (**гейт этапа 6**) |
| `run_bench.ps1` | сборка и матрица на Windows (регресс-контроль) |
| `results_posix*.{md,json,tsv}` | результаты POSIX-прогонов (baseline и после) |
| `results_windows*.{md,json,tsv}` | результаты Windows-прогонов (baseline и после) |

## Почему POSIX — гейт, а Windows — регресс-контроль

На Windows сокеты обслуживает IOCP: готовность приходит пакетом завершения
overlapped-операции, и правки POSIX-loop (хеш fd, `EPOLLONESHOT`, `eventfd`,
коалесинг) на этот путь не влияют. Поэтому рост qps/p99 этап 6 требует от
POSIX-прогона, а Windows-прогон лишь подтверждает отсутствие регрессии
(qps ≥ 0.9×, p99 ≤ 1.1× baseline).

## Запуск

### POSIX (Linux, в т.ч. WSL)

Нужен Linux-компилятор `cvn`. В WSL он собирается так (Nim 2.2 + gcc):

```sh
mkdir -p ~/.local/nim && cd ~/.local/nim
curl -sL https://nim-lang.org/download/nim-2.2.0-linux_x64.tar.xz | tar -xJ --strip-components=1
cd /path/to/Convulsions
~/.local/nim/bin/nim c -d:release --path:src -o:bin/cvn src/cvn.nim
```

Дальше:

```sh
cd bench/echo_server
TAG=baseline sh run_bench.sh          # снимок до правок рантайма
sh run_bench.sh                       # после
BASELINE_TSV=results_posix_baseline.tsv sh run_bench.sh   # сравнение с baseline
```

Параметры: `CONNS` (по умолчанию `1 64 512`), `MSGS` (50 на соединение),
`PAYLOAD` (64), `REPEATS` (3), `WORKERS` (1 — лишние воркеры серверу не нужны),
`CVN` (путь к Linux-компилятору).

### Windows

```powershell
pwsh -File run_bench.ps1 -Tag baseline
pwsh -File run_bench.ps1 -Baseline results_windows_baseline.tsv
```

## Что печатают стороны

Сервер: `port=` (0 — эфемерный), `ready=1`, затем после выхода всех handler'ов
`conns=`, `msgs=`, `ok=`. Клиент: `conns=`, `msgs=`, `payload=`, `errors=`,
`elapsed_us=`, `qps=`, `p50_us=`, `p99_us=`, `max_us=`, `ok=`. Скрипты парсят
`key=value` и падают, если метрик нет, `ok!=1`, число сообщений не совпало или
(для POSIX-гейта) qps/p99 не улучшились заданным образом.

## Проверки

- все прогоны без ошибок и `ok=1`;
- клиент отправил ровно `conns × msgs`, сервер подтвердил столько же;
- `qps > 0`, `p99 > 0`;
- POSIX-гейт (при заданном baseline): на максимальном числе соединений
  `qps ≥ 1.3×`, `p50 ≤ 0.7×`, `p99 ≤ 1.1×`; на остальных точках — `qps ≥ 0.9×`;
- Windows-регресс (при заданном baseline): qps ≥ 0.9× на каждой точке и
  p99 ≤ 1.1× на максимальном числе соединений.

## Замечания по методике

- Замер идёт в закрытом цикле: после барьера «все подключились» каждый клиент
  держит один запрос в полёте. При 512 соединениях против одной serial lane
  это даёт заметный p50 (Little's law), поэтому сравнивать надо пары
  «до/после» в одной сессии, а не абсолютные числа.
- `TCP_NODELAY` включён на обеих сторонах: иначе малые сообщения ждут Nagle.
- Клиентские потоки — по 256 КБ стека; 512 потоков на 12 логических ядрах
  добавляют собственный шум в p99, поэтому медиана берётся по трём повторам.
- Сервер собирается с `--fiber-workers=1`: вся impure-работа и так идёт в
  serial lane, лишние спящие воркеры только шумят.
