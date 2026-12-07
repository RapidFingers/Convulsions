# WAY-TO-LINK-SERVICE.md

Что в Convulsions уже есть для LinkBox, чего не хватает и как это обойти.

Проверено не чтением, а рабочим прототипом: `build/linkbox/linkbox.conv`
(gitignored, 555 строк, без внешних зависимостей) собран `bin/cvn` 0.30.0
(repo `cdaab01`) под Windows x64 / gcc 11.1.0 (MinGW-w64) и прогнан по
сценариям приёмки из задания. Дата: 2026-12-04.

## Вердикт

**MVP (пп. 1–6 задания) реализуем полностью, без FFI-обходов и внешних
библиотек.** Все обязательные проверки пройдены (см. §1).

**Не хватает** одной вещи из stdlib и нескольких эксплуатационных мелочей
(§2): адреса клиента (per-IP rate limit). `Mutex` больше не нужен:
impure-фибры сериализованы serial lane’ом, чистые задачи идут параллельно,
а общие счётчики/флаги закрывает `core/atomic` (§2.2). WebSocket-блокер
снят: SHA-1/base64 и доступ к сокету есть (§2.3), access-log больше не
теряет строки (§2.4), debug-сборка больше не меняет exit code из-за утечек
(§2.5). Плюс ловушка с путём для `serveStatic`.

## 1. Что проверено на прототипе

| Сценарий | Результат |
|---|---|
| `GET /healthz` | 200, `{"status":"ok"}`, `application/json; charset=utf-8` |
| `POST /api/links` | 201 Created, `Location: /<code>`, JSON `code/url/short_url/created_at/hits/expires_at` |
| Код ссылки | `randomBase62(a, 7)` — 7 символов; при `UNIQUE`-конфликте повтор (до 8 попыток) |
| `GET /{code}` | 302 Found + правильный `Location`, `hits` +1 |
| `GET /api/links/{code}` | 200 JSON с метаданными; неизвестный — 404 JSON |
| `DELETE /api/links/{code}` | 200; после удаления редирект — 404; повторный DELETE — 404 |
| `javascript:`, `ftp://` | 400 JSON; длина > 2048 и пробелы/управляющие — 400 |
| Пользовательский `code` | `"my-link"` работает; занятый — 409; `api`/`static`/`healthz` — 400 |
| `ttl_seconds` | до истечения 302, после — 404; истёкшие не попадают в список |
| Перезапуск | ссылка работает (SQLite `--data/links.db`, WAL) |
| 100 параллельных POST | 100/100 успешны, 100 разных кодов, без потерь |
| HTML `/` | форма + последние 20 ссылок; `https://example.com/<script>alert(1)</script>` отрисован как `&lt;script&gt;`, сырых байтов 0 |
| Тело > 8 КБ | 413 (лимит `HttpConfig.maxBodyBytes = 8*1024`) |
| `GET /static/*` | 200 с MIME из `core/mime`; `../` и отсутствующий файл — 404 |
| Content-Type | JSON — `application/json; charset=utf-8`, HTML — `text/html; charset=utf-8`, статика — по расширению, 404/405 — `text/plain` |
| CLI | `linkbox serve --port 8080 --data ./data`, дефолты, `--help`, каталог создаётся `core/fs.ensureDir` |
| Access-log | ровно `2026-12-04T11:04:39Z GET /static/style.css 200 0ms` (`core/log.logAccess`); 1000 редиректов → 1001 строка (block-политика, §2.4) |
| Graceful shutdown | CTRL_C/CTRL_BREAK/CTRL_CLOSE → «shutdown requested» → stop accept → drain → **exit 0**; на POSIX ставятся `SIGINT`/`SIGTERM` (`runtime/cvnrt_signal.c:177`) |
| Нагрузка | 1000 редиректов, 100 параллельных клиентов: 1000/1000 302, `hits == 1000`, p50 0 мс, p90 16 мс |

