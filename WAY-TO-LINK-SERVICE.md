# WAY-TO-LINK-SERVICE.md

Оценка пригодности Convulsions для LinkBox: HTTP-сервер коротких ссылок
(создание, редирект, метаданные, удаление, HTML-страница, SQLite, graceful
shutdown).

Проверялся checkout `Langs/Convulsions`, `bin/cvn version` → `cvn 0.30.0`,
Windows, gcc 11.1.0 (MinGW). Дата проверки: 2026-12-04.

## Вердикт

**MVP на языке написать можно, но не «из коробки».** HTTP/1.1, роутер, JSON,
SQLite-binding, fibers, сигналы, CLI-аргументы, логирование, файловый
ввод-вывод, каталоги (`core/fs`), дата/время (`core/time`), CSPRNG
(`core/random`), HTML (`core/html`), числа (`core/fmt`), query-параметры
(`core/query`), статика (`core/http.serveStatic`) и условная компиляция
(`when defined`) уже есть.
**P0-блокеров больше нет** — остаются архитектурные ограничения P1.

Плюс архитектурные ограничения: глобальных переменных нет, но это больше не
блокер — контекст `App` передаётся явно через `ptr`/`addRouteCtx`; владение
`Response` закрыто `newResponse` + per-request arena. Остаются per-request
аллокатор для прочих нужд хендлера, rate limit и другие P1.

Часть бонусных уровней недоступна принципиально: per-IP rate limit (нет адреса
клиента), WebSocket (нет
модуля, SHA-1/base64 и доступа к сокету из `HttpConn`).

## 1. Что уже есть и закрывает ТЗ

| Требование | Что есть | Статус |
|---|---|---|
| HTTP-сервер, парсер, keep-alive | `core/net`, `core/http`: `listen`, `accept`, `readRequest`, `writeResponse` | есть |
| Роутинг `GET/POST/DELETE`, `:param`, `*` | `core/router`, `requestPath` отрезает query | есть |
| Query `limit`/`offset`, поиск | `core/query`: `parseTargetQueryBytes`, `queryInt`, `queryGet` | есть |
| OS-специфичный код | `when defined(windows/linux/macosx/posix)`, `--define`, `--target-os` | есть |
| Лимит тела 8 КБ и 413 | `HttpConfig.maxBodyBytes`; `defaultHttpConfig()` = 8 МиБ, нужное значение задаётся полями | есть |
| JSON-запрос/ответ | `{.derive: json.}`, `toJson`, `fromJson`, `Option[T]`; проверено на `{"url":...,"ttl_seconds":3600}` | есть |
| SQLite | `core/sqlite`: `openDb`, `prepare`, `bindText/Int`, `step`, `exec`, `busyTimeout` | binding + системный runtime |
| Конкурентность | `spawn`/`await`, пул воркеров, `Channel` | есть |
| SIGINT/SIGTERM | `core/signals`: `installSignalHandlers`, `awaitShutdown`, `shutdownRequested` | есть (с оговорками, см. 3.5) |
| CLI `--port`, `--data` | `core/args`: флаги, опции, значения по умолчанию вручную, `--help` | есть |
| Логи в stdout | `core/log`: `logSetTarget("stdout")`, `logFlush`, `logAccess` | есть access-log |
| Дата/время/TTL/лог | `core/time`: `now`, `formatTime`, `parseTime`, `Time`/`DateTime`/`Span` | есть |
| Статика | `core/http`: `serveStatic`, `resolveStaticPath`; `core/mime`: `mimeForPath`; `core/file`: `readFile` | есть, traversal-safe |
| Регулярки/валидация | `core/regex` (NFA, байтовый режим), `string.bytes()` | есть |
| UTF-8 | `runeAt`, `runeLen`, `validate` | есть |
| Ошибки как значения | `!T`, `try`, `catch:`, `{.propagate.}` | есть |

Важно: `302` и `201` как числа принимаются, `Content-Type` и произвольные
заголовки поддерживаются. Ограничение по телу 8 КБ настраивается:
`HttpConfig(maxHeaderBytes: 16384, maxBodyBytes: 8192, maxHeaders: 100)`.

## 2. P0: что осталось и что уже закрыто

### 2.1. Создание каталогов — закрыто `core/fs`

Раньше `core/file` умел только `open/read/write/seek/tell/flush/close/remove`
([stdlib/core/file.conv](stdlib/core/file.conv)), и `sqlite3_open("data/links.db")`
не создавал `data`. Теперь это закрыто модулем `core/fs`:

- `createDir` / `createDirs` / `ensureDir` (рекурсивно, идемпотентно);
- `movePath` / `renamePath`, `removePath` / `removeDir` / `removeTree`;
- `listDir`, `walkDir`, `findFiles`, `statPath` / `lstatPath`;
- `pathExists` / `pathIsFile` / `pathIsDir` / `pathIsLink`, `pathJoin` / `pathBase`.

