# HTTP/1.1

`core/http` — HTTP/1.1 parser/writer поверх `core/net` и fibers. TLS,
HTTP/2 и WebSocket не входят.

## API

```conv
import core/http
import core/net
import core/mem

var conn = try newHttpConn(cAllocator(), sock, defaultHttpConfig())
defer: deinitHttpConn(conn)

let req = try readRequest(conn)
if req.status != 0:
  return
let res = Response(status: 200, body: "hello\n".bytes(),
                   contentType: "text/plain".bytes())
try writeResponse(conn, req, res)
```

- `HttpConn` владеет сокетом и буферами.
- `newHttpConn` принимает любой `Allocator`; аллокатор должен жить дольше
  соединения, `deinitHttpConn` — до `arenaDeinit`.
- `Request`/`Response` — значения.
- `headers`/`body` — borrowed `Slice[byte]`; живут до следующего
  `readRequest`/`deinitHttpConn`.
- `header(req, "host")`, `headerInt`, `methodIs`, `targetIs`.
- `writeError`, `writeResponse`.

## Роутинг

```conv
type
  Handler* = proc(req: Request, res: var Response): !void

var router = try newRouter(a)
try router.addRoute("GET", "/hello", hello)
try router.addRoute("GET", "/users/:id", user)
try router.addRoute("GET", "/static/*", static)

let status = try router.handle(req, res, params)  # 0, 404, 405
```

- `Handler` — C function pointer; top-level non-generic `!void`-процедуры.
- Exact, `:param` (один сегмент), `*` (остаток пути).
- Query строка отрезается; percent-decoding нет.
- `params` — caller-owned `Seq[Param]`, заполняется на match.
- `Request.params`/`param(req, "id")`; значения — borrowed slices.
- 405, если path совпал, method — нет; HEAD fallback на GET; `*` method.
- Routes — порядок регистрации; первый match.
- Дубликаты не диагностируются.
- Нет middleware/групп/regex/URL-decode и closures.

## Поведение

- Request line `METHOD SP target SP version CRLF`; только CRLF.
- HTTP/1.1 keep-alive по умолчанию; HTTP/1.0 — close.
- `Host` обязателен для 1.1.
- `Content-Length` или `Transfer-Encoding: chunked`; TE+CL → 400.
- Chunked request body; trailers потребляются. Chunked body должен
  помещаться в connection buffer (16 KiB), иначе 413.
- `Expect: 100-continue` → interim 100 перед телом.
- Pipelining: несколько запросов на соединении, ответы по порядку.
- HEAD/204/304 — без тела; `Content-Length` корректен.
- Ошибки: 400, 413, 417, 431, 501, 505; ответ и закрытие.
- Response body известен: всегда `Content-Length`; chunked responses нет.

## Лимиты

| Параметр | Значение |
|---|---|
| head | 16 KiB |
| body | 8 MiB |
| headers | 100 |
| connection buffer | 16 KiB |

Настраиваются `maxHeaderBytes`/`maxBodyBytes`; число заголовков — 100.

## Производительность

- Zero-copy заголовки/тело; без `string` в hot path.
- Переиспользование `Seq[Header]`, body/wire буферов.
- `write2` — заголовки и тело двумя write-вызовами (TCP_NODELAY).
- Один fiber на соединение, keep-alive/pipelining.
- `Date` кэшируется на секунду в thread-local.

Benchmark:

```console
$ bin/cvn run examples/http_server.conv
$ wrk -t4 -c256 -d10s http://127.0.0.1:8080/hello
```

## Безопасность

- Лимиты на head/body/headers; strict CRLF; reject TE+CL и duplicate CL.
- Нет obs-fold; полной валидации control chars в значениях пока нет.
- **Таймаутов чтения и slowloris-защиты пока нет** — ставьте за reverse
  proxy (nginx/caddy) с idle/header timeouts.
- Нет TLS; терминация TLS — на proxy.

## Ограничения

- Нет middleware/route groups/автоматического 405 на уровне фреймворка.
- Нет chunked/streaming responses, SSE, HTTP/2, WebSocket.
- Нет graceful shutdown, connection limit, max requests per connection.
- `readRequest` protocol errors уже отправляют ответ и возвращают
  `Request.status != 0`.