Всё это — только stdlib: `core/http`, `core/router`, `core/json`,
`core/sqlite`, `core/fs`, `core/time`, `core/random`, `core/html`,
`core/fmt`, `core/query`, `core/log`, `core/args`, `core/signals`,
`core/sync`, `core/panic`, `core/mime`.

## 2. Чего нет

### 2.1. Адрес клиента — нет (блокирует per-IP rate limit)

`Request` и `HttpConn` не содержат адреса клиента
(`stdlib/core/http.conv:23`, `:67` — поле `sock` приватное), `core/net`
экспортирует только `localPort`; `getpeername`/`inet_ntop` в
`runtime/cvnrt_net.*` не используются вообще.

Следствие: бонус «10 созданий в минуту с одного IP» невозможен честно.
Обходы: `X-Forwarded-For` (подделывается) или глобальный лимит через
SQLite. Нужен `remoteAddr(): string` в `core/net`/`Request`.

### 2.2. `Mutex`/атомики — решено: serial lane + `core/atomic`

`core/sync` даёт только `WaitGroup` и `Cancel`, но `Mutex` в модели по
умолчанию больше не нужен:

- **`{.threads: fiber-sync.}` (по умолчанию).** Impure-задачи (и `main`)
  закреплены за воркером 0 и исполняются только там — общий изменяемый
  state между ними безопасен без блокировки. Парковка (`await`, `sleep`,
  сокеты, каналы) отдаёт поток другим serial-фибрам; блокирующий sync
  file/sqlite/FFI стопорит serial lane (документированная цена, async API
  рекомендуется).
- **Чистые задачи — параллельно.** Анализ эффектов (`{.pure.}` —
  проверяемая чистота, `{.lockfree.}` — доверенное обещание для слоёв с
  внутренней синхронизацией, например БД) помечает задачи, которые не
  касаются разделяемой памяти; они идут на воркерах `1..N-1` без
  блокировок. Это настоящий CPU-параллелизм для «чистых» вычислений.
- **`core/atomic`.** `AtomicInt`/`AtomicBool` (`load/store/add/sub/swap/
  cas`, seq_cst) закрывают in-memory rate limiter, hot-cache, счётчики
  метрик и обмен результатами (`await` тоже безопасен). Mutex для этого
  не требуется.
- **Задел.** `{.threads: tasks.}` (Task API + ручной `Mutex`), `raw`
  (ручные потоки) и `off` разбираются/валидируются, но пока отклоняются
  как нереализованные; строгое равенство режимов модулей.
- **Прототип:** счётчик `hits` и общие данные по-прежнему в SQLite
  (переписывать не обязательно), но глобальный in-memory лимитер теперь
  реализуем без Mutex; per-IP лимит по-прежнему упирается в §2.1.

### 2.3. WebSocket — решено: SHA-1/base64 и сокет доступны

Раньше не было SHA-1/base64 (ни модуля, ни C-хелпера), а `HttpConn.sock`
после `newHttpConn` был недоступен из другого модуля; `/ws` требовал своего
raw-парсера HTTP и собственной криптографии. Теперь в языке/stdlib есть:

- `core/crypto` (`runtime/cvnrt_crypto.c`) — `sha1`, `sha1Text`, `sha1Hex`,
  `sha1HexText`; модуль рассчитан на будущие SHA-256/HMAC, а не «модуль на
  каждый хэш»;
- `core/base64` (`runtime/cvnrt_base64.c`) — `base64Encode`/`base64Decode`
  (строгий RFC 4648, binary-safe);
- `runtime/cvnrt_ws.c` — кадровый кодек: разбор/сборка заголовка, canonical
  длины, маскирование, проверки RSV/opcode/control-кадров;
- `core/http`: `Request.sock`, `Request.leftover`, `Response.hijacked`,
  `httpConnSock`/`httpConnLeftover` и серверный WebSocket — `wsIsUpgrade`,
  `wsAccept` (пишет `101` и `Sec-WebSocket-Accept`), `wsRead`
  (фрагменты, ping→pong, close, UTF-8-проверка), `wsSendText/Binary/Ping/
  Close`, `wsEnd`, `wsEncodeFrame`.