Для файлов целиком добавлены `readFile`/`writeFileAll` (см. 3.10).

Следствие для LinkBox: `--data ./data` создаётся до `openDb`, а `removeTree`
позволяет безопасно чистить данные. Ограничения: операции синхронные,
`movePath` — в пределах тома и не перезаписывает `dst`; подробности —
`docs/LANGUAGE.md` §8.1. Исходный обход через FFI `_mkdir`/`mkdir` больше не
нужен.

### 2.2. Время — закрыто `core/time`

Раньше единственным временем был `cvn_http_date()` для заголовка `Date`
(RFC1123, без epoch). Теперь есть `core/time`:

- `Time` (Unix seconds + nanos), `DateTime`/`Date`/`TimeOfDay`, `Span`;
  поля фиксированной ширины (`uint16`/`uint8`/`uint32`), `DateTime` — 12 байт;
- `now`, `nowUnix`, `nowMillis`, `monotonicMillis`;
- `toDateTime`/`fromDateTime` (UTC), `toDateTimeAt`/`fromDateTimeAt` (явный
  offset), `formatTime`/`formatTimeAt`, `parseTime` с `Z`/`±HH:MM`;
- календарь (`addDays`, `addMonths`, `addYears`, `weekday`, `daysBetween`,
  `startOfDay`, `endOfDay`) и `Span`-арифметика;
- `formatSpan` (`12ms`, `1d2h3m4.500s`) и ISO duration.

Следствия для LinkBox: TTL/`created_at`/`last_access_at` считаются из `now()`,
access-log собирается из `formatTime`/`formatSpan`, SQLite-хак
`strftime('%s','now')` и FFI `time`/`gmtime` больше не нужны. Ограничения:
UTC, без базы зон/DST (только явный offset), год 1..9999, без leap seconds.

### 2.3. Случайность — закрыто `core/random`

В stdlib и runtime был только обход через SQLite/FFI/LCG. Добавлен
`core/random` поверх OS CSPRNG:

- Windows: `rand_s` (RtlGenRandom), без дополнительных библиотек;
- POSIX: `/dev/urandom`;
- при отказе источника — `error.Io`, без fallback на слабый PRNG;
- `randomBytes(buf: Slice[byte]): !void`, `randomBytesSeq`, `randomU64`,
  `randomU32`, `randomInt(maxExclusive)` (rejection sampling),
  `randomRange`, `randomString(a,len,alphabet)`, `randomBase62(a,len)`;
- `randomBase62(a, 7)` даёт код для короткой ссылки; request-id — `randomU64`
  или `randomBytes`.

C-юнит `test_random`, e2e `random_basic`, granularity и полный tester
проходят. SQLite `random()`, `srand`/`rand` и LCG больше не нужны.

### 2.4. HTML/шаблоны — закрыто `core/html`

Добавлен `core/html` и байтовые helper'ы в `core/string`:

- `escapeHtml(a, s)` экранирует `& < > " '` (`&amp; &lt; &gt; &quot; &#39;`);
- `Builder` (`newBuilder`, `write`, `writeEscaped`, `writeSlice`, `finish`)
  собирает HTML в `Seq[byte]` за O(n), без `concat` и O(n²);
- `Template` (`compileTemplate`, `renderTemplate`) с `{{name}}` и
  escaped-подстановками; missing key/битый шаблон — `error.Invalid`;
- `core/string`: `startsWith`, `endsWith`, `indexOf`/`indexOfFrom`, `trim`,
  `substring`, `split`, `toLower`/`toUpper` (ASCII), `percentDecode`/
  `formDecode`, `fromBytePtr`.

Страница `/` с формой и 20 ссылками теперь собирается builder'ом/шаблоном;
ручное экранирование не нужно. Ограничение: только quoted text/attribute
контекст, без JS/CSS/URL-политик и без условий/циклов в шаблоне.

E2E `html_escape`, `html_template`, `string_helpers` и полный tester проходят.

### 2.5. Числа — закрыто `core/fmt`

Добавлен `core/fmt`:

- `formatInt(a, v: int): !string` (int/int64, включая `INT64_MIN/MAX`);
- `formatU64`, `formatI32`/`U32`/`I16`/`U16`/`I8`/`U8`;
- `parseInt(s)`, `parseU64(s)`, `parseI32`/`U32`/`I16`/`U16`/`I8`/`U8`;
- только ASCII decimal; `parseInt` принимает `+`/`-`, `parseU64` — только `+`;
- синтаксис — `error.Invalid`, переполнение/диапазон — `error.Bounds`;
- `parse` не делает `trim` (пробелы/`0x`/`_` не принимаются).

