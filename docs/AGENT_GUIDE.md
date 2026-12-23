# Руководство для ИИ-агента: проверка и диагностика Convulsions

Короткий контракт инструментов: что запускать, что читать и что считается
готовым кодом. Текстовый вывод компилятора остаётся для человека; машинный
интерфейс — флаг `--diagnostics=json`.

## Команды

```console
cvn check <entry.conv> [флаги разрешения модулей] [--diagnostics=json] [--lint]
cvn build <entry.conv> -o build/app [--leak-check=fail] [--diagnostics=json]
cvn run   <entry.conv> [--observe [--json] [--wait] [--mem=T0,T1] [--profile]
                        [--analyze] [--report-dir=DIR] [--json-out=FILE]] [-- <args>]
cvn explain <E-...|W-...> [--json] [--all]
cvn bench <каталог> [--baseline <prev results.json>] [--threshold=5]
          [--runs=7] [--warmup=2] [--workers=N] [--out=FILE]
```

`cvn check` проходит стадии `build` до кодогенерации: импорт модулей →
семантика → HIR → эффекты → изоляция → пулы. C-компилятор, рантайм и линковка
не нужны — check работает в окружении без gcc.

Флаги разрешения модулей у `check` те же, что у `build`: `--path=DIR`,
`--library=NAME=DIR`, `--define=NAME`, `--profile=system`.

## Коды выхода и артефакты

| Код | Кто завершил | Артефакт | Что делать агенту |
|---|---|---|---|
| 0 | `cvn check` / `cvn build`; программа завершилась без ошибки | `--diagnostics=json`: `cvn-diag-1` в stdout (`errors: []`, `warnings[]`); после сборки — бинарник и `cvn.map.json` | прочитать `warnings[]`: непустой список — исправить; предупреждения не меняют код выхода |
| 1 | `cvn check` / `cvn build`: диагностика компилятора; программа: ошибка `!T` дошла до `main` (`error[Код] at файл:строка: текст` в stderr) | `cvn-diag-1` с `errors[0]` (при `--diagnostics=json`); при ошибке времени выполнения отчёт не пишется | исправить по `errors[0]` (`code`, `file`, `line`, `col`, `hint`, `fixits`); для ошибки времени выполнения — по `at файл:строка` в stderr |
| 2 | компилятор: внутренняя ошибка; программа: непойманная паника/assert (`panic: …` в stderr) | у компилятора отчёта нет; у программы — `cvn-report.json` (`reason: "panic"`): `message`, `site`, `fiber`, `backtrace`, `logTail` | ошибка компилятора — код не трогать, сообщить о сбое; паника — читать `cvn-report.json` |
| 3 | программа: утечка в режиме fail (`--leak-check=fail` или `CVN_DEBUG_FAIL_ON_LEAK=1`), фатальная ошибка аллокатора (`cvn_alloc_fatal`, `allocLimit`, двойное освобождение), нарушение инварианта исполнителя | `cvn-report.json` (`reason: "leak"` / `"allocator"` / `"fatal"`) + `cvn-leak.json` при `CVN_DEBUG_LEAK_JSON=1` | `cvn-leak.json`: `sites[0]` (`tag`, `where`, `count`, `bytes`); `cvn-report.json`: `message`, `site` |
| 64 | `cvn`: ошибка командной строки (E-CLI, неизвестная команда) | текст в stderr, отчёт не пишется | исправить вызов: флаг, путь, значение |
| 128+N | программа: перехваченный сигнал/исключение доступа (139 `SIGSEGV`, 134 `SIGABRT`, 135 `SIGBUS`, 136 `SIGFPE`, 132 `SIGILL`) | `cvn-report.json` (`reason: "signal"`, `message` — имя сигнала) | читать `site`, `fiber`, `logTail`; `backtrace` в сигнальном пути пуст |

Watchdog не завершает процесс: отчёт `reason: "watchdog"` пишется
(`exitCode: -1`) с полем `fibers[]`, код выхода программы остаётся обычным.

## `--diagnostics=json` (схема cvn-diag-1)

В stdout печатается ровно один JSON-документ, человекочитаемое и прогресс — в
stderr. Пример — `tests/cvn-diag-1.sample.json`.

```json
{
  "schema": "cvn-diag-1",
  "errors": [
    {"code": "E-DUP-CATCH", "file": "src/net.conv", "line": 11, "col": 5,
     "endLine": 11, "endCol": 5, "msg": "повторный паттерн error.Invalid",
     "hint": "", "fixits": []}
  ],
  "warnings": [
    {"code": "W-TRY-REDUNDANT", "file": "src/net.conv", "line": 11, "col": 11,
     "endLine": 11, "endCol": 14, "msg": "лишний try: внутри {.propagate.} ошибка разворачивается сама",
     "hint": "уберите try: внутри {.propagate.} ошибка разворачивается сама, включая await"}
  ]
}
```

Поля: `code` — код диагностики (объяснение: `cvn explain <код>`);
`file/line/col` — позиция 1-based; `endLine/endCol` — конец фрагмента
(`endCol` — за последним символом фрагмента): у ошибок парсера — конец
токена, у `E-FAIL-CODE`/`E-FAIL-MESSAGE` — конец аргумента-литерала или имени,
у `E-ERROR-CODE` — `error.<имя>`, у `W-CATCH-NO-ELSE` — слово `catch`
(`col+5`), у `W-TRY-*` — слово `try` (`col+3`). Где конец вычислить нельзя
(например, `W-POOL-DEPRECATED`, сообщения sema без токена) — `endLine=line`,
`endCol=col`; `hint` — готовая
подсказка правки; `fixits` — массив машинных правок (может быть пустым).
Элемент `fixits`: `{"file", "line", "col", "endLine", "endCol", "text"}` —
заменить спан `[line:col, endLine:endCol]` в `file` на `text`. Правки сейчас
заполняются для `E-FAIL-CODE` (числовой литерал 1..13 → `error.<Имя>`),
`E-ERROR-CODE` (имя кода в другом регистре → каноническое `error.<Имя>`) и
`E-GENERIC-ARG-COUNT` (вызов `fail(...)` без типа → вставить `[void]`).

Мультиошибки фазы 1: парсер собирает ошибки верхнего уровня одного модуля
(после ошибки он восстанавливается на следующем объявлении в колонке 1:
`import`/`from`/`export`/`when`/`type`/`const`/`proc`/`in`), а драйвер — всех
загруженных модулей, поэтому в `errors[]` может быть несколько записей
(`errors[0]` — первая, как в текстовом выводе). `sema` по-прежнему
останавливается на первой ошибке, но в `cvn-diag-1` она приходит вместе с
накопленными `warnings[]` (например, `W-CATCH-NO-ELSE` из уже разобранных тел)
и `fixits`. Текстовый вывод не меняется: печатается только первая ошибка в
прежнем формате (`error[Код]: …`, `help:`), предупреждения — отдельными
строками только при успехе. При успехе `errors: []`, а `warnings[]` содержит
предупреждения (например, `W-CATCH-NO-ELSE` и, с `--lint`, `W-TRY-*`).

Мультиошибки фазы 2 (коллектор в `sema.nim`): работает **только в
автономной проверке** `cvn check`; `cvn build`/`run` останавливаются на первой
ошибке, как раньше. Коллектор копит ошибки трёх автономных проверок и
продолжает разбор, поэтому в `errors[]` приходят все найденные ошибки (в
порядке обнаружения, `errors[0]` — первая):

| Вид (`CVN_MULTI_ERROR`) | Что копится |
|---|---|
| `args` | типы аргументов вызова: `E-TYPE` (checkCall, indirect call, generic-вывод), `E-NOT-ADDRESSABLE`, `E-IMMUTABLE` в var-параметрах |
| `catch` | ветки и покрытие `catch`: `E-CATCH-ELSE`, `E-DUP-CATCH`, `E-CATCH-PROPAGATE`, `E-CATCH-COVERAGE`, `E-TYPE` в ветках catch (блок/значение) |
| `errcode` | коды `error.X` и `fail(...)`: `E-ERROR-CODE` (выражение и паттерн catch), `E-FAIL-CODE`, `E-FAIL-MESSAGE` |

