# WAY-TO-LINK-SERVICE.md

Оценка пригодности Convulsions для LinkBox: HTTP-сервер коротких ссылок
(создание, редирект, метаданные, удаление, HTML-страница, SQLite, graceful
shutdown).

Проверялся checkout `Langs/Convulsions`, `bin/cvn version` → `cvn 0.30.0`,
Windows, gcc 11.1.0 (MinGW). Дата проверки: 2026-12-03.

## Вердикт

**MVP на языке написать можно, но не «из коробки».** HTTP/1.1, роутер, JSON,
SQLite-binding, fibers, сигналы, CLI-аргументы, логирование, файловый
ввод-вывод, каталоги (`core/fs`), дата/время (`core/time`), CSPRNG
(`core/random`), HTML (`core/html`) и числа (`core/fmt`) уже есть.
**P0-блокеров больше нет** — остаются архитектурные ограничения P1.

Плюс архитектурные ограничения: глобальных переменных нет, но это больше не
блокер — контекст `App` передаётся явно через `ptr`/`addRouteCtx`; владение
`Response` закрыто `newResponse` + per-request arena. Остаются per-request
аллокатор для прочих нужд хендлера, rate limit и другие P1.

Часть бонусных уровней недоступна принципиально: per-IP rate limit (нет адреса
клиента), recovery после паники (паника завершает процесс), WebSocket (нет
модуля, SHA-1/base64 и доступа к сокету из `HttpConn`).

## 1. Что уже есть и закрывает ТЗ

| Требование | Что есть | Статус |
|---|---|---|
| HTTP-сервер, парсер, keep-alive | `core/net`, `core/http`: `listen`, `accept`, `readRequest`, `writeResponse` | есть |
| Роутинг `GET/POST/DELETE`, `:param`, `*` | `core/router`, `requestPath` отрезает query | есть |
| Лимит тела 8 КБ и 413 | `HttpConfig.maxBodyBytes`; `defaultHttpConfig()` = 8 МиБ, нужное значение задаётся полями | есть |
| JSON-запрос/ответ | `{.derive: json.}`, `toJson`, `fromJson`, `Option[T]`; проверено на `{"url":...,"ttl_seconds":3600}` | есть |
| SQLite | `core/sqlite`: `openDb`, `prepare`, `bindText/Int`, `step`, `exec`, `busyTimeout` | есть binding |
| Конкурентность | `spawn`/`await`, пул воркеров, `Channel` | есть |
| SIGINT/SIGTERM | `core/signals`: `installSignalHandlers`, `awaitShutdown`, `shutdownRequested` | есть (с оговорками, см. 3.5) |
| CLI `--port`, `--data` | `core/args`: флаги, опции, значения по умолчанию вручную, `--help` | есть |
| Логи в stdout | `core/log`: `logSetTarget("stdout")`, `logFlush`; `println` делает `fflush` | есть, но формат не access-log |
| Дата/время/TTL/лог | `core/time`: `now`, `formatTime`, `parseTime`, `Time`/`DateTime`/`Span` | есть |
| Статика | `core/file`: `openFile`, `readIntoFile`, `seekFile`, `tellFile`; `core/fs`: `statPath`, `listDir`, `walkDir` | есть, без MIME |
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
- `core/string`: `startsWith`, `indexOf`/`indexOfFrom`, `trim`, `substring`,
  `split`, `fromBytePtr`.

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

### 3.5. Graceful shutdown: нет ожидания задач, отмены и таймаутов

`installSignalHandlers`/`awaitShutdown`/`l.close()` есть, и пример
`examples/graceful_server.conv` работает. Но:

- нет `WaitGroup`/счётчика in-flight запросов; `spawn` возвращает `Task`, но
  складывать их некуда без глобалов;
- нет таймаута чтения: в документации прямо сказано «Таймаутов чтения/slowloris
  нет» ([docs/LANGUAGE.md](docs/LANGUAGE.md)); `close` во время ожидания
  чтения не поддержан ([docs/LANGUAGE.md](docs/LANGUAGE.md), раздел про сокеты);
- `cvn_exec_run` после возврата `main` останавливает воркеров
  ([runtime/cvnrt_fiber.c:1214](runtime/cvnrt_fiber.c)), поэтому незавершённые
  detached-задачи просто бросаются.

Следствие: «перестать принимать новые, дождаться текущих и выйти с кодом 0»
можно сделать только с оговорками. Если ждать все соединения, idle keep-alive
или медленный клиент повесят shutdown; если не ждать — текущие запросы
оборвутся.

Обход: `Channel` как семафор (capacity N, prefill N токенов, хендлер берёт токен
и возвращает; main вычитывает N токенов), `res.close = true` после каждого
ответа, чтобы не было idle keep-alive, и отказ от строгого дренажа медленных
клиентов. Для честного решения нужны `WaitGroup`, `close`-из-другой-фибры и
read timeout.

