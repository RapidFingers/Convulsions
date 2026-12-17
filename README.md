# Convulsions

**Простой компилируемый язык для системного кода: вы управляете памятью,
ошибки не прячутся, а конкурентность не требует скрытого сборщика мусора.**

Convulsions компилируется в C11 и работает поверх небольшого C-рантайма.
Никакой магии: один C-файл на модуль, явный аллокатор, ошибки возвращаются
как значения, а не бросаются из ниоткуда.

```console
$ nimble build
$ bin/cvn run examples/hello.conv
hello, convulsions
```

## Зачем этот язык

### Память видна и управляется вами

Нет сборщика мусора. Нет скрытых аллокаций. Аллокатор — обычное значение,
которое вы передаёте в функцию. Выделение и освобождение — явные вызовы.

```conv
{.profile: system.}
import core/mem
import core/console

proc main(): !void =
  let a = cAllocator()
  let p = try a.create(Point)
  defer: a.free(p)
```

`defer` выполнит очистку при любом выходе из процедуры. `errdefer` — только
при выходе с ошибкой. Компилятор не отслеживает владение — освобождает тот,
кто выделил.

### Ошибки невозможно не заметить

Функция возвращает `!T` — «либо значение, либо ошибка». Это не исключение:
ошибка — обычное значение, которое вы видите в типе и обязаны куда-то деть.
Молча потерять её нельзя.

Три способа распорядиться ошибкой:

- **Передать наверх** — пометить функцию `{.propagate.}`. Тогда любой
  непокрытый код ошибки автоматически уходит вызывающему, как будто вы
  написали `try` на каждом вызове. Самый короткий способ написать
  «эта функция тоже может ошибиться»:

  ```conv
  proc readCode(): !int {.propagate.} =
    let r = rune(65)      # !Rune
    return int(r)         # ошибка уходит наверх сама
  ```

- **Поймать на месте** — постфиксный `catch:` сразу после вызова. Ветки
  разбирают конкретные коды; `else` ловит всё остальное. Если ветку не
  написали, а код пришёл — он уходит наверх (в `!T`-функции) или не
  компилируется (в функции без `!T` — там `else` обязателен).

  ```conv
  let n = readInto(c, buf.slice()) catch:
    error.Closed => break
    error.WouldBlock => continue
    else => propagate
  ```

- **Поймать целый регион** — `try:` в начале блока, `catch:` в конце.
  Внутри блока компилятор сам вставляет проверку после **каждого** вызова,
  который возвращает `!T` — писать `try` на каждой строке не нужно.

  ```conv
  proc serve(c: Socket): !void {.propagate.} =
    while true:
      try:
        let n = readInto(c, buf.slice())    # проверка вставлена компилятором
        try write2(c, buf.view(n), n)       # и здесь тоже
        stats.served = stats.served + 1
      catch:
        error.WouldBlock =>
          sleep(1)
          continue
        error.Closed => break
        else => propagate
  ```

  Как это работает: после каждого вызова компилятор кладёт статический
  `if (...) goto` на метку обработчика — без раскрутки стека, без аллокаций,
  без скрытого рантайма. Проверки видны в `--emit-c` и `--dump-ast`.

  Правила региона, коротко:

  - Регион — оператор, значения не даёт. `let x = try: ... catch: ...`
    не компилируется. Возвращайте значение из процедуры или из ветки
    через `return`.
  - Ветки — те же, что у постфиксного `catch:`: `error.<Code> => ...`,
    `else => ...`. Действие ветки — выражение, `break`, `continue`,
    `return ...`, `propagate`.
  - В процедуре без `!T` обязателен `else` (иначе ошибку можно было бы
    потерять молча — компилятор не даёт). В `!T`-процедуре непокрытые
    коды уходят наверх.
  - `defer` внутри региона срабатывает при выходе из процедуры (не при
    переходе в `catch:`). `errdefer` — только при выходе из процедуры
    с ошибкой; локально пойманная ошибка его не запускает. Поэтому
    пойманную в регионе ошибку можно обработать и продолжить — очистка
    не сработает раньше времени.

  Полный разбор с примерами — [error_levels.conv](examples/error_levels.conv).

### Конкурентность без скрытого GC

`spawn` кладёт задачу в планировщик. `await` ждёт результат. Сокеты и
каналы паркуют фибру в event loop — поток в это время занят другой работой,
а не блокирован.

По умолчанию действует `{.threads: fiber.}`: impure-задачи исполняются
на выделенном воркере (serial lane) по одной, поэтому общий изменяемый
state безопасен **без `Mutex`**. Чистые задачи, которые компилятор признал
безопасными (или помеченные `{.pure.}`/`{.lockfree.}`), идут параллельно на
остальных воркерах. Общие счётчики/флаги — через `core/atomic`:

```conv
import core/atomic
import core/mem

proc count(p: AtomicInt, n: int): !void =
  var i = 0
  while i < n:
    discard atomicIntAdd(p, 1)
    i = i + 1

var hits = try atomicIntNew(cAllocator(), 0)
let t = spawn count(hits, 1000)
try await t
assert(atomicIntLoad(hits) == 1000)
```

- `{.pure.}` — проверяемая чистая функция (scalar/atomic-параметры, без
  эффектов); `{.lockfree.}` — доверенное обещание для слоёв с внешней
  синхронизацией (например, БД).