Переключатели по видам — `CVN_MULTI_ERROR=args,catch,errcode` (подмножество
видов; пусто/не задано — все три; `0`/`off`/`false` — коллектор выключен,
остановка на первой ошибке). Прочие ошибки sema (например, `E-UNDEF`,
`E-ARG-COUNT`) по-прежнему останавливают разбор, но уже накопленные
коллектором ошибки не теряются — они попадают в `errors[]` вместе с ней
(`diag.multiDiag`). Если после сбора ошибок разбор прерывает исключение,
ошибки приходят с накопленными `warnings[]`, как в фазе 1. Текст остаётся
прежним: печатается только первая ошибка. Реализация: `CollectKind`,
`Sema.collectDiag` в `src/cvnc/sema.nim`, `runFrontEnd(collectErrors=true)` из
`checkMain` в `src/cvnc/driver.nim`, разбор `CVN_MULTI_ERROR` — `multiErrorKinds`.

## `cvn explain --json` (схема cvn-explain-1)

`cvn explain <CODE> --json` печатает один документ: `schema: "cvn-explain-1"`,
`code`, `kind` (`error`/`warning`), `count`, `description`, `sites[]` (места в
компиляторе). `cvn explain --all --json` возвращает `codes[]` из того же
реестра; несколько кодов в одном вызове — тоже `codes[]`. `--all` без `--json`
печатает таблицу «код, вид, описание». Текстовый вывод одного кода не изменился.

## `CVN_DEBUG_LEAK_JSON=1` (схема cvn-leak-1)

Включает машинный отчёт об утечках debug-аллокатора: при завершении процесса
(и при `cvn_debug_report()`/exit 3) пишется `cvn-leak.json` в каталог
`CVN_REPORT_DIR` (по умолчанию `build/`). Текстовый отчёт в stderr остаётся.
Файл пишется и при нуле утечек (`blocks: 0`, `sites: []`) — это ответ агента
на вопрос «правка закрыла утечку?».

```json
{
  "schema": "cvn-leak-1",
  "blocks": 3,
  "bytes": 812,
  "sites": [
    { "tag": "Response", "where": "linkbox/linkbox.conv:214", "count": 2, "bytes": 512 },
    { "tag": "bytes", "where": "?", "count": 1, "bytes": 300 }
  ]
}
```

Поля: `blocks`, `bytes` — итого по живым блокам; `sites[]` — агрегаты по паре
`tag` (тип) и `where` (сайт аллокации `файл:строка` или `?`, если аллокатор его
не передал); `count`, `bytes` — сколько блоков и байтов в этой паре.
Порядок `sites[]` не сортируется: это порядок первого появления в списке живых
блоков.

### Карантин освобождённых блоков (debug-аллокатор)

`debugAllocator` (`initDebug(backing)` из `core/mem`) не отдаёт освобождённый
блок backing-аллокатору сразу: блок остаётся выделенным, но заполняется ядом
`0xDD` и держится в карантине до лимита (256 блоков или 256 КиБ — далее самый
старый блок отдаётся backing) или до `destroy` аллокатора. Запись в
освобождённый блок (use-after-free) портит яд, и `debugCheck(a)` возвращает
`false`; `debugReport(a)`/`cvn-leak.json` показывают утечки как раньше.
Двойное освобождение и destroy после free по-прежнему фатальны (exit 3,
`cvn-report.json` `reason: "allocator"`). Реализация: `dbg_free`,
`cvn_debug_check`, `debug_destroy_state` в `runtime/cvnrt_debug.c`.

### Guard-страницы (debug-аллокатор)

Блоки размером от 32 КиБ debug-аллокатор берёт страницами у ОС
(`VirtualAlloc` на Windows, `mmap` на POSIX) и ставит `PROT_NONE`-страницу
сразу за данными (после 16-байтного redzone): чтение или запись за пределы
блока, включая выход за redzone, даёт SIGSEGV/исключение доступа. Перехватчик
из `cvn-report.json` (`reason: "signal"`, `message: "SIGSEGV"`, exit 139)
пишет `site` — последнюю метку `cvn_task_mark` (в debug — `.conv:строка`
вызова, например строку записи за пределы), `fiber` и `logTail`. Так
переполнение и чтение после освобождения ловятся без valgrind и без ручного
`debugCheck`. Освобождение guard-блока (через `freeBytes`/`destroy`)
возвращает регион ОС (карантин его не держит). Реализация: `dbg_guard_alloc`
/ `dbg_guard_free`, `CVN_DBG_GUARD_MAGIC`, `CVN_DBG_GUARD_MIN` в
`runtime/cvnrt_debug.c`.

## cvn-report.json (схема cvn-report-1)

Единый машинный отчёт об аварийном завершении: один инцидент — один файл в
`CVN_REPORT_DIR` (по умолчанию `build/`). Пишется при непойманной панике и
assert (`reason: "panic"`, exit 2), фатальной ошибке аллокатора
(`"allocator"`), нарушении инварианта исполнителя (`"fatal"`), утечке в
режиме fail (`"leak"`, exit 3) и при перехваченном сигнале (`"signal"`,
exit 128 + номер сигнала: `SIGSEGV` 139, `SIGABRT` 134, `SIGBUS` 135,
`SIGFPE` 136, `SIGILL` 132).

```json
{
  "schema": "cvn-report-1",
  "reason": "panic",
  "exitCode": 2,
  "message": "boom",
  "site": "src/main.conv:10",
  "fiber": { "pool": "main", "worker": 0, "mark": "src/main.conv:10" },
  "stats": { "spawns": 1, "tasksDone": 1, "parks": 1, "contextSwitches": 1,
             "steals": 0, "fdWaits": 0, "fdConflicts": 0, "watchdogHits": 0 },
  "errorPath": [],
  "backtrace": [
    { "addr": "0x7ff75a02c39a", "kind": "conv",
      "proc": "cvn_m_..._inner", "site": "src/main.conv:6" },
    { "addr": "0x7ff75a02c474", "kind": "conv",
      "proc": "cvn_m_..._main", "site": "src/main.conv:12" },
    { "addr": "0x7ff75a032e8b", "kind": "external" }
  ],
  "fibers": [],
  "logTail": [ "INFO  tail-one", "INFO  tail-two" ],
  "trace": [
    { "t": 72, "kind": "spawn", "detail": "pool=0 task=0x18a13d1ab00" },
    { "t": 78, "kind": "chan-send", "detail": "cap=1 len=1" }
  ]
}
```

Поля: `reason` — причина (`panic`, `allocator`, `fatal`, `leak`, `signal`);
`exitCode`
— код выхода процесса; `message` — текст ошибки; `site` — последняя метка
`cvn_task_mark` (в release пусто); `fiber` — пул, номер воркера и метка
текущей фибры (`pool: null`, `worker: -1` вне исполнителя).

`stats` — счётчики fiber-исполнителя на момент сбоя: `spawns`, `tasksDone`,
`parks`, `contextSwitches`, `steals`, `fdWaits`, `fdConflicts`,
`watchdogHits` (счётчики те же, что у `CVN_STATS=1`, и копятся только при
`CVN_STATS=1`; без него все нули, а без инициализированного исполнителя
`stats` — `{}`). `logTail` — последние до 32 строк журнала `core/log` в том
виде, как они ушли в приёмник (без цветов и `\n`; хранится в кольце
`runtime/cvnrt_report.c`, заполняется из `runtime/cvnrt_log.c`).

`errorPath` — кольцо последних сайтов ошибки (до 16, `файл:строка`) в TLS
потока: заполняется при `fail` и неявном `propagate`, вход в `catch`
сбрасывает сегмент. Пишется только в debug-сборке с флагом `--error-path`
(см. ниже); без него — `[]`.

`fibers` — снимок всех живых фибр на момент срабатывания watchdog (см. ниже;
в остальных отчётах `[]`): массив объектов `{ pool, worker, state, mark,
wait, stackUsed }`. `state` — `READY` | `RUNNING` | `WAITING` | `DONE`;
`mark` — последняя метка `cvn_task_mark` этой задачи (или `null`); `wait` —
на чём припаркована `WAITING`-задача: `await`, `yield`, `channel`, `event`,
`sleep`, `fd`, `io` (или `null`); `stackUsed` — сколько байт стека занято
от вершины (только POSIX, иначе `-1`).

`trace` — хвост трассировки событий (до 100 последних при `CVN_TRACE=1`, иначе
`[]`): см. «Трассировка событий» ниже.