Теперь access-log `201`/`12ms`, `--port 8080`, `limit`/`offset` и id
форматируются/разбираются без `toJson(int)`, FFI `atoi` и рекурсивных
`intToStr`. E2E `fmt_basic` и полный tester проходят.

## 3. Чего нет: архитектура и качество (P1)

### 3.1. Глобальных переменных нет — это решено контекстом

Верхнеуровневые `let`/`var` по-прежнему запрещены, но состояние больше не
нужно протаскивать вручную через каждый вызов или хранить в SQLite.
`App` создаётся в `main` (в `Seq[App]`/арене), а его `ptr` явно передаётся в
accept-loop и router; глобальных переменных нет.

```conv
var holder = try newSeq[App](a, 1)
defer: holder.destroy()
holder.set(0, App(db: try openDb(a, "app.db"),
                  dataDir: try concat(a, "data", ""),
                  hits: 0))
let hs = holder.asSlice()
let app = hs.data                    # ptr App

try router.addRouteCtx("GET", "/", hIndex, app)  # ptr App -> pointer
let t = spawn serve(l, router, app)  # app явный параметр
```

`ptr T` неявно приводится к `pointer` только в аргументах вызова; обратно —
`ptrCast[T](ctx)`. Время жизни `holder` — до остановки сервера/`await`;
`destroy` освобождает owned-поля `App`.

### 3.2. Router-хендлер получает контекст — `ContextHandler`

`core/router` теперь поддерживает:

```conv
ContextHandler = proc(ctx: pointer, req: Request,
                      res: var Response): !void
router.addRouteCtx(method, path, handler, ctx)
```

Хендлер разворачивает контекст:

```conv
let app = ptrCast[App](ctx)
app.hits = app.hits + 1
```

Старый `Handler`/`addRoute` остался совместимым; context-route и обычные
маршруты могут сосуществовать. Это закрывает §3.2 без closures и без
глобальных переменных. Ограничение: тип контекста не проверяется
компилятором, lifetime — на вызывающем.

### 3.3. Владение `Response` — закрыто per-request arena

`core/http` получил owned-API:

```conv
let respA = arenaAllocator(cAllocator(), 16 * 1024)
defer: respA.destroy()

while true:
  arenaReset(respA)
  let req = try readRequest(conn)
  var res = try newResponse(respA, 404)
  try res.addHeader("Location", "/x")
  try res.setContentType("text/html")
  try res.setBody("<h1>LinkBox</h1>")
  try writeResponse(conn, req, res)
```

- `newResponse` инициализирует headers/body/content-type;
- `addHeader`/`setBody`/`setBodyBytes`/`setContentType` копируют данные в
  arena запроса;
- handler не делает `newSeq[Header]`/`destroy` для body/headers;
- `arenaReset` вызывается сервером после `writeResponse`, поэтому body живёт
  ровно до записи и не становится dangling;
- старые `Response(status:..., body:...)` со static/borrowed body совместимы;
  `addHeader`/`setBody` без `newResponse` дают `error.Invalid`.

`router_e2e` проверяет body + `X-Test`, `http_owned_response` — копирование и
lifetime. Ручное владение `Response` больше не нужно.

### 3.4. Reason phrases — закрыто

`reasonPhrase` (экспортируется) знает стандартные IANA-коды 1xx–5xx:
`201 Created`, `202 Accepted`, `204 No Content`, `206 Partial Content`,
`301 Moved Permanently`, `302 Found`, `303 See Other`, `307 Temporary
Redirect`, `308 Permanent Redirect`, `403 Forbidden`, `405 Method Not
Allowed`, `409 Conflict`, `410 Gone`, `418 I'm a teapot`, `422 Unprocessable
Entity`, `429 Too Many Requests`, `502 Bad Gateway`, `503 Service
Unavailable`, `504 Gateway Timeout`, `507 Insufficient Storage` и т.д.

Неизвестный код по-прежнему даёт `"Error"`. `statusBody` получил тела для
401/403/405/408/409/410/414/415/416/422/429/500/502/503/504.

E2E `http_e2e` проверяет `HTTP/1.1 302 Found` + `Location:
https://example.com`; `http_reasons` — таблицу и fallback. `302 Error` больше
не воспроизводится.

### 3.5. Graceful shutdown — закрыто `WaitGroup`/`Cancel`/таймаутами

Добавлены:

- `core/sync`: `WaitGroup` (`newWaitGroup`, `waitGroupAdd`,
  `waitGroupDone`, `waitTimeout`) и `Cancel` (`newCancel`, `cancel`,
  `isCancelled`) — state в объекте, без глобальных переменных;