- `--fiber-workers=N` (alias `--workers`) задаёт **общее** число воркеров всех
  доменов; по умолчанию
  берётся число логических процессоров (среза до 4 ядер больше нет), при `N=1`
  параллелизма нет. Уже запущенные задачи остаются на своём воркере, а ещё не
  начатые параллельные задачи могут сниматься кражей — поэтому параллельная
  задача иногда исполняется и на воркере 0, если он свободен. Синхронный
  file/sqlite/FFI держит serial lane своего домена — для I/O используйте async
  API, а для блокирующих вызовов — отдельный домен. Домены объявляются без
  прагм: `let db = domain N` создаёт семейство из N доменов, а сайт `spawn`
  выбирает цель явно или наследует домен:
  ```conv
  let lane = domain 4
  proc dbQuery(n: int): !int =
    return n + 1
  proc main(): !void =
    let t = spawn in lane: dbQuery(41)     # наименее загруженный домен
    let t2 = spawn in lane[2]: dbQuery(1)  # жёстко по индексу
    let t3 = spawn dbQuery(2)              # домен вызывающего
  ```
  Поддержаны спецификации `domain N`, `domain N%`, `domain cpu`, строковые
  `"N"`/`"N%"`/`"cpu"` и `const`-спецификации (`const spec = "cpu"` затем
  `domain spec`); число ядер для `cpu`/`%` задаёт `--cvn-nproc=N`, иначе
  берётся число логических ядер сборочной машины. Динамическое выражение
  `domain(expr)`, TOML-конфиг и блочная форма `in db:` — следующие шаги
  этапа 1 (контракт в [LANGUAGE.md §9.3](docs/LANGUAGE.md)). Старые
  `{.pool.}`/`{.poolsize.}` работают в v0.x и печатают `W-POOL-DEPRECATED` с
  заменой. Наследование домена не даёт CPU-параллелизма: задача остаётся на
  serial lane своего домена; `poolId()` — только отладочный помощник.
  Пересечение доменов — только `await` и каналы; подробности и контракт
  владения буферами — [LANGUAGE.md §9.3](docs/LANGUAGE.md). Диагностика —
  `--dump-pools`, watchdog в debug-сборке (`CVN_WATCHDOG_MS`).
  `--fiber-loop-workers=N` (1..16, по умолчанию 1) — число потоков event loop: сейчас Windows (несколько `GetQueuedCompletionStatus` на одном IOCP); на POSIX пока один epoll-поток.
- Подробности и ограничения — в [LANGUAGE.md §9.1](docs/LANGUAGE.md).

```conv
let p = spawn producer(ch)
let c = spawn consumer(ch)
discard await p
let total = await c
```

Файлы тоже умеют асинхронный путь: `openFileAsync` паркует фибру, пока идёт
ввод-вывод (на Windows — overlapped I/O через общий порт завершения с
сокетами). Он живёт в fiber-модуле `core/fiber/asyncfile`; синхронный
`openFile` и `core/file` работают везде и не тянут fiber-рантайм.

Ручные ОС-потоки — режим `{.threads: threads.}`: планировщика нет, поток создаёт
ОС, синхронизация — `Mutex`, `CondVar`, `Once`, `Semaphore` из `core/threads/sync`:

```conv
{.profile: system.}
{.threads: threads.}
import core/mem
import core/threads/thread
import core/threads/sync

type Counter = object
  m: Mutex
  n: int64

proc worker(ctx: pointer): !void =
  let c = ptrCast[Counter](ctx)
  try mutexLock(c.m)
  c.n = c.n + 1
  try mutexUnlock(c.m)

proc main(): !void =
  let a = cAllocator()
  let c = try a.create(Counter)
  defer: a.free(c)
  c.m = try mutexNew(a)
  c.n = 0
  let t = try start(a, worker, c, 0)   # ptr Counter -> pointer
  try join(t)                          # ошибка тела и Panic — здесь
  assert(c.n == 1)
  c.m.destroy()
```

`join` возвращает ошибку тела (и `error.Panic` с текстом в `panicMessage()`),
`detach` отпускает хендл сразу. Fiber-модули в threads недоступны
(`E-THREADS-CONFLICT`), асинхронный файл — только через `core/fiber/asyncfile`.
Подробности и ограничения — [THREADS.md](docs/THREADS.md), запускаемый
пример — [examples/threads.conv](examples/threads.conv), плагин в
DLL/so с C-хостом — `examples/threads_dll/`.

### Структура стандартной библиотеки

Модули стдлиба разложены по режимам исполнения:

- `stdlib/core/*.conv` — общие модули (`core/mem`, `core/string`, `core/console`, `core/io`,
  `core/file`, …): работают и в `fiber`, и в `threads`;
- `stdlib/core/fiber/*.conv` — fiber-модули, импортируются как `core/fiber/*`
  (`core/fiber/net`, `core/fiber/http`, `core/fiber/sync`, …); в threads
  недоступны;
- `stdlib/core/threads/*.conv` — threads-модули (`core/threads/thread`, `core/threads/sync`);
  в fiber недоступны.

Режим по умолчанию называется `fiber` (прежнее имя `fiber-sync`), режим
ОС-потоков — `threads` (прежнее имя `raw`). Переименования жёсткие, без alias:
`{.threads: fiber-sync.}` и `{.threads: raw.}` — `E-THREADS-MODE` с подсказкой.

### Библиотеки на Convulsions

Внешняя библиотека подключается именованным корнем:

```console
$ bin/cvn build app.conv --library=liba=libs/liba --library=libb=libs/libb
```

Раскладка библиотеки:

```text
libs/liba/
  liba.conv      # фасад: import NAME находит этот файл (или init.conv)
  api.conv       # import liba/api
  types.conv
```

Внутри библиотеки импорты можно писать относительно (`import api`) — загрузчик
канонизирует модуль как `liba/api`, поэтому одинаковые внутренние имена в
разных библиотеках не конфликтуют. Публичная поверхность задаётся фасадом:

```conv
# libs/liba/liba.conv
import api

export from api          # все публичные имена api
# или выборочно:
# from api import Client, connect
# export Client, connect
```

Потребитель может импортировать библиотеку целиком, только выбранные имена
или как пространство имён:

```conv
import liba                       # плоские экспорты фасада
import libb/api as b              # только b.Client, b.connect
from liba/api import Client as C  # выборочно и с переименованием
```