Доказательство: `tests/fixtures/websocket_e2e.conv` (handshake с вектором
RFC 6455 `dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`,
text/binary-эхо, фрагменты, ping/pong, close, отказ на unmasked-кадр с 1002)
и `examples/ws_echo.conv`; дополнительно проверено клиентом
`System.Net.WebSockets.ClientWebSocket` (.NET): handshake, текстовое эхо,
корректный close. Гранулярность: `cvnrt_ws.c`/`cvnrt_crypto.c`/
`cvnrt_base64.c` линкуются только при использовании.

Осталось только для «чата»: broadcast между соединениями теперь возможен в
fiber-sync без Mutex (serial lane сериализует impure-фибры), но требует
аккуратного ownership соединений; сам `/ws`-транспорт (в т.ч. эхо) доступен.

### 2.4. Access-log — решено: гарантия через backpressure

Кольцо логгера (по умолчанию 128 записей, `CVN_LOG_QUEUE`) заполнялось
быстрее, чем writer выводил строки; в старом режиме записи отбрасывались
(`logDropped()`), и в тесте 1000 редиректов выжило ~557 строк из 1001.

Теперь:

- **access-log по умолчанию в режиме block.** При полном кольце `logAccess`
  ждёт на condition-variable, пока writer освободит слот; каждая строка
  доставляется, память ограничена размером кольца (`CVN_LOG_QUEUE` —
  буфер всплеска, а не предел числа строк). `logDropped() == 0`.
- **Обычные логи по-прежнему drop**: диагностика не стопорит приложение;
  при переполнении растёт `logDropped()` и пишется notice.
- Политики независимы и настраиваются:
  `logSetAccessPolicy`/`logSetPolicy` (`logPolicyBlock()`/`logPolicyDrop()`),
  env `CVN_LOG_ACCESS_POLICY`/`CVN_LOG_POLICY` (`block|drop`).
- Гарантия действует до `logShutdown()`; `logFlush()`/atexit дочищают
  очередь (LinkBox вызывает `logFlush()` перед выходом).
- Цена: медленный/зависший приёмник останавливает продюсеров
  (backpressure), под serial lane — impure-фибры. Для lossy-поведения
  достаточно переключить политику на `drop`.

Проверено: C-юнит (block/drop при остановленном writer’е, 4×500 access →
ровно 2000 строк, shutdown будит заблокированного продюсера) и e2e
`log_access_guaranteed` (2000 строк при `CVN_LOG_QUEUE=16`, `dropped == 0`);
прототип LinkBox на 1000 редиректов даёт 1001 строку.

### 2.5. Debug-сборка — решено: утечки отчёт, а не смена exit code

Раньше debug-сборка оборачивала `cAllocator()` в debug-аллокатор с
`fail_on_leak = 1` (`runtime/cvnrt_alloc_base.c:91`,
`runtime/cvnrt_debug.c:421`), и `atexit` делал `_Exit(3)` при любой утечке
(`runtime/cvnrt_debug.c:358`). Одна незакрытая строка ломала «SIGTERM →
exit 0»: после graceful shutdown процесс завершался кодом 3.

Теперь:

- **По умолчанию — report-only.** Debug-сборка отслеживает утечки,
  печатает отчёт в stderr и подсказку, но **не меняет код возврата**
  (graceful shutdown даёт 0). Redzone/double-free по-прежнему фатальны.
- **Строгий режим (exit 3)** включается явно: сборка `--leak-check=fail`
  (define `CVN_DEBUG_LEAK_FAIL=1`) или запуск с
  `CVN_DEBUG_FAIL_ON_LEAK=1`; `CVN_DEBUG_FAIL_ON_LEAK=0` перекрывает strict.
- Явный `debugFailOnLeak(a)` остаётся немедленным exit 3 независимо от
  режима; `--release` не проверяет утечки, `--release --leak-check=fail` —
  ошибка `E-CLI`.
- Cache namespace учитывает leak-режим, поэтому report/fail-бинарники не
  переиспользуют объекты друг друга.

