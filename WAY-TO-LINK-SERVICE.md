# WAY-TO-LINK-SERVICE.md

Чего не хватает языку Convulsions для LinkBox (ТЗ — `linkbox.md`).

Проверено на HEAD `3dd2927` + реализация §1.1 (адрес клиента), `cvn 0.30.0`,
Windows x64 / gcc 11.1.0 (MinGW-w64), 2026-12-07. Прототип
`build/linkbox/linkbox.conv` (555 строк, без сторонних зависимостей, каталог
`build/` в `.gitignore`) собран `bin/cvn.exe` и прогнан по сценариям приёмки из
ТЗ §6. Полная реализация сервиса (MVP + все бонусы §8) — отдельный проект
`projects/linkbox` с приёмочными тестами `projects/linkbox/tests/acceptance.py`.

Документ заменяет прежнюю версию: разделы про `Mutex`, WebSocket, access-log и
debug-утечки закрыты и больше не являются пробелами (см. §3).

## Вердикт

- **MVP (ТЗ §1–6) закрывается текущим stdlib полностью.** На прототипе
  пройдены все обязательные сценарии, включая 100 параллельных POST и
  перезапуск с сохранением данных.
- **Блокеров в языке больше нет.** Адрес клиента — единственный пункт из
  прежней версии документа — добавлен (§1.1): per-IP rate limit, логирование
  IP и CORS по origin разблокированы. Остальное из §2 — удобства
  (middleware-хуки, streaming/Range), а не обязательные требования.

## 1. Что было добавлено в язык

### 1.1. Адрес клиента (`peerAddr` / `Request.remoteAddr`) — реализовано

Было: адреса клиента не было ни в одном слое — `Request` не содержал
peer-поля (текущая структура — `stdlib/core/http.conv:26-47`), `core/net`
отдавал только `localPort` (`:70-71`), а рантайм принимал соединение без
адреса (`accept(listener, NULL, NULL)` — `runtime/cvnrt_net.c:571` и `:758`,
AcceptEx-путь `:331-374`). Это блокировало per-IP rate limit (бонус §8.3),
логирование IP и CORS по origin; `X-Forwarded-For` подделывается, FFI не мог
достать адрес (нет C-структур с layout и доступа к `fd` —
`docs/LANGUAGE.md:1014`).

Добавлено:

1. `core/net.peerAddr(a, s): !string` — `getpeername` + `inet_ntop`, IPv4
   `"a.b.c.d"`; слушающий/невалидный сокет — `error.Invalid`, сбой
   `getpeername` (в т.ч. закрытый сокет) — `error.Io`
   (`stdlib/core/net.conv`, `runtime/cvnrt_net.c`, `runtime/cvnrt_net.h`).
2. `Request.remoteAddr: string` — заполняется один раз в `newHttpConn` и
   кэшируется в `HttpConn.peer` (один syscall на соединение); на каждый
   запрос, включая keep-alive, отдаётся тот же адрес. Строка borrowed, как
   `headers`/`body`: владелец — `HttpConn`, `destroy` вызывать нельзя.
3. Сбой `getpeername` не ломает соединение: `remoteAddr` остаётся `""`.
4. Тесты: `tests/rt/test_net.c` (`peerAddr == "127.0.0.1"`, `error.Invalid`
   на слушающем сокете) и `tests/fixtures/http_e2e.conv` (asserts на
   `r1.remoteAddr`/`r2.remoteAddr` для keep-alive и сверка с `peerAddr`).

Следствие: per-IP лимитер — теперь прикладная часть (`Table[string, окно]` в
`App`; serial lane делает разделяемый state безопасным без `Mutex`, либо
счётчики в SQLite).

## 2. Не блокеры, но заметно удлиняют код

### 2.1. Middleware-цепочки нет

`Router.handle` — только method+path → handler, хуков нет
(`stdlib/core/router.conv:133-159`; `docs/LANGUAGE.md:1128,1215`).
Request-id, CORS и recovery пишутся вручную в цикле соединения: request-id —
`randomU64`/`randomBytes`; CORS — `res.addHeader` + OPTIONS-роут; recovery —
`core/panic.recover`.

Оговорка: `defer` внутри recovery-обработчика при longjmp не выполняется, а без
`recover` паника завершает процесс с кодом 2 (`docs/LANGUAGE.md` §8.7) — очистку
соединения и арены держать снаружи. Желаемое, но не обязательное:
`router.use(...)` / middleware-хуки.

### 2.2. Streaming/Range статики

`serveStatic` читает файл целиком, без Range/ETag/304
(`stdlib/core/http.conv:1139`; ограничение — `maxBytes`). Для `./static` из ТЗ
достаточно; для больших файлов — нет.

### 2.3. Нет SHA-256/HMAC

`core/crypto` — только SHA-1 (хватает для WebSocket handshake). Для LinkBox не
нужно.

## 3. Что уже есть (ранее считалось пробелом)

- **WebSocket** — `wsIsUpgrade`/`wsAccept`/`wsRead`/`wsSendText|Binary|Ping|Close`
  (`stdlib/core/http.conv:1173+`), `core/crypto` (sha1), `core/base64`;
  broadcast между соединениями возможен в serial lane без `Mutex` (нужна
  аккуратность с ownership соединений).
- **Access-log** — по умолчанию block-политика, потери видны в `logDropped()`,
  политики настраиваются (`stdlib/core/log.conv:107-118`;
  `runtime/cvnrt_log.c:581-583`).
- **Debug-утечки** — report-only по умолчанию, strict включается
  `CVN_DEBUG_FAIL_ON_LEAK=1`/`--leak-check=fail` (`runtime/cvnrt_debug.c:347-384`).