- `core/net`: `acceptTimeout`, `readIntoTimeout`, `shutdown`, `SocketSet`
  (`addSocket`/`removeSocket`/`shutdownAll`) — `shutdownAll` делает
  `SHUT_RDWR` и будит заблокированные read/write;
- `close` из другой фибры будит accept/read (POSIX close-notify, Windows
  IOCP cancellation);
- `core/http`: `HttpConfig.readTimeoutMs` и `error.Timeout` (12);
- `examples/graceful_server.conv` переписан: in-flight handlers считаются
  `WaitGroup`, активные сокеты — `SocketSet`; shutdown = close listener +
  `shutdownAll` + `waitTimeout`, затем `await` accept-loop.

Теперь последовательность:

```conv
awaitShutdown()
l.close()
conns.shutdownAll()
discard wg.waitTimeout(5000)
try await srv
```

не виснет на idle keep-alive/slowloris, дренирует нормальные запросы и не
использует module-level переменные. E2E `graceful_shutdown`, `shutdown_basic`,
`http_timeout` и C-юнит `test_sync` проходят.

### 3.6. SQLite — закрыто системным runtime

`core/sqlite` больше не требует `sqlite3.h`, `-lsqlite3` или dev-пакета.
Добавлен `runtime/cvnrt_sqlite.c`: он динамически загружает системный SQLite
и предоставляет используемые символы `sqlite3_*`.

- Windows: `winsqlite3.dll` (System32);
- Linux: `libsqlite3.so.0` (fallback `libsqlite3.so`);
- macOS: `libsqlite3.dylib`;
- при отсутствии runtime `openDb` возвращает `error.Invalid`, `errmsg` —
  `"sqlite3 runtime not found"`; сборка/линковка не падают.

`core/sqlite` только меняет pragma на `cvnrt_sqlite.h`; API `openDb`/
`prepare`/`bind`/`step`/`column*` сохранён. `bindText` копирует строку
(`TRANSIENT`), `:memory:` работает.

Добавлены `tests/fixtures/sqlite_basic.conv` (create/insert/select/errmsg) и
e2e `examples/sqlite.conv`; `tests/tester.nim` теперь покрывает SQLite.
`docs/SQLITE.md` описывает runtime и ограничения.

Ограничения binding: нет callbacks/custom functions/blob API; транзакции —
вручную (`BEGIN`/`COMMIT`), без привязки к фибере; системный SQLite может быть
старой версии. Для LinkBox достаточно одиночных `INSERT`/`UPDATE`.

### 3.7. Access-log — закрыто `logAccess`

`core/log` получил отдельный access-формат:

```conv
logAccess("POST", "/api/links", 201, 12)
# 2026-01-01T12:00:00Z POST /api/links 201 12ms
```

- ровно `TIMESTAMP METHOD TARGET STATUS LATENCYms`, без `INFO`/тега;
- UTC-секунды без миллисекунд;
- не зависит от `logSetLevel`; timestamp не отключается
  `logSetTimestamps(false)`;
- использует общий target/queue, `logFlush`/`logDropped`;
- method/target с управляющими байтами санитизируются;
- latency задаёт вызывающий (`monotonicMillis`), отрицательная → 0.

Реализовано в `runtime/cvnrt_log.c` (`cvn_log_access`), неблокирующе, в том же
кольце/потоке-logger. E2E `log_access` проверяет точный формат. Отдельный
`println`/`fflush` для access-log больше не нужен.

### 3.8. Паника/assert — закрыто `core/panic.recover`

`core/panic` добавляет границу восстановления:

```conv
recover(guardedHandler, ctx)
catch:
  error.Panic => ...
  else => propagate
```

- handler — `proc(ctx: pointer): !void` (function values поддерживают `!void`);
- `panic`/`assert` внутри handler делают `longjmp` в `setjmp`-рамку
  `recover` и возвращают `error.Panic` (13);
- `panicMessage(a)` даёт текст паники;
- рамка привязана к фибере и сохраняется при `sleep`/`await`/I/O;
- без `recover` паника по-прежнему завершает процесс с кодом 2.

Это позволяет сделать middleware-обёртку вокруг route handler: поймать
`error.Panic`, записать 500/закрыть соединение и продолжить сервер.

Важно: `defer` внутри handler при `longjmp` не выполняется. Очистку
соединения/арены держите снаружи `recover`, а внутри — только вычисления.
Это ограничение задокументировано в `docs/LANGUAGE.md`.

Тесты: `panic_recovery` (panic, assert, вложенный recover, panic после
`sleep` в фибере) и C-юнит `test_panic` проходят.

### 3.9. Строковые утилиты и query — закрыто

