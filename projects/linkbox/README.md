# LinkBox

Сервис коротких ссылок на **Convulsions** (system-профиль, только стандартная
библиотека). Полная реализация ТЗ `linkbox.md`: обязательные требования §1–6
и все бонусные уровни §8.

## Возможности

- HTTP/1.1-сервер: роутинг, JSON, HTML с экранированием, статика.
- SQLite-хранилище (`links`), WAL + `synchronous=NORMAL`, busy timeout.
- CLI: `serve`, `--port`, `--data`, `--static`, `--rate-limit`,
  `--debug-endpoints`, `--help`.
- Access-log в stdout: `2026-01-01T12:00:00Z POST /api/links 201 12ms`.
- Graceful shutdown: SIGINT/SIGTERM (POSIX), Ctrl+C / Ctrl+Break (Windows),
  exit 0.
- Бонусы: `stats`, пагинация, per-IP rate limit, request-id, CORS, recovery
  после паники, WebSocket-чат `/ws`, Dockerfile + healthcheck.

## Сборка и запуск

Из корня репозитория Convulsions (компилятор `bin/cvn` должен быть собран):

```console
# Windows
bin\cvn.exe build projects\linkbox\linkbox.conv -o projects\linkbox\build\linkbox.exe

# Linux/macOS
bin/cvn build projects/linkbox/linkbox.conv -o projects/linkbox/build/linkbox
```

Запуск (из каталога проекта, чтобы `./static` и `./data` были рядом):

```console
cd projects/linkbox
build/linkbox serve --port 8080 --data ./data
# или с явными путями из любого каталога:
build/linkbox serve --port 8080 --data ./data --static ./static
```

Опции:

| Опция | По умолчанию | Назначение |
|---|---|---|
| `--port`, `-p` | `8080` | порт |
| `--data`, `-d` | `./data` | каталог данных, создаётся при старте |
| `--static`, `-s` | `./static` | каталог статики для `/static/*` |
| `--rate-limit`, `-r` | `10` | созданий в минуту с одного IP; `0` — выключено |
| `--debug-endpoints`, `-D` | выкл. | включает `GET /api/_panic` (проверка recovery) |

## API

| Метод | Путь | Назначение |
|---|---|---|
| `GET` | `/` | HTML: форма и последние 20 ссылок |
| `POST` | `/api/links` | создать ссылку: `{"url":"https://...","ttl_seconds":3600,"code":"my-link"}` |
| `GET` | `/api/links` | список: `?limit=20&offset=0` → `{items,total,limit,offset}` |
| `GET` | `/api/links/{code}` | метаданные ссылки |
| `GET` | `/api/links/{code}/stats` | `hits`, `created_at`, `last_access_at` |
| `DELETE` | `/api/links/{code}` | удалить ссылку |
| `GET` | `/{code}` | 302 на исходный URL, `hits + 1` |
| `GET` | `/healthz` | `{"status":"ok"}` |
| `GET` | `/static/*` | статика из `--static` (traversal-safe) |
| `GET` | `/ws` | WebSocket-чат (broadcast) |
| `OPTIONS` | `/api/*` | CORS-preflight, 204 |
| `GET` | `/api/_panic` | только с `--debug-endpoints`: намеренная паника (500) |

Правила: только `http://`/`https://`, URL ≤ 2048 байт без пробелов и
управляющих; код `1..32` из `[A-Za-z0-9_-]`, занятые и зарезервированные
(`api`, `static`, `healthz`, `ws`) отклоняются; при коллизии генерация
повторяется; истёкший `ttl` — 404; тело запроса > 8 КиБ — 413.

Каждый ответ содержит `X-Request-Id`; ответы API — CORS-заголовки и
`X-Content-Type-Options: nosniff`. Превышение лимита — 429 с `Retry-After`
(лимит считает попытки `POST /api/links` с одного IP). Паника в хендлере
перехватывается `recover` и превращается в 500 JSON, сервер продолжает
работать.

Примеры:

```console
curl -i http://localhost:8080/healthz
curl -i -X POST http://localhost:8080/api/links \
  -H 'Content-Type: application/json' -d '{"url":"https://example.com"}'
curl -i http://localhost:8080/<code>
curl -i http://localhost:8080/api/links/<code>/stats
curl -i 'http://localhost:8080/api/links?limit=5&offset=0'
```

## Тесты

Приёмочный скрипт на Python 3.7+ (только stdlib) сам поднимает сервер на
свободном порту с временным каталогом данных:

```console
# по умолчанию берётся build/linkbox (на Windows — build/linkbox.exe)
python3 projects/linkbox/tests/acceptance.py
# + нагрузочный тест: 1000 редиректов, 100 параллельных клиентов
python3 projects/linkbox/tests/acceptance.py --load
# другой бинарник/порт: --bin path/to/linkbox --static path/to/static
```

Проверяются: API и валидация, TTL, SQLite-персистентность после рестарта,
статика и traversal, HTML-экранирование и 20 строк, пагинация, stats,
per-IP rate limit (429 + Retry-After), CORS/request-id, recovery, WebSocket-чат
(два клиента), graceful shutdown (SIGTERM/CTRL_BREAK → exit 0), 100
параллельных созданий и нагрузочный сценарий.

## Docker

```console
docker build -f projects/linkbox/Dockerfile -t linkbox .
docker run --rm -p 8080:8080 -v linkbox-data:/data linkbox
```

Dockerfile — двухстадийный: Nim 2.2.0 + сборка `cvn` и сервиса, затем
`debian:bookworm-slim` с `libsqlite3-0`, `HEALTHCHECK` на `/healthz` и
volume `/data`. **Образ не собирался в среде разработки (Docker
отсутствовал)** — при первой сборке возможна правка версии Nim/URL tarball.

## Ограничения

- WebSocket: один hub-фибер — единственный писатель data-кадров; control-кадры
  (pong/close) библиотека `core/fiber/http` может отправить из фиберы соединения,
  поэтому при одновременном ping/close теоретически возможно перемешивание
  кадров. Медленный клиент создаёт backpressure для рассылки (это осознанно).
- Очередь чата кольцевая (256 сообщений): при переполнении сообщения
  отбрасываются (`chatDropped`).
- TLS/WSS, IPv6, горизонтальное масштабирование и миграции схемы — вне рамок.
- SQLite-файл один (`<data>/links.db`), WAL-режим.