Одинаковые `Client` и `connect` в двух библиотеках разрешаются алиасами:
`a.Client`/`b.Client`, `a.connect`/`b.connect`. Unqualified-импорт двух таких
модулей — `E-DUP-SYMBOL` с подсказкой. Квалифицированные имена работают в
выражениях, вызовах и типах; `export api` публикует пространство имён, а
`export from path` реэкспортирует модуль. `--path` тоже можно повторять
(первое вхождение заменяет пути по умолчанию), но имя библиотеки надёжнее:
оно фиксирует префикс модулей.

### Итераторы и коллекции в `for`

Концепт `Iterator[T]` — это один метод `next(): Option[T]`. `seq`, `Slice`,
`string` и `Buffer` итерируются напрямую, без импорта концепта.

```conv
for x in xs:              # seq[int] -> int
  sum = sum + x

for b in "abc":           # string -> byte
  bytes = bytes + int(b)
```

### Плоский C11-бэкенд

Один C-файл на модуль, отдельный заголовок на модуль, инкрементальная сборка
объектов. Линковка с C — через `{.importc.}` без FFI-обёрток. Неиспользуемые
функции удаляются линкером. Кэш объектов: повторная сборка без изменений —
только линковка, без `cc -c`.

### Данные без копий

`Slice[T]` / `Slice[byte]` и `Buffer` заменяют `string`/`ptr char` в бинарных
API. Срез seq — zero-copy и read-only. HTTP-заголовки и тело — те же срезы.

### UTF-8 и generics — без сюрпризов

Строки хранят UTF-8 с длиной в байтах и NUL-инвариантом; `Rune` работает с
Unicode. Дженерики мономорфизируются — каждый `Box[int]` и `Box[string]` это
отдельный C-тип, без стирания типов в рантайме.

## Быстрый старт

```console
$ nimble build
$ bin/cvn run examples/hello.conv
$ bin/cvn run examples/objects.conv
$ bin/cvn run examples/collections.conv
$ bin/cvn run examples/iterators.conv
$ bin/cvn run examples/fibers.conv
$ bin/cvn run examples/threads.conv
$ bin/cvn run examples/threads_sync.conv
$ bin/cvn run examples/threads_panic.conv
$ bin/cvn run examples/echo.conv
$ bin/cvn run examples/http_server.conv
$ bin/cvn run examples/file_io.conv
$ bin/cvn run examples/time_demo.conv
$ bin/cvn run examples/logging.conv
$ bin/cvn run examples/regex.conv
$ bin/cvn run examples/graceful_server.conv
$ bin/cvn run examples/cli.conv -- --verbose -o out.txt a.txt
$ bin/cvn run examples/https_server.conv
$ curl -k https://127.0.0.1:8443/hello
```

Без `-o` бинарник собирается в `build/` (`build/<имя>.exe`, `--lib` —
`build/<имя>.dll`/`.so`), поэтому примеры не мусорят корень дерева исходников.

По умолчанию — debug: `-O0 -g3`, глобальный debug-аллокатор,
redzone/double-free/leak tracking; утечки печатаются на выходе, но код
возврата не меняют. `--release` — `-O2`, без tracking. Строгий режим:
`--leak-check=fail` при сборке или `CVN_DEBUG_FAIL_ON_LEAK=1` при запуске —
тогда утечка даёт exit 3 (`env=0` перекрывает strict).

## Hello

```conv
{.profile: system.}
import core/console

proc main(): !void =
  try println("hello, convulsions")
```

## Форматированный вывод

`print` — встроенный, импорт не нужен: шаблон и значения, запись в stdout.

```conv
proc main(): !void =
  try print("name = {}, port = {}", name, port)
  try print("{0} + {0} = {1}", port, port * 2)
```

`{}` берёт следующий аргумент, `{N}` — явный индекс, `{{`/`}}` — литеральные
скобки. Шаблон обязан быть строковым литералом; типы v1 — `int`, `string`,
`bool`.

## Что уже работает