`core/string` даёт `startsWith`/`endsWith`, `indexOf`/`indexOfFrom`, `trim`,
`substring`, `split`, `toLower`/`toUpper` (ASCII) и percent-decoding
(`percentDecode`/`formDecode`). Для запросов добавлен `core/query`:

```conv
var q = try parseTargetQueryBytes(a, req.target)
defer: q.destroy()

let limit = try queryInt(q, "limit", 20)    # нет параметра -> 20
let offset = try queryInt(q, "offset", 0)
let search = queryGet(q, "q")               # Option[string]
if search.has:
  findLinks(app, search.value, limit, offset)
```

- `parseQuery`/`parseQueryBytes` — query-компонент; `parseTargetQuery`/
  `parseTargetQueryBytes` — полный `/path?query#frag`;
- `&`-разделители, первый `=`; пустые сегменты пропускаются, `a` без `=` —
  пустое значение, duplicate — `queryGet` берёт последнее;
- `+` → пробел, `%XX` → байт; NUL (raw или `%00`) и битый escape —
  `error.Invalid`;
- `queryInt(q, name, fallback)` — отсутствие даёт fallback, нечисловое —
  `Invalid`, переполнение — `Bounds`; знак/диапазон (`limit > 0`) проверяет
  вызывающий;
- getters возвращают заимствованные значения (`destroy()` запрещён);
  `Query.destroy()` освобождает всё.

Следствия для LinkBox: `limit`/`offset`, поиск по `q` и любые фильтры
разбираются без ручных циклов; `+`/`%XX` в поисковой строке работают.
Ограничения: только `&` (нет `;`), нет массивов (`a[]=1`), декодированные
байты не валидируются как UTF-8, path-параметры (`:code`) по-прежнему не
percent-decode — для base62-кодов это не нужно.

E2E `query_basic` и обновлённый `string_helpers` проходят.

### 3.10. Файлы и статика — закрыто

Каталоги, `stat`, `rename`, `list` закрыты `core/fs` (см. 2.1). Добавлены
path-хелперы в `core/file`, MIME в `core/mime` и traversal-safe статика прямо
в `core/http`:

```conv
# handler GET /static/*
var data = try readFile(responseAllocator(res), "public/index.html")
defer: data.destroy()                       # arena: no-op; или writeFileAll

discard try serveStatic(res, "public", req.target, 8 * 1024 * 1024)
# 200 — body/Content-Type, 404 — нет/небезопасно, 413 — больше maxBytes
```

- `readFile(a, path)` — `Seq[byte]` целиком, бинарно-безопасно (NUL можно);
  `writeFileAll(a, path, data)` — создать/усечь, записать, `flush`.
- `mimeForPath(path)` / `mimeForExtension(ext)` — static-литералы:
  `text/html; charset=utf-8`, `text/css`, `image/png`, …; неизвестное —
  `application/octet-stream`.
- `resolveStaticPath(a, root, urlPath)` — только безопасный путь:
  `?`/`#` отрезаются, `%XX` декодируется, `..`/`.`/dotfiles/`\`/`:`/
  управляющие байты/symlink-компоненты/путь > 1024 → `none`.
- `serveStatic(res, root, urlPath, maxBytes)` сам ставит `res.status`,
  `Content-Type` и body; читает файл в arena запроса через
  `responseAllocator(res)` + `setBodyOwned` (без второго копирования).
- 404 не раскрывает структуру: отсутствие, каталог, symlink, traversal и
  dotfile неразличимы. `maxBytes <= 0` — без лимита.

Ограничения: `Response` не умеет streaming/Range/ETag/Last-Modified, поэтому
файл целиком в памяти (ограничивайте `maxBytes`); авто-`index.html` и SPA
fallback нет; проверка symlink не устраняет TOCTOU — `root` должен быть
доверенным. `writeFileAll` не атомарен: атомарная запись остаётся
«temp + `renamePath`» через `core/fs`; для SQLite это не нужно (атомарность
внутри БД).

E2E `file_helpers`, `mime_basic`, `static_security`, `static_basic` проходят.

### 3.11. Условная компиляция под ОС — закрыто

Добавлен `when defined(...)` с `elif`/`else`. Ветки выбираются до загрузки
импортов и sema, поэтому OS-специфичные модули, FFI-заголовки и символы в
невыбранной ветке не требуются.

```conv
when defined(windows):
  import core/win_time
  proc ticks(): int {.importc: "GetTickCount64",
                     header: "<windows.h>", cdecl.}
elif defined(linux) or defined(macosx):
  import core/posix_time
  proc ticks(): int {.importc: "clock_gettime", header: "<time.h>", cdecl.}
else:
  proc ticks(): int = 0

proc localPick(): int =
  when defined(cvn_test):
    return 1
  else:
    return 2
