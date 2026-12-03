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
(`core/random`) и HTML (`core/html`) уже есть. Не хватает одной вещи, без
которой ТЗ не выполнить без обходов:

1. форматирования/разбора целых чисел (`201`, `12ms`, `--port`).

Плюс архитектурные ограничения: **в языке нет глобальных переменных**, у
router-хендлера **нет контекста и аллокатора**, а `Response` требует ручного
управления памятью. Это не запрещает LinkBox, но заставляет писать собственный
диспетчер вместо `core/router`.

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

### 2.5. Нет форматирования и разбора чисел

`int → string` в stdlib нет; это прямо зафиксировано в бенчмарке:
«Печатать целые: форматирования в stdlib нет»
([bench/parallel_sort/parallel_sort.conv:60](bench/parallel_sort/parallel_sort.conv)).
`string → int` тоже нет (`atoi` только через FFI).

Следствия:
- access-log `201`, `12ms` — вручную;
- `--port 8080` — вручную (или `atoi` через FFI);
- `limit`/`offset` из query — вручную;
- код ответа в JSON можно отдать только через `toJson(int)` (проверено:
  `toJson(42, a)` → `"42"`), это работает, но выглядит как хак.

Обход: рекурсивный `intToStr` из бенчмарка или `toJson` для целых.

Что добавить: `core/fmt`: `formatInt(a, v): !string`, `parseInt(s): !int`.

## 3. Чего нет: архитектура и качество (P1)

### 3.1. В языке нет глобальных переменных

Верхнеуровневые `let`/`var` запрещены: `E-UNSUPPORTED: объявление 'var' не
поддерживается в v0.30`
([src/cvnc/parser.nim:916](src/cvnc/parser.nim)). Проверено отдельными
пробами: и `var`, и `let` на верхнем уровне дают эту ошибку.

Следствие: нельзя держать `Db`, конфиг, счётчики, `Table` rate-limit в
модульной переменной. Всё состояние надо протягивать параметрами через
`main → accept-цикл → handleConn → dispatch` или хранить в SQLite. Для LinkBox
это ещё терпимо (SQLite и так обязателен), но «канонический» серверный код
приходится строить иначе.

### 3.2. Router-хендлер не получает контекст и аллокатор

`Handler = proc(req: Request, res: var Response): !void`
([stdlib/core/router.conv:9](stdlib/core/router.conv)); замыканий в языке нет
(`docs/LANGUAGE.md`), глобалов нет. Значит, хендлер не может получить `Db`,
`--data`, путь к `static` или per-request арена-аллокатор.

Практический вывод: для LinkBox лучше **не использовать `core/router`**, а
написать свой `dispatch(req, res, arena, app)`, который принимает контекст.
Роутер остаётся полезен только для чистых хендлеров без состояния.

Что добавить: `Handler = proc(ctx: pointer, req: Request, res: var Response): !void`
или `Handler = proc(req, res, a: Allocator): !void`.

### 3.3. Владение `Response` и заголовками — ручное

`Response.headers` — это `Seq[Header]`, но конструктор `Response(status: 302)`
не выделяет его. Чтобы добавить `Location`, нужно самому сделать
`newSeq[Header]` и потом `destroy`; в хендлере нет аллокатора, а после
`writeResponse` освобождать уже некому. Проверено: без ручного
`newSeq[Header]` заголовок добавить нельзя.

`Response.body` — `Slice[byte]`; он должен жить до `writeResponse`, то есть
дольше хендлера. Если собрать тело в хендлере и поставить `defer: buf.destroy()`,
получится dangling pointer: `writeResponse` вызывается уже после возврата из
хендлера. Это главный footgun при написании LinkBox на `core/http`.

Обход: свой диспетчер с per-request ареной; тело и `headers` выделять в арене,
арену сбрасывать после `writeResponse`.

Что добавить: `Response.addHeader(a, name, value)`, владеющее тело
(`ownedBody`/`bodyAlloc`) или `Handler` с аллокатором.

### 3.4. Неполная таблица reason phrases

`reasonPhrase` знает 100/200/204/301/304/400/404/408/411/413/417/431/500/501/505
([stdlib/core/http.conv:643](stdlib/core/http.conv)). Для `201`, `302`, `405`,
`409`, `429` возвращается `"Error"`.

Проверено curl'ом: ответ на 302 выглядит так:

```text
HTTP/1.1 302 Error
Location: https://example.com
```