| Возможность | Статус |
|---|---|
| `system`-профиль, C11, gcc, плоский набор C-единиц | да |
| Инкрементальная сборка: кэш объектов, выборочный runtime | да |
| Объекты, `ptr T`, `addr`/`unsafeAddr`, `create`/`free`, `defer`/`errdefer` | да |
| Аллокаторы и debug-проверка утечек | да |
| Дженерики (мономорфные) | да |
| UTF-8-строки, `Rune` | да |
| `!T`, `try:`, `{.propagate.}`, `catch:`, регион `try:`…`catch:` | да |
| `when defined(OS)`: условная компиляция, `--define`/`--target-os` | да |
| `const`: модульные и локальные compile-time значения | да |
| `enum`: ординалы, явные значения, `Type.member` | да |
| `case`/`of`/`else`: ветвление по int/char/bool/string/enum | да |
| Fibers, `spawn`/`await`, `sleep` | да |
| Serial lane: impure-фибры на одном потоке без `Mutex` | да |
| Lock-free задачи (`{.pure.}`/`{.lockfree.}`) и `core/atomic` | да |
| `Channel` (ограниченный, строки) | да |
| TCP IPv4-сокеты (Windows: IOCP, POSIX: epoll) | да |
| Адрес клиента: `peerAddr(a, s)`, `Request.remoteAddr` | да |
| `Slice[T]`, `Slice[byte]`, `Buffer` | да |
| `seq[T]`, `Table[K,V]` (хеш-таблица с цепочками) | да |
| `int8..uint128`, `float64`, `distinct`-типы | да |
| Битовые операторы `& | ^ ~ << >>` (int и intN/uintN до 64 бит) | да |
| `Option[T]`, концепт `Iterator[T]`, `for` по коллекциям | да |
| HTTP/1.1 (keep-alive, pipelining, chunked, router) | да |
| `{.derive: json.}`, `toJson`/`fromJson` | да |
| FFI: `importc`, `{.dynlib.}`, `var ptr`, `addr`, `nullPointer`, `{.link.}` | да |
| Динамические библиотеки: `{.dynlib.}`, `core/dynlib` | да |
| SQLite: binding + системный runtime без dev-пакета | да |
| Файлы: sync `open/read/write/seek/flush/close` | да |
| Файлы: `readFile`/`writeFileAll` (целиком, бинарно) | да (`core/file`) |
| MIME и traversal-safe статика | да (`core/mime`, `core/fiber/http`) |
| Файлы: async (Windows: overlapped + IOCP) | да (`core/fiber/asyncfile`) |
| Файлы: async на Linux/macOS | нет (заглушка `error.Io`) |
| Каталоги: create/list/walk/find/move/remove/stat | да (`core/fs`) |
| Дата/время/интервалы: Time, Date, DateTime, Span | да (`core/time`; DateTime 12 байт) |
| Случайность: CSPRNG, base62-коды | да (`core/random`) |
| HTML: экранирование, builder, шаблоны | да (`core/html`) |
| Числа: formatInt/parseInt, fixed-ширины | да (`core/fmt`) |
| Строки: byte helpers, регистр ASCII, percent-decoding | да (`core/string`) |
| Query: разбор, `queryInt`/`queryGet`, `+`/`%XX` | да (`core/query`) |
| Router-контекст без глобальных переменных | да (`addRouteCtx`) |
| HTTP Response: owned body/headers через arena | да (`newResponse`) |
| HTTP reason phrases: стандартные 1xx–5xx | да (`reasonPhrase`) |
| Graceful shutdown: WaitGroup, Cancel, read timeout | да (`core/fiber/sync`) |
| Логирование: уровни, приёмники, цвета, без блокировки | да |
| Access-log: `METHOD TARGET STATUS LATENCYms` | да (`logAccess`) |
| Access-log: гарантия доставки, block/backpressure | да |
| Восстановление после panic/assert (`recover`) | да (`core/panic`) |
| Регулярные выражения: NFA (линейное время), группы, лимиты | да |
| Сигналы и graceful shutdown: Ctrl+C/SIGTERM, `awaitShutdown` | да |
| Аргументы командной строки: флаги, опции, `--help`, UTF-8 | да |
| TLS-сокеты и HTTPS (mbedtls 3.x) | да |
| SHA-1 и base64 (`core/crypto`, `core/base64`) | да |
| WebSocket: handshake, кадры, ping/pong, close | да (`core/fiber/http`) |
| Модель потоков: serial lane + lock-free задачи, `core/atomic` | да |
| Домены-пулы: `{.pool. "name".}`, свой лейн у домена, кросс-пуловые `await`/каналы | да (этап 7) |
| `{.autodestroy.}` / `{.noautodestroy.}` | да |
| `user`-профиль, VM, GC | нет |
| `for` по диапазонам, generic constraints | нет |
| `class`, `union` | нет |
| Режим threads: `{.threads: threads.}`, ОС-потоки без исполнителя | да (`core/threads/thread`) |
| threads-синхронизация: Mutex, CondVar, Once, Semaphore | да (`core/threads/sync`) |
| threads-плагин в DLL/so (`cvn build --lib`) + C-хост | да (`examples/threads_dll`) |
| Режимы `{.threads: tasks/off.}` | нет |

## Логирование

```conv
import core/log

proc handle(path: string): !void =
  logWrite(logLevelInfo(), "http", "GET ", path, "")
  if path.len > 128:
    logWarn("long request path")
```

- Уровни: `logLevelTrace/Debug/Info/Warn/Error/Off`, `logSetLevel`.
  Фильтр срабатывает до постановки в очередь; `logEnabled(level)` позволяет
  не собирать сообщение зря.
- Приёмник: `stderr` (по умолчанию), `stdout`, `file:<путь>`, `none` —
  `logSetTarget`.
- Access-log (`logAccess`) по умолчанию **гарантирует доставку**: при полном
  кольце вызов ждёт, пока writer выведет строки (backpressure), поэтому
  каждая строка попадает в приёмник. `CVN_LOG_QUEUE` (по умолчанию 128) —
  буфер всплеска, а не предел числа строк.
- Обычные записи (`logInfo`/`logWarn`/…) по умолчанию не блокируют: при
  переполнении теряются, `logDropped()` считает потери, в лог добавляется
  служебная строка. Политики независимы:
  `logSetAccessPolicy`/`logSetPolicy` и `logPolicyBlock()`/`logPolicyDrop()`,
  env `CVN_LOG_ACCESS_POLICY`/`CVN_LOG_POLICY` (`block|drop`).
- `logFlush()` блокирующий; гарантия действует до `logShutdown()`.
  Медленный/зависший приёмник в block-режиме останавливает продюсеров
  (под serial lane — impure-фибры); для lossy-поведения используйте drop.
- Консоль раскрашивается по уровню: время — серым, уровень — своим цветом,
  тег — циан. Автоопределение TTY; `NO_COLOR`/`TERM=dumb` выключают,
  `CVN_COLOR`/`CLICOLOR_FORCE` включают принудительно, `logSetColors`
  форсирует из кода. Строка — одна, ASCII-метки:
  `2026-12-02T09:42:06.123Z INFO  [tag] сообщение` (UTC;
  `logSetTimestamps(false)` убирает время).
- Окружение: `CVN_LOG_LEVEL`, `CVN_LOG_TARGET`, `CVN_LOG_COLORS`,
  `CVN_LOG_TIME`, `CVN_LOG_QUEUE`, `CVN_LOG_ACCESS_POLICY`, `CVN_LOG_POLICY`.
- На выходе очередь дочищается автоматически; `logShutdown()` — если нужно
  раньше (например, перед удалением лог-файла).