```

- Встроенные define: `windows`, `linux`, `macosx`, `other`, `posix`, `debug`,
  `release`, `kernel`. `posix` истинно для `linux`/`macosx`.
- `--define=NAME`/`-d:NAME` — пользовательский define;
  `--target-os=auto|windows|linux|macosx|other` — целевой набор (по умолчанию
  ОС компилятора).
- Условие: `defined(NAME)`, `not`, `and`, `or`, `true/false`; иначе
  `E-WHEN-COND`.
- `when` — оператор/модульный элемент: на верхнем уровне допускает pragmas,
  `from/import`, `type`, `proc`, nested `when`; в процедуре — обычные операторы.
- Невыбранные ветки парсятся, но не загружают импорты и не проходят
  sema/lower/codegen; `--dump-ast`/`--dump-hir` показывают выбранный код.
- `--target-os` меняет только `defined(...)`; C-тулчейн/заголовки/линковку
  задаёт пользователь. Кросс-сборка не обещается, но один исходник теперь
  может выбирать платформенную реализацию.

Ограничения: `when` не выражение (нет `let x = when ...`), нет произвольных
const-выражений/version-check, невыбранные ветки всё равно должны быть
синтаксически корректны. `core/fs`, `core/time`, `core/random` по-прежнему
инкапсулируют платформенное в C — для них `when` не нужен.

E2E `when_basic`/`when_top`/`when_imports`/`when_import_missing`/
`when_dead_code`/`when_pragma`/`when_os` и негативные `E-WHEN-COND` проходят.

## 4. Бонусные уровни: что реально можно

| Бонус | Возможность | Комментарий |
|---|---|---|
| `/api/links/{code}/stats` | да | SQLite-запрос; поля `hits`, `created_at`, `last_access_at` |
| Пагинация `limit/offset` | да | `core/query`: `queryInt`; SQL `LIMIT/OFFSET` |
| Rate limit 10/мин с IP | **нет** | нет `remoteAddr`/`getpeername`; `Socket` — opaque, `net.conv` даёт только `localPort`. Обход: `X-Forwarded-For` за прокси (подделывается) или глобальный лимит |
| request-id | да, вручную | `randomU64`/`randomBytes` из `core/random`; UUID нет |
| CORS | да, вручную | `res.headers` + `OPTIONS`-роут |
| recovery после паники | да | `core/panic.recover` → `error.Panic` |
| SQLite-хранилище | да | системный runtime через `cvnrt_sqlite.c`; см. 3.6 |
| WebSocket `/ws` | **нет** | нет модуля, SHA-1/base64, а `HttpConn.sock` приватный — после `newHttpConn` сокет не забрать; только свой raw-парсер до `newHttpConn` |
| Dockerfile + healthcheck | возможно | нужен Linux-бинарник `cvn` (собирается Nim'ом), runtime `libsqlite3.so.0`; `bin/cvn.exe` — Windows |
| Нагрузочный тест 1000/100 | возможно | fibers справятся; SQLite сериализует записи, воркеров по умолчанию максимум 4 (`cvn_exec_run`) |

## 5. Как обойтись сейчас (минимальные рецепты)

1. **Каталог**: `core/fs` — `createDirs`/`ensureDir`; `--data` создаётся до
   `openDb` (см. 2.1).
2. **Время/TTL**: `core/time` — `now`, `timeAdd`, `diff`,
   `formatTime`/`formatSpan`; `created_at`/`expires_at` можно хранить как
   Unix seconds из `toUnix(now())`.
3. **Коды**: `randomBase62(a, 7)` из `core/random`; при `UNIQUE`-коллизии
   повторять с новым кодом. Для request-id — `randomU64`/`randomBytes`.
4. **HTML**: `core/html` — `escapeHtml`, `Builder.writeEscaped` или
   `compileTemplate`/`renderTemplate`; `toJson` для JSON-ответов.
5. **Числа**: `formatInt`/`formatU64` и `parseInt`/`parseU64` из
   `core/fmt`; без `toJson`/`atoi`.
6. **Query**: `var q = try parseTargetQueryBytes(a, req.target)`,
   `defer: q.destroy()`; `queryInt(q,"limit",20)`, `queryGet(q,"q")`;
   percent-decoding и `+` уже внутри.
7. **Статика**: `discard try serveStatic(res, app.staticDir, req.target,
   8*1024*1024)` — код/`Content-Type`/body выставляются сами; 404 для
   traversal/dotfile/symlink, 413 при превышении `maxBytes`.
8. **Контекст**: `main` держит `App` (`Db`, `dataDir`, `staticDir`, конфиг)
   в `Seq[App]`/арене, берёт `ptr App` и передаёт его в `spawn serve(l, router,
   app)`. Хендлеры регистрируются через `router.addRouteCtx(...)` и получают
   `ptrCast[App](ctx)`; собственный `dispatch` не нужен.
9. **Память ответа**: на соединение — `arenaAllocator`; на запрос — отдельная
   `respArena`; `var res = try newResponse(respA, 404)`, `writeResponse`,
   затем `arenaReset(respA)`. Не делать `defer: destroy()` на body/headers;
   для готового `Seq[byte]` используйте `setBodyOwned` (без копии).
10. **Заголовки/body**: `res.addHeader("Location", "/x")`,
    `res.setContentType(...)`, `res.setBody(...)`/`setBodyBytes(...)`; всё
    копируется в `respArena` (кроме `setBodyOwned`).
11. **Shutdown**: `installSignalHandlers`, `awaitShutdown`, `l.close`,
    `res.close = true`; для дренажа — `Channel`-семафор; помнить, что медленный
    клиент может задержать выход.
12. **Логи**: `logSetTarget("stdout")` + `logAccess(method,target,status,
    latencyMs)`; формат готовый, `logFlush` в конце.
13. **ОС**: `when defined(windows): ... elif defined(linux) or defined(macosx):
    ... else: ...`; свои флаги — `--define=NAME`, целевой набор —
    `--target-os=windows|linux|macosx|other`.

## 6. Минимальный план доработки stdlib

**P0 (закрыт):**
- `core/fs`: `createDirs`, `listDir`/`walkDir`/`findFiles`, `movePath`,
  `removeTree`, `statPath`, `pathJoin` — **выполнено**;
- `core/time`: `now`, `nowUnix`, `nowMillis`, `monotonicMillis`, `Time`/
  `DateTime`/`Date`/`TimeOfDay`/`Span`, `formatTime`/`formatSpan`,
  `parseTime`/`parseSpanIso` — **выполнено**;
- `core/random`: `randomBytes`, `randomBytesSeq`, `randomU64`/`randomU32`,
  `randomInt`, `randomRange`, `randomString`, `randomBase62` (OS CSPRNG) —
  **выполнено**;
- `core/html`: `escapeHtml`, `Builder`, `Template` — **выполнено**;
- `core/fmt`: `formatInt`, `formatU64`, `parseInt`, `parseU64`, fixed-ширины —
  **выполнено**;
- `core/string`/`core/query`: `toLower`/`toUpper`, `endsWith`,
  `percentDecode`/`formDecode`, `parseQuery`/`parseTargetQuery`, `queryInt` —
  **выполнено**;
- `core/file`/`core/mime`/`core/http`: `readFile`/`writeFileAll`, `mimeForPath`,
  `resolveStaticPath`/`serveStatic`, `setBodyOwned` — **выполнено**;

**P1 (качество и архитектура):**
- language: `when defined(...)`, `--define`, `--target-os` — **выполнено**;
- `core/http`: reason phrases 201/302/405/409/429; `newResponse` +
  `addHeader`/`setBody` (owned через per-request arena) — **выполнено**;
- `core/router`: `ContextHandler`/`addRouteCtx` — **выполнено**; per-request
  allocator в контексте можно хранить в `App`;
- `core/sync`: `WaitGroup`/`Cancel` — **выполнено**; `Mutex`/`AtomicInt` — нет;
- `core/net`: `acceptTimeout`/`readIntoTimeout`/`shutdown` и
  `SocketSet.shutdownAll` — **выполнено**; `remoteAddr` — нет;
- `core/sqlite`: системный runtime + тесты — **выполнено**; транзакции с
  привязкой к фибере и `errmsg` на statement — нет;
  внешней библиотеки;
- `core/log`: `logAccess` — **выполнено**; JSON/структурированный access-log
  и готовые метрики — нет.

**P2 (бонусы):**
- `core/websocket` (или хотя бы SHA-1/base64 и доступ к сокету);
- JSON/structured error responses (recover для паники — **выполнено**);
- Docker/CI-сборка Linux-бинарника.

## 7. Проверенные факты (чтобы не быть голословным)

- `bin/cvn.exe version` → `cvn 0.30.0`; `examples/hello.conv` собирается.
- `examples/sqlite.conv` собирается и работает через системный
  `winsqlite3.dll`; `sqlite3.h`/`-lsqlite3` не нужны.
- Верхнеуровневые `var`/`let` не компилируются: `E-UNSUPPORTED` на
  `src/cvnc/parser.nim:916`.
- HTTP 302 с `Location` отдаёт `HTTP/1.1 302 Found`; reason phrases —
  стандартные 1xx–5xx, неизвестный код — `Error`.
- `core/time` добавлен: `Time`/`Span`/`Date`/`TimeOfDay`/`DateTime`, `now`,
  ISO-формат/разбор, календарь и `Span`-арифметика; поля — `uint16`/`uint8`/
  `uint32`/`int64`, `DateTime` — 12 байт; C-юнит `test_time`, фикстуры
  `time_basic`/`time_format`/`time_span` и пример `time_demo` проходят.
- Добавлены `int8..uint128`, `float64` и `distinct`-типы; это снимает
  неоднозначность `int` и позволяет типизировать поля времени.
- `core/fs` добавлен: `createDirs`/`listDir`/`walkDir`/`findFiles`/`movePath`/
  `removeTree`/`statPath`; C-юнит `test_fs`, фикстуры `fs_basic`/`fs_find`/
  `fs_errors` и пример `fs_walk` проходят.
- `fromJson[Req]` с `Option[int]` и `toJson(42)` работают.
- `core/random` добавлен: OS CSPRNG, `randomBytes`/`randomInt`/`randomBase62`;
  C-юнит `test_random`, фикстура `random_basic` и granularity проходят.
- `core/html` добавлен: `escapeHtml`, `Builder`, `Template`; e2e
  `html_escape`/`html_template`/`string_helpers` проходят.
- `core/fmt` добавлен: `formatInt`/`formatU64`/`parseInt`/`parseU64` и
  fixed-ширины; e2e `fmt_basic` проходит.
- `core/query` добавлен: `parseTargetQueryBytes`/`queryInt`/`queryGet`,
  `+`/`%XX`-декодирование, `error.Invalid` на битый escape; `core/string`
  получил `toLower`/`toUpper`/`endsWith`/`percentDecode`/`formDecode`.
  e2e `query_basic` и `string_helpers` проходят.
- `core/file`/`core/mime`/`core/http` статика: `readFile`/`writeFileAll`,
  `mimeForPath`, `resolveStaticPath`/`serveStatic`, `setBodyOwned`;
  traversal/`%2e%2e`/dotfile/symlink → 404, лимит → 413. E2E
  `file_helpers`/`mime_basic`/`static_security`/`static_basic` проходят.
- `when defined(...)`: условные imports/declarations/statements отбрасываются
  до sema; define `windows`/`linux`/`macosx`/`posix`/`debug`/`release`/`kernel`,
  `--define` и `--target-os`; E2E `when_basic`/`when_top`/`when_imports`/
  `when_import_missing`/`when_dead_code`/`when_pragma`/`when_os`,
  негативные `E-WHEN-COND` проходят.
- `core/panic`: `recover(handler, ctx)` ловит `panic`/`assert` как
  `error.Panic` (13), `panicMessage` даёт текст; работает и после `sleep` в
  фибере; e2e `panic_recovery`, C-юнит `test_panic` проходят.
- `core/log`: `logAccess` даёт `TIMESTAMP METHOD TARGET STATUS LATENCYms`
  (UTC-секунды, без уровня/тега); e2e `log_access` проходит.
- `core/sync` и таймауты: `WaitGroup`/`Cancel`, `acceptTimeout`/
  `readIntoTimeout`/`SocketSet.shutdownAll`, `HttpConfig.readTimeoutMs`;
  e2e `shutdown_basic`/`http_timeout`/`graceful_shutdown`, C-юнит
  `test_sync` проходят.
- `mkdir/stat/rename` есть в `core/fs`.
- `tests/tester.nim` содержит e2e `sqlite_basic` и `examples/sqlite`; SQLite
  больше не внешний dev-пакет. HTTP/router/signals покрыты.
- `README.md` ссылается на `docs/HTTP.md`, `docs/JSON.md`, `docs/FFI.md`,
  `docs/DESIGN.md`, `docs/MVP.md`, `docs/BUILD.md`, `docs/MEMORY.md`,
  `docs/DESTROY.md` — этих файлов в checkout нет (есть `docs/LANGUAGE.md`,
  `docs/ERRORS.md`, `docs/SQLITE.md`), поэтому поведение части HTTP
  приходится читать из исходников.

## 8. Итог

Для LinkBox язык подходит как **kernel-язык для сервиса**: HTTP/1.1, JSON,
SQLite, fibers, сигналы, каталоги (`core/fs`), время (`core/time`), CSPRNG
(`core/random`), HTML (`core/html`), числа (`core/fmt`), query
(`core/query`), статика (`core/http.serveStatic`) и условная компиляция
(`when defined`) уже есть.
P0-блокеров не осталось; контекст приложения решён через
`ContextHandler`/`addRouteCtx` без глобальных переменных. Остаются
архитектурные P1: per-request allocator для прочих нужд хендлера, rate limit
и т.п. MVP можно собрать без FFI-обходов; для production-качества нужно
закрыть оставшиеся P1 из раздела 6.
