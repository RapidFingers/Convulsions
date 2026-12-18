# Руководство для ИИ-агента: проверка и диагностика Convulsions

Короткий контракт инструментов: что запускать, что читать и что считается
готовым кодом. Текстовый вывод компилятора остаётся для человека; машинный
интерфейс — флаг `--diagnostics=json`.

## Команды

```console
cvn check <entry.conv> [флаги разрешения модулей] [--diagnostics=json] [--lint]
cvn build <entry.conv> -o build/app [--leak-check=fail] [--diagnostics=json]
cvn run   <entry.conv> [-- <args>]
cvn explain <E-...|W-...>
```

`cvn check` проходит стадии `build` до кодогенерации: импорт модулей →
семантика → HIR → эффекты → изоляция → пулы. C-компилятор, рантайм и линковка
не нужны — check работает в окружении без gcc.

Флаги разрешения модулей у `check` те же, что у `build`: `--path=DIR`,
`--library=NAME=DIR`, `--define=NAME`, `--profile=system`.

## Коды выхода

| Код | Значение | Что делать агенту |
|---|---|---|
| 0 | проверка/сборка прошла | прочитать `warnings[]` в JSON; непустой список — исправить |
| 1 | диагностика компилятора (ошибка в коде или E-CLI) | исправить по `errors[]` (`code`, `file`, `line`, `col`, `hint`) |
| 2 | внутренняя ошибка компилятора; непойманная паника/assert в программе (в stderr `panic: …` и, в debug, `at <файл:строка>`) | для ошибки компилятора код не трогать, сообщить о сбое; для паники — читать `cvn-report.json` (`reason: "panic"`) и строки `at`/`fiber` |
| 3 | утечка памяти в debug-сборке (`--leak-check=fail` или `CVN_DEBUG_FAIL_ON_LEAK=1`); ошибка аллокатора | прочитать `cvn-report.json` (`reason: "leak"` или `"allocator"`) и `$CVN_REPORT_DIR/cvn-leak.json` (по умолчанию `build/`): `sites[]` с `tag`, `where`, `count`, `bytes` |
| 64 | ошибка командной строки (E-CLI, неизвестная команда) | исправить вызов: флаг, путь, значение |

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
     "endLine": 11, "endCol": 11, "msg": "лишний try: внутри {.propagate.} ошибка разворачивается сама",
     "hint": "уберите try: внутри {.propagate.} ошибка разворачивается сама, включая await"}
  ]
}
```

Поля: `code` — код диагностики (объяснение: `cvn explain <код>`);
`file/line/col` — позиция 1-based; `endLine/endCol` — конец фрагмента
(`endLine=line`, `endCol=col`, если конец неизвестен); `hint` — готовая
подсказка правки; `fixits` — массив машинных правок (может быть пустым).
Элемент `fixits`: `{"file", "line", "col", "endLine", "endCol", "text"}` —
заменить спан `[line:col, endLine:endCol]` в `file` на `text`. Правки сейчас
заполняются для `E-FAIL-CODE` (числовой литерал 1..13 → `error.<Имя>`),
`E-ERROR-CODE` (имя кода в другом регистре → каноническое `error.<Имя>`) и
`E-GENERIC-ARG-COUNT` (вызов `fail(...)` без типа → вставить `[void]`).

При ошибке в `errors[]` одна запись (анализ останавливается на первой ошибке),
`warnings[]` может быть пуст. При успехе `errors: []`, а `warnings[]` содержит
предупреждения (например, `W-CATCH-NO-ELSE` и, с `--lint`, `W-TRY-*`).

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
  "logTail": [ "INFO  tail-one", "INFO  tail-two" ]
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

`backtrace` — кадры стека на момент отчёта (до 32, от точки вызова вниз):
`{ addr, kind, proc?, site? }`. `addr` — адрес возврата (`0x…`); `kind` —
`conv` (адрес попал в процедуру `.conv` по встроенной карте: есть `proc` —
C-имя процедуры — и `site` — `файл:строка` объявления) или `external`
(рантайм, CRT, система — только `addr`). Кадры сняты с того стека, где
случился сбой (в т.ч. с фибры), поэтому `kind: "conv"` даёт цепочку вызовов
`.conv` (`inner → middle → main`). В сигнальном пути `backtrace` пуст, а без
встроенной карты (release без `--line-map`) все кадры — `external`.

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

## Переменные окружения

| Переменная | Назначение |
|---|---|
| `CVN_CACHE_DIR` | каталог кэша объектов компилятора |
| `CVN_DEBUG_FAIL_ON_LEAK=1` | утечка памяти в debug-сборке завершает процесс кодом 3 |
| `CVN_DEBUG_LEAK_JSON=1` | писать `cvn-leak.json` (схема `cvn-leak-1`) при завершении и на exit 3 |
| `CVN_REPORT_DIR` | каталог машинных отчётов (`cvn-report.json`, `cvn-leak.json`, `cvn.map.json`); по умолчанию рядом с бинарником / `build/` |
| `CVN_ARENA_STATS=1` | при `arenaReset`/`destroy` печатать в stderr трафик арены: `[arena] reset\|destroy: traffic=… byte(s), allocs=…, since_reset=… byte(s)`; `(not reset)` — область уничтожена без сброса |
| `CVN_STATS=1` | счётчики fiber-исполнителя (строка `key=value`) |
| `CVN_WATCHDOG_MS` | порог watchdog зависших фибр (debug) |
| `CVN_LOG_LEVEL`, `CVN_LOG_TARGET` | уровень и приёмник журнала рантайма |

## Чего не делать

- Не парсить stderr регулярками и не добавлять флаги в `build` наугад ради
  «подбора» — ошибка уже есть в `errors[]` с кодом и подсказкой.
- Не править код при коде выхода 2 или 64 — это сбой инструмента или вызова.
- Не заставлять агента парсить текстовый отчёт об утечках: включить
  `CVN_DEBUG_LEAK_JSON=1` и читать `cvn-leak.json`.
- Не игнорировать `warnings[]` при exit 0: лишний `try` и `catch` без `else` —
  тоже дефект.