### 3.6. SQLite: binding есть, но внешняя библиотека не входит в поставку

`core/sqlite` — обычный FFI-binding: `{.header: "<sqlite3.h>".}` и
`{.link: "sqlite3".}` ([stdlib/core/sqlite.conv](stdlib/core/sqlite.conv)).
SQLite не входит в язык; нужны `sqlite3.h` и `libsqlite3`.

В проверенном окружении их нет: `examples/sqlite.conv` падает на
`fatal error: sqlite3.h: No such file or directory`. Windows SDK содержит
`winsqlite3.dll/.lib` и `winsqlite/winsqlite3.h`, но это не drop-in замена:
модуль жёстко включает `<sqlite3.h>` и линкует `-lsqlite3`, а winsqlite3
использует другое имя заголовка и `__stdcall`-макросы.

Что сделать перед LinkBox:
- поставить `sqlite3` dev-пакет (MSYS2: `mingw-w64-x86_64-sqlite3`) или
  собрать SQLite и передать `--cflags`/`--ldflags`; учтите, что `-lsqlite3`
  добавляется модулем автоматически;
- добавить в `tests/tester.nim` SQLite-тесты: сейчас их нет вообще
  (`grep sqlite tests/tester.nim` пуст), binding не покрыт.

Ограничения binding: нет API транзакций с привязкой к фибере (можно
`exec("BEGIN")`, но на общем соединении `BEGIN`/`COMMIT` разных фибер
перепутаются), нет `sqlite3_errmsg` на `Statement` (только `errmsg(db)`), все
ошибки — `error.Invalid`. Для LinkBox достаточно одиночных `INSERT`/`UPDATE`
без явных транзакций, но статистику/создание лучше делать одним statement.

### 3.7. Логирование: формат не совпадает с требуемым

`core/log` даёт `2026-12-02T09:42:06.123Z INFO [tag] сообщение`, а нужен
`2026-01-01T12:00:00Z POST /api/links 201 12ms`. Готового access-log формата
по-прежнему нет; но время теперь берётся из `core/time`, поэтому строку можно
собрать своим `println` без FFI (см. 2.2). `logSetTimestamps(false)` убирает
время, но оставляет уровень и тег.

Плюс: `println` вызывает `fflush` на каждой строке
([runtime/cvnrt_io.c:17](runtime/cvnrt_io.c)), так что перенаправленный stdout
не залипнет.

### 3.8. Паника/assert не ловятся

`panic(msg)` завершает процесс с кодом 2; `assert` (в том числе проверки
границ `Slice.at`) тоже аварийный. Нет `recover`/`catch panic`. Значит,
middleware «recovery после паники» не реализуем: один выход за границу в
хендлере убивает весь сервер. Для MVP надо валидировать всё до `at()`.

### 3.9. Строковые утилиты и query

Нет `startsWith`/`indexOf`/`split`/`trim`/`toLower`, нет percent-decoding.
`Request.target` содержит query, router его отрезает, но параметры
`limit`/`offset` надо парсить вручную (и декодировать `%XX`, если нужно).
Для кодов `[a-zA-Z0-9]` это не критично, для `my-link` — тоже, но для
pagination/поиска придётся писать циклы.

### 3.10. Файлы и статика

Каталоги, `stat`, `rename`, `list` закрыты `core/fs` (см. 2.1). Остаются
`readFile`/`writeFile`-хелперы, MIME-таблица и traversal-safe static helper:
статику придётся отдавать так — `openFile`, читать в `Buffer` до EOF,
`Content-Type` по расширению вручную, `..`/`%2e%2e` проверять вручную.
`Response.body` всегда с `Content-Length`, streaming/chunked responses нет
([docs/LANGUAGE.md](docs/LANGUAGE.md)), поэтому большой файл целиком
держится в памяти.

`rename`/`move` теперь есть, поэтому атомарная запись «temp + rename» возможна
через `core/fs`; для SQLite это не нужно (атомарность внутри БД).

### 3.11. Нет условной компиляции под ОС

В языке нет `when defined`/`#ifdef`-прагмы. Один исходник не может выбрать
`GetTickCount64` vs `clock_gettime`, `gmtime` vs `gmtime_s`, `rand_s` vs
`/dev/urandom`. `core/fs`, `core/time` и `core/random` уже инкапсулируют
платформенное в C; для random C-шим больше не нужен.

## 4. Бонусные уровни: что реально можно