- Гранулярность: `cvnrt_log.c` линкуется только если логирование используется.

## Регулярные выражения

```conv
import core/mem
import core/regex

var re = try compileRegex(a, "([a-z]+)=([0-9]+)")
if regexFind(re, "retries=3", 0):
  let key = try regexGroupText(a, re, "retries=3", 1)   # "retries"
  let val = try regexGroupText(a, re, "retries=3", 2)   # "3"
re.destroy()
```

- Движок — Thompson NFA (Pike VM): время поиска **линейно** от текста и
  размера программы, бэктрекинга нет, `(a*)*b` на длинном тексте не вешает
  процесс. Программа и рабочая память выделяются один раз при компиляции;
  поиск не аллоцирует.
- Синтаксис: литералы, `.`, классы `[a-z]`/`[^...]`, `\d \w \s` и их
  отрицания, escapes `\n \t \xHH`, якоря `^ $ \b \B`, квантификаторы
  `* + ? {n} {n,} {n,m}` с ленивыми вариантами (`*?` и т.п.), `|`, группы
  `(...)` и `(?:...)`.
- `regexMatches` — полное совпадение строки; `regexFind(re, text, pos)` —
  поиск с позиции, смещения и группы доступны после успешного поиска
  (`regexStart`/`regexEnd`, `regexGroupStart`/`regexGroupEnd`; `-1` — группа
  не участвовала). `regexText`/`regexGroupText` копируют текст по аллокатору.
- Ошибка шаблона — `error.Invalid`; позицию первой ошибки отдаёт
  `regexErrorAt(a, pattern)` (`-1` — шаблон корректен).
- Лимиты (превышение — ошибка компиляции): программа ≤ 512 инструкций,
  групп ≤ 8, вложенность ≤ 64, шаблон ≤ 4096 байт, `{n,m}` ≤ 1000.
- Семантика **байтовая**: строка — это UTF-8 байты, `.` и классы работают с
  байтами. Для юникод-классов нужен рунный режим, его пока нет.
- `Regex` не реентерабелен: один поиск за раз (состояние последнего поиска
  живёт в объекте). Для параллельных фибер — свой `Regex` на каждого.
- Нет обратных ссылок, lookaround, именованных групп и inline-флагов
  (`(?i)`) — это ошибка компиляции с позицией.
- Гранулярность: `cvnrt_regex.c` линкуется только если регулярки используются.

## Сигналы и graceful shutdown

```conv
import core/fiber/signals

proc main(): !void =
  try installSignalHandlers()
  let l = try listen("0.0.0.0", 8080)
  let srv = spawn serve(l)   # accept-цикл в фибере
  awaitShutdown()            # Ctrl+C / SIGTERM
  l.close()                  # будит accept
  try await srv              # дожидаемся текущих задач
```

- `installSignalHandlers()` ставит SIGINT/SIGTERM (Windows: Ctrl+C,
  Ctrl+Break, закрытие консоли/logoff/shutdown). Обработчики снимаются
  `removeSignalHandlers()` или автоматически при выходе.
- Сигнал **не убивает процесс**: рантайм выставляет «запрошено завершение»
  и будит фиберы в `awaitShutdown()`. Программа сама решает, когда выйти —
  обычно из `main` после закрытия слушателей и ожидания задач (код 0).
- `shutdownRequested()` — дешёвая проверка в циклах; `requestShutdown()` —
  программный запрос (админ-эндпоинт, watchdog, тесты);
  `shutdownSignal()` (2/15/21, 0 — программный) и `shutdownCount()` —
  какой сигнал пришёл и сколько их было.