`backtrace` — кадры стека на момент отчёта (до 32, от точки вызова вниз):
`{ addr, kind, proc?, site? }`. `addr` — адрес возврата (`0x…`); `kind` —
`conv` (адрес попал в процедуру `.conv` по встроенной карте: есть `proc` —
C-имя процедуры — и `site` — `файл:строка` объявления) или `external`
(рантайм, CRT, система — только `addr`). Кадры сняты с того стека, где
случился сбой (в т.ч. с фибры), поэтому `kind: "conv"` даёт цепочку вызовов
`.conv` (`inner → middle → main`). В сигнальном пути `backtrace` пуст, а без
встроенной карты (release без `--line-map`) все кадры — `external`.

### Трассировка событий `CVN_TRACE=1`

При `CVN_TRACE=1` (не `0`/`false`/`off`; читается один раз при первом
обращении) рантайм пишет в кольцо фиксированного размера последние события
жизни программы, чтобы агент видел, что происходило перед зависанием или
сбоем, без внешней трассировки (strace и т.п.). Кольцо — 128 записей без
выделения памяти (`runtime/cvnrt_report.c`); в `cvn-report.json` (при любом
инциденте) попадает хвост `trace[]` из последних 100 событий, без трассировки
массив пуст. Времена `t` — мкс от первого обращения к трассировке и не
убывают.

| `kind` | Где возникает | `detail` |
|---|---|---|
| `spawn` | `task_spawn_impl` (`runtime/cvnrt_fiber.c`) | `pool=<id> task=0x<адрес>` |
| `park` | `task_park_begin` (парковка задачи) | `pool=<id> task=0x<адрес>` |
| `unpark` | `wake_parked_locked_held` (пробуждение) | `pool=<id> task=0x<адрес> wait=<код>` |
| `fd_wait` | `cvn_task_wait_fd` (Windows и POSIX) | `fd=<N> events=0x<маска>` |
| `chan-send` | `cvn_channel_send` (значение положено в буфер) | `cap=<ёмкость> len=<в буфере>` |
| `chan-recv` | `cvn_channel_recv` (значение взято из буфера) | `cap=<ёмкость> len=<в буфере>` |
| `alloc` | `dbg_alloc` debug-аллокатора при `size >= 64 КиБ` | `bytes=<размер> guarded=<0\|1>` |

Пишутся только события при включённой трассировке; если `CVN_TRACE` не задан,
`cvn_trace_event` сразу возвращается. События идут в порядке возникновения
(одна спин-блокировка на запись). Поля: `t`, `kind`, `detail`. Смотрите
`trace[]` в отчёте `reason: "watchdog"` (что делала программа до зависания) и
`reason: "panic"`/`"signal"`. API: `cvn_trace_enabled`/`cvn_trace_event` в
`runtime/cvnrt.h`; фикстура `tests/fixtures/trace_events.conv`.

### Встроенная карта процедур

При `lineMapEnabled` (debug по умолчанию, `--line-map` в release) кодоген
эмитит в образ файл `cvn_map.c` с таблицей `cvn_map_procs[]`: адрес, C-имя,
файл `.conv` и строка объявления каждой процедуры; после процедур модуля —
маркер конца модуля (`cname == NULL`, функция `cvn_map_end_<модуль>`).
Таблица регистрируется из `main` (или `cvn_lib_init` в `--lib`) вызовом
`cvn_rt_set_map_table(cvn_map_procs, cvn_map_proc_count)`, поэтому
расшифровка адресов работает и без `cvn.map.json` рядом с бинарником.
Рантайм ищет адрес в сегменте модуля (от первой процедуры до маркера конца)
и берёт ближайшую процедуру с `addr <= кадр`; кадр вне сегментов — `external`.
Определение: `cvn_map_proc` в `runtime/cvnrt.h`, `rep_map_resolve` и
`rep_capture_backtrace` в `runtime/cvnrt_report.c` (`CaptureStackBackTrace`
на Windows, `backtrace()` на POSIX), генерация — `emitMapTable` в
`src/cvnc/cgen.nim`.

### Watchdog и дамп фибр (`reason: "watchdog"`)

При `CVN_WATCHDOG_MS=<мс>` (только debug-сборка) watchdog раз в порог
проверяет воркеры: если заход в задачу длится дольше порога, в stderr
печатается

```
cvn-watchdog: pool=<пул> worker=<N> elapsed_ms=<мс> mark=<файл:строка>
cvn-fibers: live=<K>
cvn-fiber: pool=<пул> worker=<N> state=<состояние> mark=<метка> wait=<ожидание> stack_used=<байт|-1>
...
```

и пишется `cvn-report.json` с `reason: "watchdog"`, `exitCode: -1` (процесс
не завершается), `message: "watchdog: pool=… worker=… elapsed_ms=…"`,
`fiber` — зависшая фибра (её пул, воркер и метка), `fibers` — дамп всех живых
фибр, включая припаркованные: видно, кто чего ждёт (например, `wait=sleep`
у `main` и `state=RUNNING` у задачи, держащей лейн). Про каждый эпизод
занятости воркера сообщается один раз. Реестр живых задач и снимок фибр —
`runtime/cvnrt_fiber.c` (`task_register`/`task_unregister`,
`fibers_snapshot`); провайдер `cvn_report_set_fibers_fn` регистрируется в
`cvn_exec_run_pools`.

### Путь ошибки (`--error-path`, только debug)

`cvn build app.conv --debug --error-path` включает в сгенерированном C вызовы
`cvn_err_path_push("файл:строка")` на `fail(...)` и на неявном `propagate`
(`hiFail`/`hiRetErrFrom` в `src/cvnc/cgen.nim`, сайты ставит `lower.nim`), а
в начале обработчика `catch` — `cvn_err_path_reset()`. Кольцо хранится в TLS
(`runtime/cvnrt_report.c`, `cvn_err_path_push`/`cvn_err_path_reset`/
`cvn_err_path_count`/`cvn_err_path_at` из `cvnrt.h`), поэтому у каждой фибры
свой путь ошибки. В release-сборке флаг игнорируется (вызовы не эмитятся).

Перехватчик устанавливается автоматически при старте программы
(`cvn_rt_init` → `cvn_report_signal_install` в `runtime/cvnrt_report.c`):
на POSIX — `sigaction` для `SIGSEGV`, `SIGABRT`, `SIGBUS`, `SIGFPE`,
`SIGILL`, на Windows — vectored exception handler для исключений доступа
(`EXCEPTION_ACCESS_VIOLATION`, `EXCEPTION_STACK_OVERFLOW`,
`EXCEPTION_IN_PAGE_ERROR`), арифметики и нелегальной инструкции, плюс
CRT-обработчики `SIGABRT`/`SIGFPE`/`SIGILL`/`SIGSEGV`. Обработчик пишет
минимальный отчёт из заранее выделенного статического буфера
async-signal-safe операциями (`open`/`write`/`close`/`_exit`; на Windows —
`CreateFileA`/`WriteFile`/`CloseHandle`/`TerminateProcess`), без stdio, malloc
и лока; затем процесс завершается с кодом `128 + сигнал`.

В `message` — имя сигнала (`SIGSEGV`, `SIGABRT`, …), `site`/`fiber` — из
последней метки `cvn_task_mark` и контекста текущей фибры (в release пусто),
`stats` и `logTail` — как у полного отчёта (читаются без блокировки). В
release-сборке `site` и `fiber.mark` пусты: метки эмитятся только в debug.

## Карта исходников `cvn.map.json` (схема cvn-map-1) и `--line-map`

После каждой сборки `cvn build` (C-бэкенд) рядом с результатом сборки пишется
`cvn.map.json`; если задан `CVN_REPORT_DIR`, файл кладётся туда. По умолчанию
результат без `-o` идёт в `build/`, то есть карта — в `build/cvn.map.json`.
Карта связывает модуль с C-файлом и заголовком и перечисляет процедуры с
C-именами и диапазонами строк в `.conv` и в сгенерированном C:

```json
{
  "schema": "cvn-map-1",
  "modules": [
    {
      "path": "tests/fixtures/hello.conv",
      "cfile": "cvn_mod_..._.c",
      "header": "cvn_mod_..._.h",
      "procs": [
        {"cname": "cvn_m_..._main", "name": "main",
         "file": "C:/.../hello.conv", "line": 6, "endLine": 9,
         "cLine": 5, "cEndLine": 69}
      ]
    }
  ]
}
```