Проверено: fixture `debug_mode_leak` (default → 0 + отчёт + hint;
`CVN_DEBUG_FAIL_ON_LEAK=1` → 3; strict-бинарник + env=0 → 0), чистый
`debug_mode_clean` под strict → 0, `--release --leak-check=fail` → E-CLI;
полный `tests/tester.nim`. Сценарий «SIGTERM → exit 0» с утечкой теперь
проходит (atexit-путь тот же; LinkBox debug завершается 0 при любой
утечке).

### 2.6. `serveStatic` ждёт путь относительно root, а не `req.target`

`serveStatic(res, "static", req.target, max)` для `/static/style.css`
ищет `static/static/style.css` и отдаёт 404 (проверено). Нужно срезать
префикс — например, взять `*`-параметр роутера:

```conv
let rest = param(req, "*")            # "/static/*"
var rel = "/"
if rest.has:
  let r = try fromBytePtr(a, rest.value.data, rest.value.len)
  rel = try concat(a, "/", r)
let rc = try serveStatic(res, app.staticDir, rel.bytes(), 8 * 1024 * 1024)
```

`Response` при этом не умеет Range/ETag/streaming: файл читается в память
целиком, защита — только `maxBytes` (413).

### 2.7. Мелочи языка, которые удлиняют код

Не блокеры, но заметно:

- нет `if`-выражений; ветки `catch:` не могут быть блоками (только одно
  выражение или `try: … catch:`);
- `return fail[void](x)` невалидно — для `!void` нужно `try fail[void](x)`;
- `const` и `enum` есть, ветвление — `case`/`of`/`else` (Nim-стиль);
  отдельных слов `switch`/`match` в языке нет. Уровни лога и коды статусов
  по-прежнему процедуры из `core/log`/`core/http` (их не переписывали);
- нет closures — контекст приложения через `ptr App` +
  `router.addRouteCtx` (`stdlib/core/router.conv:128`), это закрывает
  отсутствие глобальных переменных;
- нет URL-парсера: схема/длина/запрещённые байты проверяются вручную
  (тривиально);
- `{.derive: json.}` — только `int/bool/string/Option/Seq` и вложенные
  объекты (для LinkBox хватает).

### 2.8. Ёмкостные дефолты, которые надо подкрутить

- `listen()` ставит backlog 64 (`CVN_NET_BACKLOG`,
  `runtime/cvnrt_net.c:46`): при 100 параллельных клиентах ~6 % соединений
  рвутся (`curl` код `000`). С `listenBacklog(..., 512)` — 1000/1000.
- SQLite по умолчанию `synchronous=FULL`: каждый `UPDATE hits` — fsync.
  1000 редиректов заняли 30,7 с (p50 ≈ 0,8 с). С
  `PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL` — 1,97 с, p50 0 мс.
- Пул воркеров ограничен 4 (`cvn_exec_run`), `--fiber-workers` доступен.
  После введения serial lane impure-хендлеры исполняются на одном потоке
  (парковки на I/O остаются конкурентными), а настоящий параллелизм —
  только у lock-free задач.

### 2.9. Документация

`README.md` ссылается на `docs/HTTP.md`, `docs/JSON.md`, `docs/FFI.md`,
`docs/DESIGN.md`, `docs/MVP.md`, `docs/BUILD.md`, `docs/MEMORY.md`,
`docs/DESTROY.md` — этих файлов нет (есть только `docs/LANGUAGE.md`,
`docs/ERRORS.md`, `docs/SQLITE.md`). Поведение HTTP/SQLite приходится
читать из исходников stdlib; пример со `serveStatic` в старом описании
вводил в заблуждение (см. 2.6).

## 3. Бонусные уровни: статус