- Обработчик сигнала выполняет только async-signal-safe действия (флаг +
  пробуждение loop'а), вся работа с задачами — в потоке loop'а.
- Закрытие слушателя будит висящий `accept`: Windows — `closesocket`
  отменяет AcceptEx (`error.Cancelled`), POSIX — loop будит ожидающих
  дескриптор.
- При закрытии консоли/logoff Windows обработчик ждёт завершения до
  `CVN_SHUTDOWN_GRACE_MS` (по умолчанию 5000 мс), затем ОС завершает процесс.
- Импорт `core/fiber/signals` включает fiber-исполнитель: `awaitShutdown` паркует
  фиберу и без loop'а была бы no-op.
- Гранулярность: `cvnrt_signal.c` линкуется только если сигналы используются.

## Аргументы командной строки

```conv
import core/args

var spec = try newArgSpec(a)
try spec.addFlag("verbose", "v", "подробный вывод")
try spec.addOption("output", "o", "файл результата", "PATH")
try spec.addPositional("inputs", "входные файлы")

var args = try spec.parseArgs()
if args.helpRequested():
  try spec.printUsage()
if args.hasFlag("verbose"):
  try println(args.requireOption("output"))
```

- Объявление: `addFlag(name, short, help)`, `addOption(name, short, help,
  metavar)`, `addPositional(name, help)`; разбор — `parseArgs()`.
- Формы записи: `--name`, `--name=value`, `--name value`, `-n value`,
  `-nvalue`, склейка флагов `-abc`, терминатор `--` (дальше — только
  позиционные). Повтор опции: побеждает последнее значение.
- Доступ: `hasFlag`, `optionValue` → `Option[string]`, `requireOption` → `!string`,
  `positionalCount`/`positionalAt`/`requirePositional`. Значения заимствованы
  из `Args` — не освобождайте их вручную, уничтожайте `Args` целиком.
- `-h`/`--help` распознаются, если программа не объявила их сама:
  `helpRequested()`; печать — `printUsage()` (stdout) и
  `printUsageError()` (stderr).
- Ошибка разбора (неизвестная опция, нет значения, значение у флага) —
  `error.Invalid`, текст в `spec.errorText()`.
- UTF-8 на всех платформах: на Windows argv приходит в ANSI, поэтому рантайм
  перечитывает командную строку через `GetCommandLineW`, а не берёт `argv`.
- Сырой доступ: `rawArgsCount()`, `rawArg(a, i)`, `programName(a)`.
- Импорт `core/args` переключает `main` на `int main(int argc, char **argv)`;
  fiber-исполнитель при этом не включается.
- Отрицательные числа (`-5`) трактуются как опции — ставьте `--` перед ними.
- Гранулярность: `cvnrt_args.c` линкуется только если аргументы используются.

## TLS и HTTPS

```conv
import core/fiber/tls

let srv = try tlsServerInit("cert.pem", "key.pem")
let c = l.accept()
let sec = try tlsAccept(srv, c)      # sec — тот же сокет, но с TLS
var conn = try newHttpConn(a, sec, defaultHttpConfig())   # HTTP как обычно
```

- `core/fiber/tls` — TLS поверх обычных сокетов на **mbedtls 3.x**: сервер
  (`tlsServerInit` + `tlsAccept`) и клиент (`tlsClientInit` + `tlsConnect` или
  `tlsUpgradeClient`). HTTP-модуль про TLS не знает: `newHttpConn`,
  `readRequest`, `writeResponse` работают без изменений — так получается HTTPS.
- Рукопожатие и обмен идут на наших асинхронных операциях: колбэки mbedtls
  паркуют фиберу до завершения overlapped/epoll-операции, блокирующих потоков
  нет.
- Проверка сертификата на клиенте: `tlsClientInit(caFile, verify)`; `caFile` —
  PEM-бандл CA, `verify=false` — только для тестов и самоподписанных. Имя
  проверяется по hostname (он же уходит в SNI).
- `tlsVersion(s)` / `tlsCipher(s)` / `tlsPeerName(s)` — параметры соединения,
  `tlsLastError()` — текст последней ошибки TLS (для логов).
- Владение: `tlsAccept`/`tlsUpgradeClient` возвращают сокет с TLS; исходное
  значение — копия того же соединения, закрывать её не нужно. `close` у TLS
  отправляет `close_notify`; повторный `close` безопасен.
- Требуется установленная mbedtls 3.x. Драйвер находит её сам
  (`CVN_MBEDTLS_DIR`, затем стандартные пути вроде `C:/msys64/mingw64`); если
  не нашёл — внятная ошибка. Свои пути можно задать флагами
  `--cflags="-I<dir>/include" --ldflags="-L<dir>/lib -lmbedtls -lmbedx509 -lmbedcrypto"`.
  Установка: `pacman -S mingw-w64-x86_64-mbedtls`.
- Сертификаты — PEM-файлы: серверу нужны cert+key, клиенту CA. Системного
  хранилища Windows у mbedtls нет, поэтому для реальных сайтов нужен PEM-бандл
  (в msys2 — пакет `ca-certificates`).
- Ограничения: нет ALPN, HTTP/2, session resumption, OCSP/CRL, mTLS
  (клиентских сертификатов) и таймаутов рукопожатия/чтения. HTTP-клиента в
  проекте нет — `core/fiber/tls` даёт TLS-сокет, поверх которого можно его построить.
- Гранулярность: `cvnrt_tls.c` линкуется только если TLS используется;
  программа без `core/fiber/tls` не требует mbedtls.

## WebSocket

```conv
import core/fiber/http

proc hWs(ctx: pointer, req: Request, res: var Response): !void =
  if not wsIsUpgrade(req):
    res.status = 400
    return
  var ws = try wsAccept(responseAllocator(res), req, res, 1024 * 1024)
  defer: ws.destroy()
  defer: wsEnd(ws)
  while true:
    let f = try wsRead(ws)
    if not f.has:
      break
    if f.value.opcode == wsOpText:
      try wsSendText(ws, f.value.payload)
```

- Серверная сторона RFC 6455 в `core/fiber/http`: `wsIsUpgrade`, `wsAccept`,
  `wsRead`, `wsSendText`/`wsSendBinary`/`wsSendPing`/`wsSendClose`, `wsEnd`,
  `wsEncodeFrame` (для клиентов/тестов). Handshake сам пишет
  `101 Switching Protocols` с `Sec-WebSocket-Accept`.
- `Request.sock` отдаёт сырой сокет соединения, `Request.leftover` — уже
  прочитанные байты; `Response.hijacked` сообщает циклу, что соединение
  забрал хендлер (`writeResponse` после этого — no-op, а `wsEnd` делает
  `shutdown`, поэтому сокет закрывается ровно один раз).
- Кадры: сборка фрагментов, ping → pong автоматически, close-handshake,
  UTF-8-проверка text, отказ на unmasked-кадр (1002) и на payload больше
  `maxPayload` (1009). Серверные кадры без маски.
- `core/crypto` (SHA-1) и `core/base64` — отдельные модули;
  `wsAcceptKey(a, key)` считает accept-ключ.
- Гранулярность: `cvnrt_ws.c`, `cvnrt_crypto.c`, `cvnrt_base64.c`
  линкуются только при использовании; без фрагментов и расширений.
- Ограничения: только серверный handshake, нет permessage-deflate и
  subprotocol negotiation; broadcast-чат возможен без `Mutex` (serial lane),
  но требует аккуратного ownership соединений; WSS — через TLS-обёрнутый
  сокет (`core/fiber/tls`), отдельно не тестировался.

## CLI

```text
cvn build <entry.conv> [-o <bin>]
cvn run <entry.conv> [-- args]
cvn clean [--cache-dir=DIR] [--older-than=DAYS] [--max-size=MB] [--dry-run]
cvn version
```

Без `-o` результат уходит в `build/<имя>.exe` рядом с текущим каталогом
(`--lib` — `build/<имя>.dll`/`.so`): корень дерева исходников остаётся чистым.
Полезные флаги: `--emit-c=DIR`, `--emit-c-single=FILE`, `--lib`, `--gui`,
`--extra-c=FILE`, `--cc=gcc|clang|msvc|auto|PATH`, `--backend=c|native`,
`--cflags`, `--ldflags`, `--path` (повторяемый),
`--library=NAME=DIR`, `--runtime-path`, `--define=NAME`,
`--target-os=OS`, `--cache-dir=DIR`, `--no-cache`,
`--cache-max-age=DAYS`, `--cache-max-size=MB`, `--fiber-workers` (alias
`--workers`), `--fiber-loop-workers`, `--leak-check=report|fail`, `--stack-size`, `--dump-ast`,
`--dump-hir`, `--dump-isolation`, `--dump-pools`, `--keep-temp`, `--quiet`,
`--verbose`, `--report-propagate[=text|json]`, `--strict-propagate`,
`--no-warnings`.

`--cc` выбирает C-компилятор: `gcc`, `clang`, `msvc`, `auto`
(gcc → clang → cc → cl) или путь к компилятору. `msvc` требует Developer
Command Prompt (`vcvarsall.bat`): Visual Studio драйвер сам не ищет. TLS
(`core/fiber/tls`) под MSVC не поддерживается. `--backend=c` — путь по
умолчанию; `--backend=native` собирает x64-машинный код напрямую в COFF и
линкует его сам (`--linker=builtin`, по умолчанию) либо через `ld`. Нативный
бэкенд покрывает целочисленное подмножество языка и скалярные `float32`/
`float64` в выражениях (SSE: арифметика, сравнения, конверсии); float в
параметрах и возврате процедур пока не поддержан и останавливает сборку
кодом `E-NATIVE-FLOAT`. Актуальный список ограничений —
[docs/native/test-exceptions.md](docs/native/test-exceptions.md).

Неявные точки выхода ошибки (`catch` без `else`, auto-try в
`{.propagate.}`-функции) видны: предупреждение `W-CATCH-NO-ELSE` по умолчанию,
отчёт `--report-propagate` (text/JSON) и строгий режим `--strict-propagate`
для CI — см. [docs/ERRORS.md](docs/ERRORS.md) §5.1.

`--lib` собирает разделяемую библиотеку (`DLL`/`so`) вместо исполняемого
файла: `main` не нужен и `main.c` не генерируется, точками входа ABI
становятся экспортируемые процедуры входного модуля — `*` или `export`
(включая реэкспорт из других модулей; C-имена
`cvn_m_<module>_<proc>`), а `--extra-c=FILE` добавляет C-файлы в ту же
линковку — например, мост с `cvn_recover_call`. Библиотеки собираются только
в режиме `{.threads: threads.}`.

```console
$ cd examples/threads_dll
$ ../../bin/cvn build plugin.conv --lib --extra-c=bridge.c -o build/plugin.dll --release
```

### Стилизованный вывод

В интерактивном терминале сообщения компилятора окрашены и помечены иконками:
`➜` — стадия, `·` — подробность, `ℹ` — информация, `✓` — успех, `✗` —
ошибка. Диагностики выделяют путь, `line:col` и код ошибки.

- `NO_COLOR=1` — выключить цвета;
- `CVN_COLOR=1` (или `CLICOLOR_FORCE=1`) — включить принудительно, в том числе
  при перенаправлении в файл;
- `TERM=dumb` — выключить цвета;
- при перенаправлении вывода ANSI-коды не пишутся — логи и тесты остаются
  чистыми.

На Windows компилятор сам включает VT-обработку для stdout/stderr и UTF-8
code page; на старых консолях без VT автоматически используется обычный текст.

### Инкрементальная сборка

Компилятор генерирует отдельный C-файл и заголовок на модуль и компилирует
только достижимые процедуры — от `main` (или от экспортов входного модуля в
режиме `--lib`). Runtime разбит на мелкие единицы (core, string,
utf8, io, http, alloc/fixed/arena/stack/debug, fiber, net, channel, seq, hash,
json); они выбираются по фактически вызванным `cvn_*`-символам, а не по
фиксированному списку. Неиспользуемые функции удаляются
`-ffunction-sections`/`--gc-sections`.

```console
$ bin/cvn build examples/hello.conv --verbose
$ bin/cvn build examples/hello.conv --verbose   # cache hit для всех объектов
$ bin/cvn clean --older-than=7 --max-size=512
```

Кэш по умолчанию: `%LOCALAPPDATA%\cvn\cache` (Windows) или `~/.cache/cvn`
(Unix); каталог задаётся `--cache-dir` или `CVN_CACHE_DIR`, отключается
`--no-cache`. Подробности — [BUILD](docs/BUILD.md).

## Примеры

Каждый пример самодостаточен и запускается одной командой; без `-o` бинарник
собирается в `build/`, а не в корень проекта.

- **hello** — минимальный запуск.
- **objects** — объекты, дженерики и объекты в явной памяти: `sizeof`/`offsetof`,
  `ptr`-поля, `page`/`arena`/`debug`, владение `string`.
- **allocators** — `page`/`fixed`/`arena`/`stack`/`debug`: сброс, LIFO, redzone
  и отчёт об утечках.
- **collections** — `Seq`, zero-copy срезы и `Table`; рост, замена ключей,
  освобождение.
- **iterators** — `for` по seq/срезу/строке/буферу и свой итератор
  (`next(var it): Option[T]`), `break`/`continue`.
- **error_levels** — `!T`, `try:`/`try expr`, `catch:` с `else`, `propagate`,
  `fail`, `panic` и `recover`.
- **json** — `{.derive: json.}`, кодирование/декодирование.
- **regex** — поиск, захват групп, итерация по совпадениям.
- **file_io** — синхронный и асинхронный файловый ввод-вывод, `createDirs`,
  `listDir`/`walkDir`/`findFiles`, `removeTree`.
- **time_demo** — `now`, ISO-формат, календарь и `Span`.
- **logging** — уровни, приёмники, цвета; запись не блокирует фиберу.
- **cli** — флаги, опции и позиционные аргументы, `--help`, коды возврата.
- **sqlite** — системный runtime (`winsqlite3.dll`/`libsqlite3.so.0`), без
  `sqlite3.h` и `-lsqlite3`.
- **fibers** — `spawn`/`await` и канал: производитель/потребитель.
- **threads** — ручные ОС-потоки: `start`/`join`, счётчик под `Mutex`.
- **threads_sync** — `Mutex`+`CondVar` (ограниченная очередь), `Once`.
- **threads_panic** — атомарный счётчик, паника из `join`, `detach`+семафор.
- **threads_dll** — плагин в DLL/so без планировщика + C-хост, вызывающий экспорт
  из двух своих потоков (`build.ps1` / `build.sh`).
- **echo** — эхо-сервер и клиент в одной программе (свободный порт, фибера).
- **http_server** — HTTP/1.1 с роутером; `curl http://127.0.0.1:8080/hello`.
- **graceful_server** — эхо-сервер; Ctrl+C останавливает приём, дожидается
  клиента и выходит с кодом 0.
- **https_server** — HTTP/1.1 поверх TLS; curl -k https://127.0.0.1:8443/hello.
- **ws_echo** — WebSocket-эхо на кадрах `core/ws`.

## Миграция 0.30 → 0.31 (ABI ошибки)

Версия 0.31.0 **намеренно ломает ABI `cvn_error`**: пересоберите C-клиенты,
DLL-плагины и любые объекты, собранные под 0.30.

| Что | 0.30 | 0.31 |
|---|---|---|
| `cvn_error` | 24 байта `{int32 code; int32 _pad; uintptr_t payload; void *ctx;}` | **8 байт** `{uint16 code; uint16 origin; int32 detail;}` |
| `!int` / `!ptr` / `!u32` | 32 байта | **16 байт** |
| `!void` | 24 байта | **8 байт** (`cvn_error`) |
| `.code` | `int32_t` | `uint16_t` — читать через `cvn_error_code(e)` |
| Нагрузка | `.payload` (`uintptr_t`) | `.detail` (`int32_t`), `cvn_error_detail(e)` |
| Происхождение | нет | `.origin`, `cvn_error_origin_text(e)` |
| Отчёт об ошибке | `error[6]` | `error[Io] at file:line: сообщение` |
| `--lib` | `cvn_rt_init()` вручную в C-хосте | `cvn_lib_init()` (рантайм + таблица происхождения) |

Что делать:

1. Пересобрать C-клиенты и `.dll`/`.so` — старые объекты несовместимы.
2. В C-коде заменить `e.code` → `cvn_error_code(e)`, `e.payload` →
   `cvn_error_detail(e)`; поля `.ctx`/`.payload` удалены.
3. В `--lib`-хостах вызывать `cvn_lib_init()` вместо `cvn_rt_init()`
   (пример: [`examples/threads_dll`](examples/threads_dll)).
4. Сгенерированный `cvn_program.c` теперь всегда содержит таблицу
   происхождения `cvn_diag_table`; в рантайме появились `cvn_error_make_at`,
   `cvn_error_origin_text`, `cvn_error_text`, `cvn_rt_set_diag_table`.

Языковые изменения 0.30 → 0.31 (совместимы по ABI, но не по исходникам):

- `fail[T](...)` принимает только `ErrorCode`: `fail[void](3)` — `E-FAIL-CODE`,
  имена кодов только канонические (`error.invalid` — `E-ERROR-CODE`).
- `error.X` — значение `ErrorCode` в любом выражении; вторым аргументом `fail`
  можно передать строковый литерал сообщения (`E-FAIL-MESSAGE` для переменной).
- В `catch:` доступны `errorDetail()`, `errorMessage()`, `errorOrigin()`.
- Ошибка в `defer`/`errdefer` больше не затирает исходную и не обрывает
  остальные очистки (диагностика — `cleanup failed: …` в stderr).

## Приложения

- **LinkBox** ([projects/linkbox](projects/linkbox)) — полноценный HTTP-сервис
  коротких ссылок: SQLite, HTML, пагинация, stats, per-IP rate limit,
  WebSocket-чат, Dockerfile и приёмочные тесты (`tests/acceptance.py`).

## Документация

- [Описание языка](docs/LANGUAGE.md) — сводный компактный документ по всем
  разделам `docs/`.
- [Обработка ошибок](docs/ERRORS.md) — инструкция: `try`, `catch:`, регион
  `try:`/`catch:`, `{.propagate.}`, `defer`/`errdefer`, коды и паттерны.
- [Дизайн языка](docs/DESIGN.md) — типы, память, ошибки, ABI.
- [MVP и ограничения](docs/MVP.md) — что реализовано, примеры, тесты.
- [HTTP/1.1](docs/HTTP.md) — API, лимиты, производительность, безопасность.
- [JSON](docs/JSON.md) — derive, encode/decode, ownership.
- [FFI](docs/FFI.md) — importc, var-параметры, C-строки, link.
- [SQLite](docs/SQLITE.md) — binding, prepared statements.
- [Destroy](docs/DESTROY.md) — унифицированное освобождение.
- [Сборка](docs/BUILD.md) — единицы C, кэш объектов, выборочный runtime.
- [Тестирование](docs/TESTING.md) — кэши тестов, тайминги, `nimble testClean`.
- [Аллокаторы](docs/MEMORY.md) — выбор allocator-а, arena, debug, lifetime.
- [Асинхронный файловый I/O](io.md) — план и статус реализации (Windows:
  overlapped + IOCP; Linux: backend ещё не написан).
- [Примеры](examples) — все перечисленные выше программы.

## Лицензия

См. файл `LICENSE` в корне репозитория, если он присутствует.