В debug-сборке (`--debug`, по умолчанию) кодоген также пишет `#line`-маркеры
перед инструкциями с известной позицией и читаемые имена локалов
(`v_<имя>_<слот>` вместо `v<слот>`): сообщения C-компилятора, backtrace и
будущий профайлер указывают на `.conv:строка`. Флаги: `--line-map` включает
карту и в `--release`, `--no-line-map` выключает её и в debug (прежний
вывод `v0, v1…`).

## Паника и assert (код выхода 2)

Непойманная паника печатает в stderr:

```
panic: <сообщение>
  at <файл:строка>             (только debug-сборка: метка cvn_task_mark)
  fiber: pool=<имя> worker=<N> (если программа идёт через исполнитель фибр)
```

Строка `at` — последняя метка `cvn_task_mark`, поставленная кодогенератором
перед вызовом или обратным переходом цикла; в `--release` метки не эмитятся,
и остаётся только сообщение. Строка `fiber` появляется, когда код исполняет
воркер исполнителя (пул и номер воркера). Если паника поймана `catch:` внутри
кода, она возвращается как `error.Panic`, процесс не завершается.

## Файлы в `build/` и `CVN_REPORT_DIR`

Каталог машинных отчётов — `build/` относительно текущего каталога;
`CVN_REPORT_DIR` заменяет его для всех отчётов сразу. При сборке без `-o`
результат и `cvn.map.json` кладутся в `build/`; с `-o <путь>` `cvn.map.json`
кладётся в каталог результата (если `CVN_REPORT_DIR` не задан).

| Файл | Когда появляется | Содержимое |
|---|---|---|
| `cvn-report.json` | аварийное завершение (паника, allocator, fatal, leak, signal) или срабатывание watchdog | схема `cvn-report-1`: `reason`, `exitCode`, `message`, `site`, `fiber`, `stats`, `errorPath`, `backtrace`, `fibers`, `logTail`, `trace` |
| `cvn-leak.json` | завершение процесса с `CVN_DEBUG_LEAK_JSON=1` (включая нулевые утечки и exit 3) | схема `cvn-leak-1`: `blocks`, `bytes`, `sites[]`; при переполнении реестра destroyed — `truncated.destroyedRegistry` |
| `cvn-leak.<ts>.json`, `cvn-report.<ts>.json` | перед перезаписью канонического `cvn-leak.json` / `cvn-report.json` | прежний файл с UTC-меткой времени (архив) |
| `cvn-artifacts.jsonl` | перед каждой перезаписью `cvn-report.json` / `cvn-leak.json` | JSON Lines: первая строка — `{"schema":"cvn-artifacts-1"}`, далее `{ts, name, schema, command, archived?}` |
| `cvn.map.json` | каждая сборка C-бэкенда при включённой карте (debug или `--line-map`) | схема `cvn-map-1`: модули, C-файлы, процедуры с диапазонами строк `.conv` и C |
| `cvn-journal.jsonl` | каждая сборка `cvn build`/`run` дописывает строки (не перезаписывает) | JSON Lines: `build`, `stage`, `unit`, `done` — стадии с таймингом, единицы компиляции с `cache: hit\|miss`, итог с `cacheHits`/`cacheMisses` |
| `cvn-stats.json` | завершение программы с `CVN_STATS=json` (после остановки исполнителя) | схема `cvn-stats-1`: опись счётчиков (`counters`), топ сайтов аллокаций (`hotAllocations`) и готовые гипотезы (`hypotheses`) |
| `cvn-prof.json` | завершение процесса с `CVN_PROF=1` (debug-сборка) | схема `cvn-prof-1`: процедурные таймеры — `procs[]` (calls, inclusive/exclusive в мкс), `top[]`, `modules[]`, `pools[]`, `overflow` |

Один инцидент — один `cvn-report.json`, но прежний файл не теряется: перед
перезаписью он переименовывается в `cvn-report.<UTC-ts>.json`, а в
`cvn-artifacts.jsonl` дописывается строка с именем, схемой, временем и
командой (`reason` отчёта или `leak`). То же для `cvn-leak.json`. Кэш
объектов компилятора живёт в `CVN_CACHE_DIR` (по умолчанию
`%LOCALAPPDATA%\cvn\cache` / `~/.cache/cvn`), а не в `build/`.

### Журнал сборки `cvn-journal.jsonl`

Каждая сборка (`cvn build`, `cvn run`) дописывает в
`$CVN_REPORT_DIR/cvn-journal.jsonl` (по умолчанию `build/cvn-journal.jsonl`)
события одной строкой JSON с меткой времени `ts`:

| `event` | Поля | Смысл |
|---|---|---|
| `build` | `entry`, `out`, `backend` (`c`/`native`), `release`, `lib` | старт сборки |
| `stage` | `name`, `ms`, `detail` | стадия завершена: длительность и итог |
| `unit` | `name`, `cache` (`hit`/`miss`), `ms` | единица компиляции C: взята из кэша или пересобрана |
| `stage-fail` | `name`, `ms` | стадия прервана ошибкой |
| `done` | `status` (`ok`/`fail`), у `ok`: `out`, `backend`, `cacheHits`, `cacheMisses` | итог сборки |

Пример: `{"event":"unit","name":"runtime_cvnrt_io.c","cache":"miss","ms":101,"ts":"2026-12-18T17:58:00Z"}`.
Агент отличает «ничего не пересобралось — правка не попала в сборку»
(`cache: "hit"`, `cacheMisses: 0`) от «пересобрано N единиц» по последнему
событию `done` после своего запуска.

### Статистика исполнителя `cvn-stats.json` (`CVN_STATS=json`)

При `CVN_STATS=json` счётчики fiber-исполнителя включаются, и после остановки
исполнителя пишется `cvn-stats.json` (схема `cvn-stats-1`) в `CVN_REPORT_DIR`
(по умолчанию `build/`); строка `cvn-stats v=1 …` в stderr тоже остаётся.
`CVN_STATS=1` пишет только строку в stderr, файла нет.

```json
{
  "schema": "cvn-stats-1",
  "workers": 4,
  "stackKb": 256,
  "pools": 2,
  "poolDepthTotal": 0,
  "counters": { "spawns": 1, "spawnedParallel": 0, "steals": 0,
                "fdConflicts": 0, "watchdogHits": 1, "...": 0 },
  "hotAllocations": [
    { "site": "tests/fixtures/alloc_hot_sites.conv:15", "tag": "Node",
      "count": 10, "bytes": 80 },
    { "site": "tests/fixtures/alloc_hot_sites.conv:29", "tag": "Node",
      "count": 2, "bytes": 16 }
  ],
  "hypotheses": [
    { "id": "watchdog-hits", "text": "watchdogHits=1: задача держала воркер дольше порога — смотрите cvn-report.json (reason watchdog) и поле fibers" }
  ]
}
```

`hotAllocations` — горячие сайты аллокаций из debug-аллокатора (debug-сборка):
топ до 16 пар «сайт `файл:строка` + `tag` (тип блока)» по суммарным `bytes` за
всю жизнь процесса; `count` — число аллокаций. Каждая запись — место в
`.conv:строка`, где создавали объекты (`let n = a.create(Node)`); рост счёта
на одной строке — типичный признак аллокаций в цикле. В release-сборке (без
debug-аллокатора) массив пуст. Реализация: `dbg_hot_note_locked` /
`cvn_dbg_hot_snapshot` в `runtime/cvnrt_debug.c` (weak-символ, который
спрашивает `cvn_stats_write_json`).

В `counters` — все счётчики исполнителя (`spawns`, `spawnedSerial`,
`spawnedParallel`, `tasksRunSerial`, `tasksRunParallel`, `tasksDone`, `parks`,
`contextSwitches`, `loopRounds`, `wakeWrites`, `waiterWakes`, `steals`,
`fibersCreated`, `fibersReused`, `tasksFreed`, `idleWakes`, `fdWaits`,
`fdRegs`, `fdLookups`, `fdProbes`, `fdConflicts`, `ioPolls`, `loopCmds`,
`poolCross`, `watchdogHits`). `hypotheses` — готовые подозрительные паттерны
(массив `{ id, text }`, может быть пустым): `fd-conflicts`
(`fdConflicts > 0` — несколько задач ждут один дескриптор), `steals-zero`
(`steals = 0` при `spawnedParallel > 0` — воркеры не крадут работу),
`watchdog-hits` (`watchdogHits > 0` — задача держала воркер дольше порога).
Реализация: `cvn_stats_write_json` в `runtime/cvnrt_stats.c`, вызов — при
остановке исполнителя в `runtime/cvnrt_fiber.c`.