Код правильный, но reason phrase в status line нет. Для приёмки «302 и
правильный Location» это стоит поправить в stdlib, а не обходить.

Что добавить: расширить `reasonPhrase` (201 Created, 302 Found, 403 Forbidden,
405 Method Not Allowed, 409 Conflict, 429 Too Many Requests) и `statusBody`.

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
5. **Числа**: `toJson(v)` для быстрого `int→string` или рекурсивный
   `intToStr`; `atoi` через FFI для `--port`.
6. **Контекст**: `main` создаёт `ptr App` (`Db`, `dataDir`, `staticDir`,
   конфиг), передаёт его в `spawn acceptLoop(l, app)`; `acceptLoop` передаёт
   его в `handleConn`; `handleConn` вызывает свой `dispatch(req, res, arena,
   app)`.
7. **Память ответа**: на соединение — `arenaAllocator`; на запрос — вложенная
   арена; тело и `headers` выделять в ней, `writeResponse`, затем
   `arenaReset`. Не делать `defer: destroy()` на теле ответа в хендлере.
8. **Заголовки**: `res.headers = newSeq[Header](arena, 0)` +
   `add(Header(name: ..., value: ...))`.
9. **Shutdown**: `installSignalHandlers`, `awaitShutdown`, `l.close`,
   `res.close = true`; для дренажа — `Channel`-семафор; помнить, что медленный
   клиент может задержать выход.
10. **Логи**: `println` + `core/time` (`formatTime`/`formatSpan`);
    `logSetTarget("stdout")` не даёт нужный формат, но `println` флашит.

## 6. Минимальный план доработки stdlib

**P0 (без этого нет чистого MVP — только обходы):**
- `core/fs`: `createDirs`, `listDir`/`walkDir`/`findFiles`, `movePath`,
  `removeTree`, `statPath`, `pathJoin` — **выполнено**;
- `core/time`: `now`, `nowUnix`, `nowMillis`, `monotonicMillis`, `Time`/
  `DateTime`/`Date`/`TimeOfDay`/`Span`, `formatTime`/`formatSpan`,
  `parseTime`/`parseSpanIso` — **выполнено**;
- `core/random`: `randomBytes`, `randomBytesSeq`, `randomU64`/`randomU32`,
  `randomInt`, `randomRange`, `randomString`, `randomBase62` (OS CSPRNG) —
  **выполнено**;
- `core/html`: `escapeHtml`, `Builder`, `Template` — **выполнено**;
- `core/fmt`: `formatInt`, `parseInt`.

**P1 (качество и архитектура):**
- `core/http`: reason phrases 201/302/405/409/429; `Response.addHeader`;
  владеемое тело или `Handler` с аллокатором;
- `core/router`: хендлер с контекстом (`ctx`/`allocator`);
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
- HTTP 302 с `Location` отдаёт status line `HTTP/1.1 302 Error`
  (`reasonPhrase` в `stdlib/core/http.conv:643`).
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
- В stdlib нет `formatInt/parseInt` (grep по `stdlib/` и
  `docs/LANGUAGE.md`). `mkdir/stat/rename` теперь есть в `core/fs`.
- `tests/tester.nim` не содержит SQLite-тестов; HTTP/router/signals покрыты.
- `README.md` ссылается на `docs/HTTP.md`, `docs/SQLITE.md`, `docs/JSON.md`,
  `docs/FFI.md`, `docs/DESIGN.md`, `docs/MVP.md`, `docs/BUILD.md`,
  `docs/MEMORY.md`, `docs/DESTROY.md` — этих файлов в checkout нет (есть
  только `docs/LANGUAGE.md` и `docs/ERRORS.md`), поэтому поведение HTTP/SQLite
  приходится читать из исходников.

## 8. Итог

Для LinkBox язык подходит как **kernel-язык для сервиса**: HTTP/1.1, JSON,
SQLite, fibers, сигналы, каталоги (`core/fs`), время (`core/time`), CSPRNG
(`core/random`) и HTML (`core/html`) уже есть. Но ТЗ в текущем виде требует
одного отсутствующего примитива — форматирования/разбора чисел — и обхода
архитектурных ограничений (нет глобалов, нет контекста в router, ручное
владение `Response`). MVP можно собрать за счёт FFI и SQLite, но это будет не
«только стандартная библиотека», а «stdlib + libc/SQLite». Для честного MVP
без хаков нужно закрыть оставшийся P0 и хотя бы P1 из раздела 6.