| Бонус | Статус |
|---|---|
| `/api/links/{code}/stats` | достижимо: в схеме есть `hits`, `created_at`, `last_access_at` (не доводил до конца) |
| Пагинация `limit/offset` | достижимо: `core/query.queryInt` + SQL `LIMIT/OFFSET` (не проверял end-to-end) |
| Rate limit 10/мин с IP | **нет** — нет адреса клиента (§2.1); глобальный лимит — да |
| request-id | да: `randomU64`/`randomBytes` |
| recovery после паники | да: `core/panic.recover` |
| CORS | да: `res.addHeader` + `OPTIONS`-роут |
| SQLite | да: `core/sqlite` поверх системного runtime |
| WebSocket `/ws` | **да**: транспорт, эхо и broadcast без Mutex (`core/http` + `core/crypto`/`core/base64`; serial lane, §2.2) |
| Dockerfile + healthcheck | вне языка: нужен Linux-бинарник `cvn` (Nim) и `libsqlite3.so.0` |
| Нагрузочный тест 1000/100 | да, см. §1 и §2.8 |

## 4. Если добавлять в язык (по приоритету)

1. `Request.remoteAddr` (peer address) — открывает per-IP rate limit,
   логирование IP, CORS по origin-политикам.
2. ~~`core/sync`: `Mutex` + `AtomicInt`/`AtomicBool`~~ — **выполнено в
   модели по умолчанию**: `Mutex` не нужен (serial lane), атомики есть в
   `core/atomic` (§2.2). Ручной `Mutex` остаётся заделом для будущего
   `{.threads: tasks.}`/`raw`.
3. ~~`core/crypto` (`sha1`, `base64`, `sha256`) и доступ к сокету~~ —
   **выполнено**: `core/crypto`, `core/base64`, `Request.sock`/`leftover`,
   `Response.hijacked`, серверный WebSocket в `core/http` (§2.3). Остаётся
   SHA-256/HMAC в том же `core/crypto` при необходимости.
4. ~~Гарантия доставки access-log~~ — **выполнено**: block-политика по
   умолчанию (backpressure), drop остаётся опцией; см. §2.4.
5. ~~Экспорт `HttpConn.sock`/`peerAddr`~~ — сокет и остаток буфера
   экспортированы (`Request.sock`/`Request.leftover`, `httpConnSock`/
   `httpConnLeftover`); `peerAddr` по-прежнему нет (§2.1).
6. Streaming/Range в `Response` — статика без чтения файла в память.
7. ~~Debug-утечки меняют exit code~~ — **выполнено**: по умолчанию
   report-only, строгий режим `--leak-check=fail`/env (§2.5).

## 5. Чего я не проверял

- `/stats` и пагинацию — доводил только схему БД и наличие `core/query`.
- Docker/Linux-сборку (`bin/cvn.exe` — Windows; Linux-бинарник собирается
  из Nim-исходников).
- TLS/HTTPS (`core/tls` есть, но заданию не нужен).
- WSS (WebSocket-over-TLS): транспорт прозрачен для TLS-обёрнутого сокета,
  но отдельного e2e нет.
- Многоclientный broadcast-чат: возможен без Mutex в fiber-sync (serial
  lane), но требует аккуратного ownership соединений; отдельного e2e нет.
- Модель потоков: impure-фибры последовательны (serial lane), настоящий
  параллелизм — только у lock-free задач; в v1 они принимают лишь
  scalar/atomic-параметры (буферы/строки — future copy-on-spawn/borrow).
  Синхронный file/sqlite/FFI держит serial lane; `tasks`/`raw`/`off` и
  ручной Mutex ещё не реализованы.
- Access-log block-режим не измерял на медленном/зависшем приёмнике:
  гарантия ценой остановки продюсеров (это ожидаемое поведение);
  throughput логирования под нагрузкой отдельно не замерял.
- Debug-утечки: сценарий «graceful shutdown с утечкой» проверен
  fixture-путём (`debug_mode_leak` → 0), а не отдельным стендом
  LinkBox+SIGTERM; atexit-путь один и тот же.
- `SIGTERM` в Windows не существует: проверял CTRL_BREAK; на POSIX
  `SIGINT`/`SIGTERM` ставятся одним и тем же кодом
  (`runtime/cvnrt_signal.c:177`).

Прототип `build/linkbox/linkbox.conv` оставлен как воспроизводимый
референс (каталог `build/` в `.gitignore`) — его можно удалить, на выводы
это не влияет.