### Процедурные таймеры `cvn-prof.json` (`CVN_PROF=1`)

Coarse-инструментация для агента, **не замена семплированию**: в debug-сборке
со встроенной картой процедур (по умолчанию, а также `--line-map` в release)
cgen оборачивает каждую достижимую процедуру вызовами `cvn_prof_enter(id)` /
`cvn_prof_exit(id)` — на входе (после объявления локальных переменных) и перед
каждым `return` (включая неявный в конце). `id` — номер процедуры во
встроенной карте `cvn_map_procs` (`cvn_rt_map_proc`), отдельной таблицы имён
нет. В release и в режиме `{.threads: threads.}` обёртки не генерируются.

Пока `CVN_PROF` не задан (`CVN_PROF=0|false|off` — тоже выключено), вызовы
сразу возвращаются, `cvn-prof.json` не пишется. При `CVN_PROF=1` (после
первого входа) таймеры включаются и при выходе процесса (`atexit`) пишут
`cvn-prof.json` (схема `cvn-prof-1`) в `CVN_REPORT_DIR` (по умолчанию
`build/`). Память в рантайме не выделяется: таблица `tableSize: 4096`
и теневой стек кадров `maxDepth` (глубина 256) на поток.

| Поле | Смысл |
|---|---|
| `unit` | `us` — микросекунды: `QueryPerformanceCounter` на Windows, `CLOCK_MONOTONIC` на POSIX |
| `tableLimit` | активная часть таблицы: `tableSize`, либо `CVN_PROF_MAX=N` (1..4096) — сужение для проверки переполнения |
| `procs[]` | процедуры с `calls > 0`: `id`, `name` (C-имя), `file`, `line`, `calls`, `inclusive` (вся процедура), `exclusive` (без дочерних) |
| `top[]` | до 10 процедур по убыванию `exclusive` (при равенстве — меньший id), с `exclusiveShare` = доля от суммы `exclusive` |
| `modules[]` | агрегаты по файлам `.conv` из карты: `path`, `calls`, `inclusive`, `exclusive` |
| `pools[]` | агрегаты по пулам исполнителя (провайдер контекста фибры; без исполнителя — `main`): `name`, `calls`, `inclusive`, `exclusive` |
| `totals` | суммы по таблице: `calls`, `inclusive`, `exclusive` |
| `overflow` | счётный режим: `calls`/`inclusive`/`exclusive` для id сверх `tableLimit`, `stackOverflow` (переполнение стека кадров, глубже 256), `unmatchedExits` (exit без enter/после longjmp) |

Агент читает `top[]`/`procs[]` за горячие процедуры и `modules[]` за модуль, а
`overflow.calls > 0` — признак того, что таблица (или `CVN_PROF_MAX`) мала и
часть времени ушла в счётный режим. Как и `cvn-stats.json`, файл пишется при
завершении процесса; после `exit`/`abort` без atexit его нет. Реализация:
`runtime/cvnrt_prof.c` (API — `cvn_prof_enter`/`cvn_prof_exit` в `cvnrt.h`),
обёртки — `profEnabled`/`emitProc` в `src/cvnc/cgen.nim`. Фикстура
`tests/fixtures/prof_timers.conv`.

## Сценарии

| Ситуация | Команды | Ответ |
|---|---|---|
| ошибка компиляции | `cvn check src/main.conv --path=stdlib --diagnostics=json --lint` | `errors[0]` + `fixits[]`; `cvn explain <код>` |
| утечка памяти | `cvn build … --leak-check=fail`, затем `CVN_DEBUG_LEAK_JSON=1 build/app` | exit 3 → `cvn-leak.json`, `sites[]`; повторный прогон — `blocks: 0` |
| паника | запуск `build/app` | exit 2 → `cvn-report.json`: `message`, `site`, `fiber`, `backtrace`, `logTail` |
| стек вызовов `.conv` | паника в debug или при `--line-map` | `backtrace[]`: кадры `kind: "conv"` с `proc` и `site` `файл:строка`; рантайм — `kind: "external"` |
| путь ошибки до паники | сборка `--debug --error-path`, затем паника после `fail`/`propagate` | `errorPath[]` — сайты ошибки; `catch` сбрасывает сегмент |
| падение в C/системе | `build/app` завершился 139/134/… | `cvn-report.json` `reason: "signal"`, `site`, `fiber`, `logTail` |
| горячие процедуры | debug-сборка, запуск с `CVN_PROF=1` | `cvn-prof.json`: `procs[]` (calls, inclusive/exclusive мкс), `top[]`, `modules[]`, `pools[]`; `overflow.calls > 0` — таблица мала |
| что было перед сбоем/зависанием | запуск с `CVN_TRACE=1`, затем паника/watchdog | `cvn-report.json` `trace[]`: последние до 100 событий `{ t, kind, detail }` — spawn, park/unpark, fd_wait, chan-send/recv, alloc |
| регрессия бенчмарка | `cvn bench bench/fiber_spawn --baseline <prev cvn-bench.json> --threshold=5` | `cvn-bench.json` (медиана, MAD, выбросы) и `cvn-bench-diff.json`; код 3 — регрессия выше порога |
| зависание/дедлок | `CVN_WATCHDOG_MS=500 build/app` (debug) | stderr `cvn-watchdog`, `cvn-fibers`, `cvn-fiber`; `cvn-report.json` `reason: "watchdog"`, `fibers[]` (`state`, `mark`, `wait`) |
| превышение бюджета памяти | `allocLimit(a, bytes)` в коде (debug) | exit 3 → `reason: "allocator"`, `message` с лимитом и сайтом |
| порча памяти/двойное освобождение | debug-сборка | exit 3 → `reason: "allocator"`, `message` (`double free of …`, `redzone corrupted …`) |
| трафик арены | `CVN_ARENA_STATS=1 build/app` | stderr `[arena] reset\|destroy: traffic=… byte(s), allocs=…` (и `(not reset)`) |

## Бенчмарки `cvn bench` (схемы `cvn-bench-1`, `cvn-bench-diff-1`)

Единый раннер замеров по протоколу `docs/native/measurement.md`:

```console
cvn bench bench/fiber_spawn --runs=7 --warmup=2 --workers=4
cvn bench bench/fiber_spawn --baseline bench/fiber_spawn/cvn-bench.json --threshold=5
```

Что делает: берёт `<каталог>/<имя каталога>.conv` (или единственный `.conv` в
каталоге), собирает его в release (`--fiber-workers=<--workers>`) через
`bin/cvn`, делает `--warmup` (по умолчанию 2) прогонов без учёта и меряет
`--runs` (по умолчанию 7) прогонов — время процесса по монотонным часам в
миллисекундах.

`cvn-bench.json` (схема `cvn-bench-1`, в каталоге бенчмарка или `--out=FILE`):
`bench`, `entry`, `environment` (`os`, `logicalCores`, `workers`,
`convVersion`, `date` — фиксация окружения), `parameters` (`runs`, `warmup`,
`workers`, `release`), `unit: "ms"`, `samples[]`, `median`, `mean`, `min`,
`max`, `mad` (медианное абсолютное отклонение), `outliers[]` и `outlierRule`:
`mad3` — выброс, если `|x - медиана| > 3 * 1.4826 * MAD`; при `MAD = 0` —
правило Тьюки `iqr` (за `Q1 - 1.5*IQR .. Q3 + 1.5*IQR`). Выбросы не
исключаются из медианы (они перечислены отдельно).