| Бонус | Возможность | Комментарий |
|---|---|---|
| `/api/links/{code}/stats` | да | SQLite-запрос; поля `hits`, `created_at`, `last_access_at` |
| Пагинация `limit/offset` | да, вручную | query парсить самому; SQL `LIMIT/OFFSET` |
| Rate limit 10/мин с IP | **нет** | нет `remoteAddr`/`getpeername`; `Socket` — opaque, `net.conv` даёт только `localPort`. Обход: `X-Forwarded-For` за прокси (подделывается) или глобальный лимит |
| request-id | да, вручную | `randomU64`/`randomBytes` из `core/random`; UUID нет |
| CORS | да, вручную | `res.headers` + `OPTIONS`-роут |
| recovery после паники | **нет** | `panic`/`assert` завершают процесс |
| SQLite-хранилище | да, после установки sqlite3 | см. 3.6 |
| WebSocket `/ws` | **нет** | нет модуля, SHA-1/base64, а `HttpConn.sock` приватный — после `newHttpConn` сокет не забрать; только свой raw-парсер до `newHttpConn` |
| Dockerfile + healthcheck | возможно | нужен Linux-бинарник `cvn` (собирается Nim'ом), sqlite3 dev; `bin/cvn.exe` — Windows |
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
6. **Контекст**: `main` держит `App` (`Db`, `dataDir`, `staticDir`, конфиг)
   в `Seq[App]`/арене, берёт `ptr App` и передаёт его в `spawn serve(l, router,
   app)`. Хендлеры регистрируются через `router.addRouteCtx(...)` и получают
   `ptrCast[App](ctx)`; собственный `dispatch` не нужен.
7. **Память ответа**: на соединение — `arenaAllocator`; на запрос — отдельная
   `respArena`; `var res = try newResponse(respA, 404)`, `writeResponse`,
   затем `arenaReset(respA)`. Не делать `defer: destroy()` на body/headers.
8. **Заголовки/body**: `res.addHeader("Location", "/x")`,
   `res.setContentType(...)`, `res.setBody(...)`/`setBodyBytes(...)`; всё
   копируется в `respArena`.
9. **Shutdown**: `installSignalHandlers`, `awaitShutdown`, `l.close`,
   `res.close = true`; для дренажа — `Channel`-семафор; помнить, что медленный
   клиент может задержать выход.
10. **Логи**: `println` + `core/time` (`formatTime`/`formatSpan`);
    `logSetTarget("stdout")` не даёт нужный формат, но `println` флашит.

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

**P1 (качество и архитектура):**
- `core/http`: reason phrases 201/302/405/409/429; `newResponse` +
  `addHeader`/`setBody` (owned через per-request arena) — **выполнено**;
- `core/router`: `ContextHandler`/`addRouteCtx` — **выполнено**; per-request
  allocator в контексте можно хранить в `App`;
- `core/sync`: `Mutex`, `WaitGroup`, `AtomicInt`;
- `core/net`: `remoteAddr`, `setReadTimeout`, отмена чтения при `close`;
- `core/sqlite`: тесты, транзакции, `errmsg` на statement, поставка/документация
  внешней библиотеки;
- `core/log`: готовый access-log формат или API времени.

**P2 (бонусы):**
- `core/websocket` (или хотя бы SHA-1/base64 и доступ к сокету);
- `recover` для паники;
- `core/file`: `readFile`, MIME, traversal-safe static helper;
- query-парсер/percent-decode;
- Docker/CI-сборка Linux-бинарника.

## 7. Проверенные факты (чтобы не быть голословным)

- `bin/cvn.exe version` → `cvn 0.30.0`; `examples/hello.conv` собирается.
- `examples/sqlite.conv` **не собирается**: `sqlite3.h: No such file or
  directory`; `libsqlite3` в окружении нет.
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
  fixed-ширины; e2e `fmt_basic` проходит. `mkdir/stat/rename` есть в
  `core/fs`.
- `tests/tester.nim` не содержит SQLite-тестов; HTTP/router/signals покрыты.
- `README.md` ссылается на `docs/HTTP.md`, `docs/SQLITE.md`, `docs/JSON.md`,
  `docs/FFI.md`, `docs/DESIGN.md`, `docs/MVP.md`, `docs/BUILD.md`,
  `docs/MEMORY.md`, `docs/DESTROY.md` — этих файлов в checkout нет (есть
  только `docs/LANGUAGE.md` и `docs/ERRORS.md`), поэтому поведение HTTP/SQLite
  приходится читать из исходников.

## 8. Итог

Для LinkBox язык подходит как **kernel-язык для сервиса**: HTTP/1.1, JSON,
SQLite, fibers, сигналы, каталоги (`core/fs`), время (`core/time`), CSPRNG
(`core/random`), HTML (`core/html`) и числа (`core/fmt`) уже есть.
P0-блокеров не осталось; контекст приложения решён через
`ContextHandler`/`addRouteCtx` без глобальных переменных. Остаются
архитектурные P1: per-request allocator для прочих нужд хендлера, rate limit
и т.п. MVP можно собрать без FFI-обходов; для production-качества нужно
закрыть оставшиеся P1 из раздела 6.