- **Общий изменяемый state** — `Mutex` не нужен: impure-фибры на serial lane,
  чистые задачи параллельно, счётчики — `core/atomic`
  (`docs/LANGUAGE.md:895-935,1223-1227`).
- **HTML-шаблоны** — `Builder.writeEscaped`, `compileTemplate/renderTemplate`
  (`stdlib/core/html.conv:44,86`); **regex** — `core/regex`; **query** —
  `core/query.queryInt` (`:143`); **TLS** — `core/tls`; **SQLite** —
  `core/sqlite` (`changes`/`busyTimeout` — `:194-202`).

## 4. Ловушки API (не пробелы, но без них код неверен)

- `serveStatic` ждёт путь относительно root, а не `req.target`: для `/static/*`
  срезать префикс через `*`-параметр (`stdlib/core/http.conv:1139`), иначе
  `static/static/...` → 404.
- `listen()` ставит backlog 64 (`runtime/cvnrt_net.c:46,725-727`) — для 100+
  одновременных клиентов нужен `listenBacklog(..., 512)`.
- SQLite по умолчанию `synchronous=FULL`: каждый `UPDATE hits` — fsync. Для
  счётчика — `PRAGMA journal_mode=WAL` + `synchronous=NORMAL`.
- Лимит тела — `HttpConfig.maxBodyBytes` (`defaultHttpConfig` — 8 МБ,
  `stdlib/core/http.conv:103-105`); для 413 из ТЗ — 8 КБ. Сам 413 отдаёт
  `readRequest` (`:732-736`).
- Сокеты — только TCP IPv4, без DNS/IPv6 (`docs/LANGUAGE.md:1214`).
- Нет `if`-выражений, замыканий и глобальных переменных; ветки `catch:` — одно
  выражение; `return fail[void](x)` невалидно → `try fail[void](x)`
  (`docs/LANGUAGE.md` §6, §13). Контекст приложения — `ptr App` +
  `router.addRouteCtx` (`stdlib/core/router.conv:128`).

## 5. Бонусы §8: статус

| Бонус | Статус |
|---|---|
| `/api/links/{code}/stats` | достижимо: `last_access_at` пишется в `hitLink` |
| пагинация `limit/offset` | достижимо: `core/query.queryInt` + `LIMIT/OFFSET` |
| rate limit 10/мин с IP | да: `Request.remoteAddr` (§1.1); лимитер — приложение |
| middleware (request-id/recovery/CORS) | да, вручную; first-class хуков нет (§2.1) |
| SQLite | да |
| WebSocket-чат `/ws` | транспорт да; broadcast — вручную |
| Dockerfile + healthcheck | вне языка: Linux-бинарник `cvn` + `libsqlite3.so.0` |
| 1000 редиректов / 100 клиентов | 100 параллельных POST проверены; для 1000 — backlog 512 + WAL |

## 6. Порядок добавлений в язык

1. ~~`peerAddr`/`Request.remoteAddr`~~ — выполнено (§1.1).
2. middleware-хуки в router — удобство.
3. Streaming/Range в `serveStatic`/`Response` — если статика станет большой.
4. SHA-256/HMAC — если понадобятся подписи или аналитика.

## 7. Что проверено и что нет

Проверено 2026-12-07 на прототипе (сборка `bin/cvn.exe`, запуск на
`127.0.0.1:18080`, запросы через `curl.exe`):

- `GET /healthz` → 200, `application/json; charset=utf-8`, `{"status":"ok"}`;
- `POST /api/links` → 201, `Location: /<code>`, JSON с полями `code`, `url`,
  `short_url`, `created_at`, `hits`, `expires_at`; код — 7 символов base62;
- `GET /{code}` → 302 + правильный `Location`, `hits` +1;
- `GET/DELETE /api/links/{code}` → 200 JSON; после удаления редирект и
  повторный DELETE — 404 JSON;
- `javascript:`, `ftp://`, URL > 2048, пробел в URL → 400;
- `ttl_seconds: 1` → 201, через 2 с — 404; истёкшие не попадают в список;
- пользовательский `code` → 201, занятый — 409, `api` — 400, недопустимые
  символы — 400;
- тело 9000 Б → 413; `PUT` → 405 `text/plain`;
- `/static/style.css` → 200 `text/css`, `/static/../...` → 404;
- `/` → 200 HTML, ровно 20 строк; URL с `<script>alert(1)</script>` отрисован
  как `&lt;script&gt;...`, подстроки `<script>alert` в HTML нет;
- перезапуск сервера: ссылка работает, `hits` сохраняются;
- 100 параллельных POST → 100/100 успешны, 100 уникальных кодов, 947 мс;
- access-log: `2026-12-07T10:15:21Z GET /RjUmPYT 302 0ms`.
- адрес клиента: `peerAddr` == `"127.0.0.1"`, `error.Invalid` на слушающем
  сокете (C-юнит `c-net`); `Request.remoteAddr` для keep-alive запросов и
  сверка с `peerAddr(req.sock)` (asserts в `http_e2e`);
- полный `tests/tester.nim` (C-юниты + фикстуры + e2e) — все проверки
  пройдены.

Не проверялось в этот раз:

- graceful shutdown на прототипе: CTRL_C из скрипта на Windows не
  воспроизводится; возможность покрыта фикстурами `graceful_shutdown`/
  `shutdown_*` и исходниками (`SIGTERM` — только POSIX,
  `runtime/cvnrt_signal.c`);
- Docker/Linux-сборка (в `bin/` — Windows-бинарник);
- TLS/WSS (отдельного e2e нет);
- 1000 редиректов / 100 клиентов (проверялись 100 POST; для нагрузки —
  backlog 512 + WAL).