С `--baseline <прошлый cvn-bench.json>`: сравнивает медиану с базовой,
`deltaPct = (текущая - база) / база * 100`; `status`: `ok` при
`|deltaPct| <= threshold`, `regression` при `deltaPct > threshold`,
`improvement` при `deltaPct < -threshold`. Рядом с результатом пишется
`cvn-bench-diff.json` (схема `cvn-bench-diff-1`: `baseline`, `current`,
`deltaPct`, `thresholdPct`, `status`, `environmentChanged[]` — какие поля
окружения отличаются от baseline). Текстовая строка отчёта — в stdout.
Коды выхода: 0 — ok/improvement; **3** — регрессия выше порога; 1 — сборка
или прогон бенчмарка не удались; 64 — ошибка командной строки (E-CLI,
например, нет каталога или baseline не схемы `cvn-bench-1`).
Реализация: `src/cvnc/bench.nim`, вызов — `cvn bench` в `src/cvn.nim`.
В CI (`.github/workflows/runtime-gates.yml`, job `posix`) шаг `Bench diff
gate` прогоняет `cvn bench bench/fiber_spawn` и сравнивает результат с только
что снятым baseline (`--threshold=30`) — diff бенчей входит в гейты.

## Рабочий цикл

1. `cvn check src/main.conv --path=stdlib --diagnostics=json --lint`
2. Если код выхода 1 — взять `errors[0]`: `code`, `line`, `col`, `hint`.
   Незнакомый код — `cvn explain E-...` (описание, число сайтов, места в
   компиляторе).
3. Если код выхода 0, но `warnings[]` непуст — исправить каждое
   предупреждение по его `hint`. Пустой `warnings[]` — критерий готовности.
4. Повторить проверку. Код выхода 2 — не править код, сообщить о сбое.
5. Сборка и запуск — только после чистой проверки:
   `cvn build src/main.conv -o build/app --leak-check=fail`, затем
   `CVN_DEBUG_LEAK_JSON=1 build/app`. Код выхода 3 — открыть
   `build/cvn-leak.json` (или `$CVN_REPORT_DIR/cvn-leak.json`), взять
   `sites[0]` и править по его `where`; повторный прогон должен дать
   `blocks: 0`.

## `{.propagate.}` и `try`: как писать

| Инструмент | Когда |
|---|---|
| `expr catch:` | есть что решить по коду ошибки |
| `try: … catch:` | решать нечего, операций несколько, один обработчик |
| `try expr` | решать нечего, операция одна |
| `{.propagate.}` | решать нечего на всей функции, она возвращает `!T` |

Внутри `{.propagate.}` `try` не нужен: `!T` разворачивается сам, в том числе
для `await`. Внутри `try:`-региона `try` тоже не нужен (линт `--lint` помечает
`try await` там так же, как обычный `try`). В обычной `!T`-функции вне
`{.propagate.}` и `try:`-региона `await` требует `try await`.

Несколько подряд идущих `try` в обычной `!T`-функции лучше объединить в
`try:`-регион: `let res = try:` … `return res` (или `try:`-блок для операций без
значения), убрав `try` внутри.

Флаг `--lint` включает предупреждения о лишнем или подряд идущем `try` и о
процедурах без обработки ошибок (по умолчанию выключен):

| Код | Что означает | Правка |
|---|---|---|
| `W-TRY-REDUNDANT` | явный `try` в `{.propagate.}`-функции | убрать `try` (для `await` тоже) |
| `W-TRY-NESTED` | явный `try` внутри `try:`-региона | убрать `try` (для `await` тоже) |
| `W-TRY-SEQUENCE` | 2+ подряд идущих инструкции с явным `try` в обычной `!T`-функции | обернуть в `try:`-регион и убрать `try` внутри |
| `W-TRY-PROPAGATE` | в процедуре есть `try`, но нет реальной обработки ошибок (`catch` только с `propagate` или его нет) | добавить `{.propagate.}` к proc и убрать `try`/`try:` (в `main` предупреждение не выдаётся) |

Правила подробно: `docs/ERRORS.md` §1–§6. Линт не меняет код выхода:
предупреждения видны в `warnings[]` при exit 0, `--no-warnings` их подавляет.

## Тестовый отчёт `test-report.json` (схема cvn-test-report-1)

Тестовый раннер (`tests/tester.nim`) после прогона пишет
`tests/tmp/test-report.json` (или путь из `CVN_TEST_REPORT`) — машинный
список всех выполненных проверок:

```json
{
  "schema": "cvn-test-report-1",
  "os": "windows",
  "commit": "",
  "mode": "part",
  "seconds": 12.3,
  "totals": { "checks": 135, "failures": 0, "xfails": 0, "xpasses": 0 },
  "groups": [ { "name": "unit", "checks": 135, "failures": 0, "xfails": 0,
                "xpasses": 0, "seconds": 1.2 } ],
  "checks": [
    { "group": "unit", "name": "код ошибки", "ms": 0,
      "status": "pass", "expected": "E-TAB", "actual": "E-TAB" }
  ]
}
```

`mode` — `full` (все группы) или `part` (выбранные группы аргументами);
`totals` — итоги прогона; `groups[]` — по группам (`seconds` — время);
`checks[]` — каждая проверка: `group`, `name`, `ms` (длительность), `status`
(`pass` | `fail` | `xfail` — ожидаемое падение внутри xfail-маркера). У
проверок, сравнивающих код диагностики (`checkEq e.code, "E-…"`),
заполнены `expected` и `actual` — ожидаемый и фактический E-код (W-код).
Элемент `checks[]` без `expected` — обычная проверка. В CI
(`.github/workflows/runtime-gates.yml`, job `windows`) артефакт
`test-report-windows` публикует `tests/tmp/test-report.json`,
`tests/tmp/timings.jsonl` и отчёты `tests/tmp/report_*/cvn-report.json`,
`cvn-stats.json` (upload-artifact, `if-no-files-found: ignore`).

## Переменные окружения

### Компилятор `cvn`

| Переменная | Назначение |
|---|---|
| `CVN_CACHE_DIR` | каталог кэша объектов компилятора (по умолчанию `%LOCALAPPDATA%\cvn\cache` / `~/.cache/cvn`) |
| `CVN_COLOR=1` / `NO_COLOR=1` | принудительно включить / выключить ANSI-цвета текстовых диагностик (`TERM` тоже учитывается) |
| `CVN_NATIVE_RT` | каталог предкомпилированной пачки рантайма для `--backend=native` |
| `CVN_LINK_PROFILE` | путь к профилю линковки `ld` для `--backend=native` |
| `CVN_LD_MAP` | путь для `-Map=` при нативной линковке (отладка раскладки) |
| `CVN_IMPORT_MAP` | путь к карте импортов встроенного линкера (native) |
| `CVN_MBEDTLS_DIR` | каталог mbedtls для TLS-модулей |
| `CC` | C-компилятор, если `--cc=auto` не нашёл подходящий |

### Рантайм программы

| Переменная | Назначение |
|---|---|
| `CVN_REPORT_DIR` | каталог машинных отчётов (`cvn-report.json`, `cvn-leak.json`, `cvn.map.json`); по умолчанию `build/` (карта — ещё и каталог результата `-o`) |
| `CVN_DEBUG_FAIL_ON_LEAK=1` | утечка памяти в debug-сборке завершает процесс кодом 3 (`reason: "leak"`) |
| `CVN_DEBUG_LEAK_JSON=1` | писать `cvn-leak.json` (схема `cvn-leak-1`) при завершении и на exit 3 |
| `CVN_STATS=1` | счётчики fiber-исполнителя: строка `cvn-stats v=1 …` в stderr в конце; те же числа — в `stats` отчёта |
| `CVN_STATS=json` | то же плюс `cvn-stats.json` (схема `cvn-stats-1`): `counters`, `hotAllocations` (debug) и `hypotheses` |
| `CVN_TRACE=1` | кольцо последних событий (spawn, park/unpark, fd_wait, канал, крупные аллокации) — хвост `trace[]` в `cvn-report.json`; по умолчанию выключено |
| `CVN_PROF=1` | процедурные таймеры (debug): `cvn_prof_enter/exit`, при выходе `cvn-prof.json` (схема `cvn-prof-1`); по умолчанию выключены |
| `CVN_PROF_MAX=N` | активная часть таблицы процедурных таймеров (1..4096; по умолчанию 4096); остальные id — в `overflow` |
| `CVN_MULTI_ERROR` | переключатели коллектора мультиошибок sema в `cvn check`: `args,catch,errcode` (подмножество; по умолчанию все), `0`/`off` — выключить (остановка на первой ошибке) |
| `CVN_WATCHDOG_MS=<мс>` | порог watchdog зависших фибр (debug): `cvn-watchdog`, дамп `cvn-fibers`/`cvn-fiber`, отчёт `reason: "watchdog"` |
| `CVN_ARENA_STATS=1` | при `arenaReset`/`destroy` печатать в stderr трафик арены: `[arena] reset\|destroy: traffic=… byte(s), allocs=…, since_reset=… byte(s)`; `(not reset)` — область уничтожена без сброса |
| `CVN_FIBER_CONTEXT=asm\|ucontext` | переключатель контекста фибр на POSIX (x86_64): `asm` — свой переключатель, `ucontext` — системный |
| `CVN_NO_AFD=1` | Windows: не использовать AFD-опрос, остаётся `WSAPoll` |
| `CVN_SHUTDOWN_GRACE_MS=<мс>` | окно grace-завершения при Ctrl+C/закрытии консоли (по умолчанию 5000) |
| `CVN_LOG_LEVEL` | уровень журнала `core/log` по умолчанию (`trace`/`debug`/`info`/`warn`/`error`) |
| `CVN_LOG_TARGET` | приёмник журнала по умолчанию: `stderr`, `stdout` или путь к файлу |
| `CVN_LOG_COLORS=0\|1` | цвета журнала по умолчанию |
| `CVN_LOG_TIME=0\|1` | отметки времени журнала по умолчанию (по умолчанию включены) |
| `CVN_LOG_QUEUE=<N>` | размер очереди асинхронного журнала (без блокировки пишущего потока) |
| `NO_COLOR`, `TERM` | стандартные: отключение цветов журнала и признак терминала |

## Онлайн-наблюдение за работающей программой

Контур наблюдения включается `CVN_SNAPSHOT_ENABLE=1`. Нить-наблюдатель в
рантайме раз в 200 мс проверяет `CVN_REPORT_DIR` (по умолчанию `build/`):
файл-команда `cvnctl.json` атомарно переименовывается в `cvnctl.done` и
выполняется. PID процесса лежит в `cvn-pid.txt`. Формат команды:

```json
{"cmd": "mem", "label": "T0", "reset": false}
```

Допустимы `cmd`: `mem`, `prof`, `sample`, `stats`. Основной канал — файл, он
одинаков на Windows/POSIX; на POSIX `CVN_SNAPSHOT_SIGNAL=usr1,usr2` дополнительно
вешает `SIGUSR1` на снимок памяти и `SIGUSR2` на live-дамп производительности
(обработчик только выставляет флаг).

### Команды

```console
cvn run <entry.conv> --observe [--mem=T0,T1] [--profile] [--analyze]
        [--json] [--wait] [--report-dir=DIR] [--json-out=FILE] [-- <args>]
cvn snapshot <pid> mem|prof|sample|stats|all [--label=NAME] [--report-dir=DIR]
             [--reset] [--timeout=MS]
cvn memdiff a.json b.json [--top=N] [--out=FILE]
cvn analyze <каталог> [--out=FILE]
```

- `cvn run --observe` включает `CVN_SNAPSHOT_ENABLE=1`, `CVN_PROF=1`,
  `CVN_STATS=json`, `CVN_SAMPLE=1`, `CVN_TRACE=1`. `--mem=T0,T1` задаёт
  `CVN_SNAPSHOT_PHASES`: вызов `phaseMark("T0")` в программе сразу снимает
  `cvn-mem-1.T0.json`. `--profile` — булев флаг (процедурные таймеры),
  `--analyze` запускает `cvn analyze` после завершения программы.
- `cvn run --observe --json` — неблокирующий запуск: собирает программу,
  порождает процесс в изолированном каталоге (`build/run-<UTC-время>` или
  `--report-dir=DIR`) и печатает в stdout дескриптор схемы `cvn-run-1`
  (`pid`, `artifactDir`, `cmdFile`, `pidFile`, `resultFile`, `binary`, `env`,
  `startedTs`) — либо пишет его в `--json-out=FILE`, если stdout занят.
  Процесс продолжает работать после выхода `cvn`. `--wait` возвращает старое
  блокирующее поведение; код завершения публикуется в `cvn-run-result.json`
  (схема `cvn-run-result-1`, на POSIX `exitCode` может быть `null`).
  Внутренняя команда `cvn _wait-run <pid> <result.json>` — служебный ожидающий.
- `cvn snapshot` кладёт `cvnctl.json` в `CVN_REPORT_DIR` (или `--report-dir`),
  сверяет PID с `cvn-pid.txt` и ждёт файл результата с указанной меткой. Рантайм
  публикует снимки атомарно (временный файл + замена), поэтому `cvn snapshot`
  никогда не читает недописанный JSON. Вид `all` последовательно снимает
  `mem`, `prof`, `sample`, `stats` с общей меткой, печатает манифест
  `cvn-snapshot-1` (schema, pid, label, dir, files{}, missing[]) и пишет его в
  `cvn-snapshot-1.<label>.json`; недоступные виды попадают в `missing[]`,
  ошибка — только если не снят ни один артефакт.
- `cvn memdiff` принимает два снимка схемы `cvn-mem-1`, печатает в stdout
  `cvn-mem-diff-1` и при `--out` пишет его в файл.
- `cvn analyze` читает все артефакты каталога (`cvn-mem-1*.json`,
  `cvn-mem-diff-1*.json`, `cvn-prof-1*.json`, `cvn-sample-1*.json`,
  `cvn-stats*.json`, `cvn-bench-diff-1*.json`), печатает `cvn-analysis-1` в
  stdout и пишет `cvn-analysis-1.json` в каталог (или `--out`).
- Программный API: модуль `core/diag` — `phaseMark(name)`, `snapshotMem(label)`,
  `snapshotProf(label)`; без `CVN_SNAPSHOT_ENABLE=1` это no-op.

### Артефакты и схемы

| Файл | Схема и основные поля |
|---|---|
| `cvn-run-1.json` (или дескриптор в stdout / `--json-out`) | `schema: "cvn-run-1"`, `pid`, `artifactDir`, `cmdFile`, `pidFile`, `resultFile`, `binary`, `entry`, `env`, `startedTs` |
| `cvn-run-result.json` | `schema: "cvn-run-result-1"`, `pid`, `exitCode` (число или `null` на POSIX), `ts` — пишется ожидающим процессом после завершения |
| `cvn-snapshot-1.<label>.json` | `schema: "cvn-snapshot-1"`, `ts`, `pid`, `label`, `dir`, `files` (`mem`, `prof`, `sample`, `stats`), `missing[]` — манифест `cvn snapshot ... all` |
| `cvn-mem-1.<label>.json` / `cvn-mem-1.json` | `schema: "cvn-mem-1"`, `ts`, `phase`, `label`, `consistent` (`true` — снимок снят под барьером stop-the-world; `false` — барьер не собрался за 50 мс или есть живые пользовательские OS-потоки мимо исполнителя), `barrierPauseUs` (длительность удерживаемой паузы барьера к моменту сериализации, мкс; `0` — паузы не было), `rssBytes`, `totals` (`liveBlocks`, `liveBytes`, `peakBytes`, `totalBytes`), `byTag[]`, `bySite[]` (`where`, `tag`, `count`, `bytes`), `byAllocator[]` (у tracking-аллокатора при переполнении 16 сайтов — `truncatedSites`), `arenas[]`, `fibers`, `sources[]`; при `CVN_SNAPSHOT_FULL=1` — `blocks[]` (адрес, размер, `tag`, `where`) до `CVN_SNAPSHOT_BLOCKS_MAX` записей и `truncated.blocks` с числом отброшенных; `cvn-mem-1.exit.json` (`label: "exit"`) пишется при выходе после отчёта об утечках, если включён `CVN_SNAPSHOT_ENABLE=1` |
| `cvn-mem-diff-1.json` | `schema: "cvn-mem-diff-1"`, `a`, `b`, `elapsedSec`, `rssDelta`, `growth[]` (`where`, `tag`, `deltaCount`, `deltaBytes`, `bytesPerSec`) |
| `cvn-prof-1.<label>.json` | live-дамп процедурных таймеров: `ts`, `since` (`start`/`last`), `phase`, `label`, `procs[]` с `since`, `top[]`, `modules[]`, `pools[]`; `cvn snapshot ... prof --reset` обнуляет счётчики после дампа. Штатный `cvn-prof.json` на выходе сохранён |
| `cvn-sample-1.<label>.json` / `cvn-sample-1.json` | `schema: "cvn-sample-1"`, `ts`, `phase`, `label`, `periodMs`, `samples`, `hotProcs[]` (`name`, `file`, `line`, `selfPct`, `totalPct`), `stacks[]`, `folded[]`, `counters`; при переполнении лимитов — `truncated: {stacks, procs, folded}`; рядом пишется `cvn-sample-1.<label>.folded` |
| `cvn-stats-1.<label>.json` / `cvn-stats-1.json` | `schema: "cvn-stats-1"`, `ts`, `phase`, `label`, `counters`, `hypotheses` (снимок по команде `stats`) |
| `cvn-analysis-1.json` | `schema: "cvn-analysis-1"`, `artifacts[]`, `hypotheses[]` (`id`, `severity`, `title`, `evidence`, `site`, `suggestion`, `suggestionEn`, `action`); стартовые правила: `mem-growth`, `hot-proc-self`, `hot-proc-container`, `small-allocs`, `alloc-in-loop`, `exec-imbalance`, `fd-conflicts`, `fine-grain-tasks`, `busy-loop`, `bench-regression`. Автодиф фаз игнорирует снимок `label: "exit"` |

### Переменные окружения

| Переменная | Назначение |
|---|---|
| `CVN_SNAPSHOT_ENABLE=1` | включить нить-наблюдатель, `cvnctl.json`, `cvn-pid.txt` |
| `CVN_SNAPSHOT_PHASES=T0,T1` | имена фаз, на которых `phaseMark` автоматически снимает `cvn-mem-1.<phase>.json` |
| `CVN_SNAPSHOT_SIGNAL=usr1,usr2` | POSIX-быстрый путь: `SIGUSR1` — память, `SIGUSR2` — live-профиль |
| `CVN_SNAPSHOT_FULL=1` | включить полные записи `blocks[]` в `cvn-mem-1` |
| `CVN_SNAPSHOT_BLOCKS_MAX=N` | лимит записей `blocks[]` в полном дампе (по умолчанию 10000); отброшенные считаются в `truncated.blocks` |
| `CVN_ARTIFACT_KEEP=N` | глубина ротации снимков `cvn-mem-1` (по умолчанию 10000) |
| `CVN_SNAPSHOT_MAX=N` | устаревший псевдоним на один релиз: задаёт оба лимита сразу и печатает предупреждение; новые переменные имеют приоритет |
| `CVN_SAMPLE=1` | включить семплирующий профайлер `cvn-sample-1` (по умолчанию выключен) |
| `CVN_SAMPLE_MS=N` | период семплирования на воркера в миллисекундах (по умолчанию 10) |

Сброс процедурных таймеров для live-дампа задаётся `--reset` у
`cvn snapshot ... prof`; флаг `CVN_PROF_RESET_AFTER_DUMP` пока не реализован.

### MCP-сервер

`python tools/cvn-mcp/server.py` — минимальный JSON-RPC 2.0 MCP-сервер поверх
stdio (`initialize`, `tools/list`, `tools/call`). Базовые инструменты:
`cvn_check`, `cvn_build`, `cvn_run_observe`, `cvn_snapshot`, `cvn_memdiff`,
`cvn_analyze`, `cvn_bench`, `cvn_explain`; управление запуском:
`cvn_start` (неблокирующий `run --observe --json`, env — только `CVN_*`,
возвращает `cvn-run-1`), `cvn_stop` (вежливо, затем принудительно),
`cvn_artifact` (чтение файла по имени или схеме с проверкой схемы),
`cvn_wait_artifact` (ожидание файла по маске), `cvn_run_simple` (короткий
запуск до завершения с `exitCode`, `stdout`, `stderr`). Сервер вызывает
`bin/cvn.exe` (или `CVN_BIN`) и возвращает stdout команды (JSON схемы) как
MCP `content`. `cvn_snapshot` принимает `pid`, `kind` (`mem|prof|sample|stats|all`),
`label`, `reportDir` и `reset` (`--reset` для live-дампа профиля); для снимка
`prof` процесс должен быть запущен с `CVN_SNAPSHOT_ENABLE=1` и `CVN_PROF=1`.
Сквозные smoke-тесты: `python tests/observe_mcp_smoke.py` (старые инструменты)
и `python tests/observe_mcp_start_smoke.py` (цикл `cvn_start` → ... → `cvn_stop`);
оба запускаются из `tests/observe_smoke.ps1`, если найден `python`.

### Ограничения текущей реализации

- Барьер stop-the-world реализован для воркеров исполнителя: перед сборкой
  `cvn-mem-1` они встают на точке безопасности (верх `worker_loop`, между
  задачами) и возобновляются после записи снимка. Ожидание — не дольше 50 мс;
  при таймауте (например, задача занята долгим счётом без парковки) или при
  живых пользовательских OS-потоках мимо исполнителя снимок честно получает
  `"consistent": false` и `barrierPauseUs: 0`. На тестовых фикстурах и
  `echo_server` пауза — доли миллисекунды (`barrierPauseUs` в снимке); на
  нагрузочной фикстуре `tests/fixtures/observe_heap.conv` (25 000 → 50 000
  живых блоков) — 2,1 и 3,1 мс (≤ 5 мс), обход живого списка линеен по числу
  блоков.
- POSIX-ветка `SIGUSR1/2` не проверялась на POSIX-раннере.
- Неблокирующий `run --json` на POSIX не получает код выхода чужого процесса:
  `cvn-run-result.json` пишется с `exitCode: null` (на Windows код доступен).
  Внутренняя команда `_wait-run` не является публичным контрактом.
- `cvn-sample-1` семплирует кооперативно: период `CVN_SAMPLE_MS` на воркера
  (прореживание — каждая 64-я задача/парковка), сэмпл снимается в
  `switch_to_sched` (стек фибры ещё активен, поэтому в folded-стек попадают
  `.conv`-процедуры задачи) и в `worker_loop`. Встроенная карта процедур
  (`cvn_map_procs`) эмитится в образ и в release, поэтому `.conv`-кадры
  расшифровываются и в release-сборке (при `-O2` часть мелких процедур
  встраивается). `stacks[].frames` — массив имён кадров стека; `hotProcs`
  строится только по расшифрованным `.conv`-кадрам (без меток задач):
  `selfPct` — доля сэмплов, где процедура — внутренний расшифрованный кадр,
  `totalPct` — доля сэмплов, где процедура встречается в стеке, `file`/`line` —
  из карты процедур. На Windows сборка идёт с `-ffunction-sections`, и порядок
  секций в образе не совпадает с порядком модулей в `cvn_map.c`, поэтому часть
  кадров других модулей (например, `core/fiber/net`) в сэмплах может быть
  `external` или приписана соседнему символу; сверка с debug-таймерами
  `echo_server` качественная: семплер видит `echo_server_main`/`echo_server_handle`
  (`totalPct` 100%), а debug-таймеры (exclusive) дают `net_readInto` 70,1%,
  `echo_server_handle` 14,2%, `emitNum` 7,5%, `echo_server_main` 4,6%,
  `net_write` 3,5%. Измерено: `bench/fiber_spawn` (N=1 000 000) — ~0% к времени;
  `bench/echo_server` (release, conns=64, msgs=200, 6 повторов) — медиана qps в
  пределах шума (≤2%).
- `cvn analyze` содержит стартовый набор правил; фикстуры всех дефектов и
  freeze-тест `cvn-analysis-1` добавлены в `tests/tester.nim`. Связка
  `bench-regression` с `cvn bench --baseline` работает на живом прогоне:
  `cvn analyze` читает `cvn-bench-diff.json` (`cvn-bench-diff*.json`) и порог из
  `thresholdPct`; в evidence гипотезы добавляется `journal` — сводка последней
  сборки из `cvn-journal.jsonl` (`file`, `entries`, `stages[]`, `status`, `ts`,
  `entry`, `release`), если журнал есть в каталоге анализа, `CVN_REPORT_DIR`
  или `build/`.

## Чего не делать

- Не парсить stderr регулярками и не добавлять флаги в `build` наугад ради
  «подбора» — ошибка уже есть в `errors[]` с кодом и подсказкой.
- Не править код при коде выхода 2 или 64 — это сбой инструмента или вызова.
- Не заставлять агента парсить текстовый отчёт об утечках: включить
  `CVN_DEBUG_LEAK_JSON=1` и читать `cvn-leak.json`.
- Не игнорировать `warnings[]` при exit 0: лишний `try` и `catch` без `else` —
  тоже дефект.
