## Эксперимент. Попытка навайбкодить язык программирования

# Convulsions

**Компилируемый язык для kernel-кода: значения, явная память, ошибки как
значения и fibers без скрытого GC.**

Convulsions компилируется в C11 и работает поверх небольшого C-рантайма. Вы
управляете памятью через аллокатор-значение, ошибки возвращаются как `!T`, а
конкурентность строится на `spawn`/`await` и event loop.

```console
$ nimble build
$ bin/cvn run examples/hello.conv
hello, convulsions
```

## Почему Convulsions

- **Память видна.** Нет сборщика мусора и скрытых аллокаций в пользовательском
  коде: `Allocator` передаётся как значение, `create`/`free`,
  `defer`/`errdefer` — явные.
- **Ошибки — значения.** `!T` нельзя молча проигнорировать; `try`,
  `try:`-блок, `{.propagate.}` и частичный `catch:` убирают шум, не скрывая
  ошибки.
- **Fibers с автораспределением.** `spawn` кладёт задачу на пул воркеров,
  сокеты и каналы паркуют фибру в event loop, а не блокируют поток.
- **Итераторы и коллекции в `for`.** `Iterator[T]` описывает
  `next(): Option[T]`, а `seq`, `Slice`, `string` и `Buffer` итерируются
  напрямую.
- **Плоский C11-бэкенд.** Один C-файл на модуль, отдельные модульные заголовки,
  инкрементальная сборка объектов и линковка с C/`{.importc.}` без FFI-магии.
- **Данные без копий.** `Slice[T]`/`Slice[byte]` и `Buffer` заменяют
  `string`/`ptr char` в бинарных API.
- **UTF-8 и generics.** Строки с NUL-инвариантом, `Rune`; дженерики
  мономорфизируются.

```console
$ bin/cvn build examples/hello.conv
$ bin/cvn run examples/hello.conv
$ bin/cvn build --release examples/hello.conv
$ bin/cvn run --release examples/http_server.conv
```

По умолчанию — debug: `-O0 -g3`, глобальный debug-аллокатор, проверка
утечек на exit (код 3). `--release` — `-O2`, без tracking.

## Быстрый старт

```console
$ nimble build
$ bin/cvn run examples/hello.conv
$ bin/cvn run examples/objects_alloc.conv
$ bin/cvn run examples/allocators.conv
$ bin/cvn run examples/generics.conv
$ bin/cvn run examples/seq.conv
$ bin/cvn run examples/seq_slice.conv
$ bin/cvn run examples/table.conv
$ bin/cvn run examples/for_collections.conv
$ bin/cvn run examples/iterator_for.conv
$ bin/cvn run examples/iterator_break.conv
$ bin/cvn run examples/http_server.conv
$ bin/cvn run examples/json.conv
$ bin/cvn build examples/sqlite.conv --ldflags="-lsqlite3"
$ bin/cvn run examples/fibers.conv
$ bin/cvn run examples/producer_consumer.conv
$ bin/cvn run examples/error_levels.conv
$ bin/cvn run examples/echo_client.conv   # нужен запущенный echo_server
$ bin/cvn run examples/file_io.conv
```

Компилятор показывает стадии сборки в stderr; `--quiet` отключает прогресс,
`--verbose` добавляет детали.

## Hello

```conv
{.profile: kernel.}
import core/io

proc main(): !void =
  try println("hello, convulsions")
```

## Объекты и явная память

```conv
{.profile: kernel.}
import core/mem
import core/io

type
  Point = object
    x: int
    y: int

proc main(): !void =
  let a = cAllocator()
  let p = try a.create(Point)
  defer: a.free(p)

  p.x = 3
  p.y = 4
  assert(p.x + p.y == 7)
  try println("point ok")
```

Владение не отслеживается компилятором: освобождает тот, кто выделил.
`defer` выполняет очистку при выходе, `errdefer` — только при ошибке.

## Ошибки без исключений

```conv
import core/string
import core/io

proc readCode(): !int {.propagate.} =
  let r = rune(65)      # !Rune
  return int(r)         # ошибка уходит наверх

proc main(): !void {.propagate.} =
  let n = readCode()
  assert(n == 65)
  println("errors ok")
```

Частичная обработка:

```conv
let n = readInto(c, buf.slice()) catch:
  error.Closed => break
  error.WouldBlock => continue
  else => propagate
```

В `!T`-функции непокрытые коды уходят наверх. В `void`-функции нужен
`else => panic(...)`: потерять ошибку молча нельзя.

### `try:` … `catch:` — регион с обработчиком

`try:`-блок можно сразу завершить обработчиком: `try` на каждом вызове внутри
региона писать не нужно, ошибка уходит в `catch:` этого региона.

```conv
proc serve(c: Socket): !void {.propagate.} =
  while true:
    try:
      let n = readInto(c, buf.slice())    # проверка вставлена компилятором
      try write2(c, buf.view(n), n)       # и здесь
      stats.served = stats.served + 1
    catch:
      error.WouldBlock =>
        sleep(1)
        continue
      error.Closed => break
      else => propagate
```

- Внутри региона включён режим авто-`try`: любое `!T`-значение в любой позиции
  (`let x = f()`, `g()`, `discard h()`, аргумент вызова) проверяется сразу после
  вызова; на ошибке управление уходит на ветки `catch:`.
- Ветки — те же, что у постфиксного `catch:`: `error.<Code> => ...`, `else => ...`.
  Обработчик может быть блоком на несколько строк.
- Действия ветки: выражение (`panic(...)`, `try close(c)`), `break`, `continue`,
  `return ...`, `propagate`.
- Регион — оператор и значения не даёт: `let x = try: ... catch: ...` не
  компилируется. Возвращайте значение из процедуры или из ветки через `return`.
- Полнота покрытия та же, что у постфиксного `catch:`: в процедуре без `!T`
  обязателен `else` (`E-CATCH-COVERAGE`), в `!T`-процедуре непокрытые коды уходят
  наверх.
- Очистка: `defer` внутри региона срабатывает при выходе из процедуры, `errdefer`
  — только при выходе из процедуры с ошибкой; переход в обработчик региона их не
  выполняет, поэтому локально пойманная ошибка `errdefer` не запускает.
  `{.autodestroy.}`-значения, объявленные до региона, живут до конца процедуры и
  переходом не уничтожаются.
- Цена: статический `if (...) goto` сразу после вызова, без раскрутки стека и
  аллокаций; проверки видны в `--emit-c` и `--dump-ast`.

## `seq[T]` с объектами в куче

```conv
import core/seq
import core/mem
import core/io

type
  Node = object
    value: int

proc make(a: Allocator, value: int): !ptr Node =
  let p = try a.create(Node)
  p.value = value
  return p

proc build(a: Allocator): !void =
  var xs = try newSeq[ptr Node](a, 0)
  defer: xs.destroy()

  try xs.add(try make(a, 10))
  try xs.add(try make(a, 20))
  try xs.add(try make(a, 30))

  var i = 0
  var sum = 0
  while i < xs.len:
    let p = xs.get(i)
    sum = sum + p.value
    i = i + 1
  assert(sum == 60)

proc main(): !void =
  let dbg = initDebug(cAllocator())
  defer: dbg.destroy()

  try build(dbg)
  assert(debugReport(dbg) == 0)
  try println("seq-objects-ok")
```

`seq[ptr Node]` владеет элементами: `xs.destroy()` вызывает деструктор
каждого узла, затем освобождает backing. Сам по себе `ptr` невладеющий;
владение появляется у `Seq[ptr T]`, где `T` — object. Для заимствованных
указателей используйте `Slice[ptr T]` или обычное поле `ptr` внутри object.
Debug-аллокатор проверяет, что утечек нет (`debugReport == 0`).

Срезы seq — zero-copy и read-only:

```conv
let all = xs.asSlice()        # Slice[ptr Node]
let middle = xs.subSlice(1, 2)

var i = 0
var sum = 0
while i < middle.len:
  let p = middle.at(i)
  sum = sum + p.value
  i = i + 1
```

`asSlice`/`subSlice` возвращают `Slice[T]`, который смотрит в backing seq.
Для `Slice` и `.at` нужен `import core/slice`.
`add`/`reserve`/`.destroy()` инвалидируют срез; владелец seq должен жить
дольше. Изменение элемента — через `Seq.set`; срез отражает изменение, пока
backing не переаллоцирован. Полный пример:
[examples/seq_slice.conv](examples/seq_slice.conv).

Копия `Seq` разделяет backing; владелец один. `for x in xs` итерирует
элементы seq; индексации `xs[i]` пока нет.

## Концепты, `Iterator[T]` и `for`

`core/iter` определяет концепт:

```conv
type
  Iterator*[T] = concept it
    it.next(): Option[T]
```

Итератор реализует метод `next()`, возвращающий `Option[T]`:

```conv
import core/option
import core/iter
import core/io

type
  Counter = object
    n: int

proc next(c: var Counter): Option[int] =
  if c.n >= 3:
    return Option[int]()
  let v = c.n
  c.n = c.n + 1
  return Option[int](has: true, value: v)

proc main(): !void =
  var it = Counter(n: 0)
  var sum = 0
  for x in it:
    sum = sum + x
  assert(sum == 3)
  try println("iterator-for-ok")
```

- Концепт — именованный набор требований к методам; здесь `next()`.
- `for` проверяет, что тип итератора удовлетворяет `Iterator`, вызывает
  `next`, проверяет `Option.has` и связывает `x` с `Option.value`.
- `break`/`continue` работают; вложенные `for` поддерживаются.
- Итератор в `for` копируется; `next(var Counter)` мутирует копию.
- `Option[T]` — обычный value-объект с полями `has`/`value`;
  `some(v)`, `none[T]()`, `isSome`.
- Generic-ограничения (`proc f[I: Iterator[int]]`) пока нет; `for` использует
  концепт `Iterator` из `core/iter`.

### `for` по коллекциям

```conv
for x in xs:              # seq[int] -> int
  sum = sum + x

for x in xs.subSlice(1, 2):   # Slice[int] -> int
  sum = sum + x

for b in "abc":           # string -> byte (UTF-8 байт)
  bytes = bytes + int(b)

for b in buf:             # Buffer -> byte
  count = count + 1
```

- `seq[T]`/`Slice[T]` дают `T`; `string`/`Buffer` — байты.
- Длина фиксируется на входе в цикл; `add`/`reserve` внутри тела может
  переаллоцировать seq — не делайте этого.
- `for` по коллекциям не требует `import core/iter`; кастомный `Iterator` —
  требует.
- `break`, `continue` и вложенные `for` работают.

## `Table[K, V]` — хеш-таблица

```conv
import core/table
import core/mem
import core/io

proc main(): !void =
  var roles = try newTable[string, string](cAllocator())
  defer: roles.destroy()

  try roles.put("alice", "admin")
  try roles.put("bob", "user")

  let bob = roles.lookup("bob")      # Option[string], заимствованная копия
  if bob.has:
    try println(bob.value)

  try roles.put("bob", "editor")     # замена: старая пара освобождена
  assert(roles.len() == 2)
  assert(roles.remove("alice"))
  assert(not roles.hasKey("alice"))
  roles.clearAll()
  assert(roles.isEmpty())
```

- `Table[K, V]` — ассоциативный массив на хеш-таблице с цепочками:
  старт с 8 бакетов, рост при load factor > 1, средняя сложность O(1),
  худшая — O(n) при коллизиях.
- `hash(x)` — встроенная функция для ключей: `int`, `bool`, `char`/`byte`,
  `Rune`, `string`, `ptr`/`pointer`; для `string` хеш считается по содержимому.
  Хеш детерминированный (без рандомизации) и неотрицательный.
- Ключи должны поддерживать `==` и `hash`. `string` сравнивается по
  содержимому (`==`/`!=`); `<`/`>` для строк нет. Объекты, `Slice` и `Buffer`
  ключами быть не могут.
- `put` передаёт владение `key` и `value`; при замене, `remove` и `clearAll`
  старые пары освобождаются. `lookup` возвращает `Option[V]` с заимствованной
  поверхностной копией: её нельзя уничтожать и передавать обратно в `put`
  (замена сначала освобождает старую пару).
- Имена `lookup`/`clearAll` выбраны, чтобы не конфликтовать с `get`/`clear`
  из `core/seq`: в языке нет перегрузок, а `import` вносит все экспорты.
- `newTable[int, string](a)` требует явных аргументов типа; `len()` и
  `isEmpty()` — методы, вызываются со скобками.
- Копия `Table` — поверхностная и делит хранилище (как `Seq`); владелец один.
- `t.destroy()` освобождает бакеты, слоты, ключи и значения.

## HTTP/1.1

```conv
import core/http
import core/net
import core/slice
import core/mem
import core/io

proc handleConn(c: Socket): !void {.propagate.} =
  let a = arenaAllocator(cAllocator(), 16 * 1024)
  defer: a.destroy()

  var conn = try newHttpConn(a, c, defaultHttpConfig())
  defer: conn.destroy()
  while true:
    let req = readRequest(conn) catch:
      error.Closed => break
      error.Invalid => break
      else => propagate
    if req.status != 0:
      break
    let res = Response(status: 200, body: "hello\n".bytes(),
                       contentType: "text/plain".bytes())
    try writeResponse(conn, req, res)
    if req.close:
      break

proc main(): !void {.propagate.} =
  let l = listen("0.0.0.0", 8080)
  while true:
    let c = l.accept()
    discard spawn handleConn(c)
```

[examples/http_server.conv](examples/http_server.conv) — reference server с
роутером:

`core/router` определяет `Handler = proc(req, res): !void`:

```conv
import core/router
import core/http

proc hello(req: Request, res: var Response): !void =
  res.status = 200
  res.body = "hello\n".bytes()
  res.contentType = "text/plain".bytes()

proc user(req: Request, res: var Response): !void =
  let p = param(req, "id")
  res.status = 200
  if p.has:
    res.body = p.value

proc main(): !void {.propagate.} =
  var router = try newRouter(cAllocator())
  try router.addRoute("GET", "/hello", hello)
  try router.addRoute("GET", "/users/:id", user)
  # ... listen/accept/spawn handleConn(..., router)
```

```console
$ bin/cvn run examples/http_server.conv
$ curl -v http://127.0.0.1:8080/hello
```

- `HttpConn`: буферизованный HTTP/1.1-парсер/писатель.
- Keep-alive, pipelining, `Content-Length`, chunked request body,
  `100-continue`. Chunked body — в пределах connection buffer (16 KiB).
- `core/router`: `Handler = proc(req, res): !void`, exact/`:param`/`*`,
  404/405, HEAD→GET.
- Function values — только top-level non-generic `!void`-процедуры;
  closures и захват состояния не поддержаны.
- Заголовки/тело — zero-copy `Slice[byte]`; `Request`/`Response` value.
- `write2` и `TCP_NODELAY`, `listenBacklog`, HTTP `Date`.
- Лимиты: 16 KiB заголовки, 8 MiB тело, 100 заголовков.
- Нет TLS, HTTP/2, chunked/streaming response, middleware и route groups.
- Таймауты slowloris пока не реализованы — ставьте сервер за reverse proxy.

## JSON

```conv
import core/json

type
  User* = object {.derive: json.}
    name*: string
    age*: int
    tags*: seq[string]

let text = try toJson(user, cAllocator())
defer: text.destroy()

var copy = try fromJson[User](text, cAllocator())
defer: copy.destroy()
```

- `{.derive: json.}` — встроенный derive-провайдер.
- `toJson`/`fromJson[User]`/`.destroy()`.
- `int`, `bool`, `string`, `Option[T]`, `Seq[T]`, вложенные derived objects.
- Декодированные строки/Seq освобождаются `.destroy()`.
- Нет float, JSON tree, custom names, map/enum и произвольных макросов.

## SQLite

```conv
import core/sqlite

var db = try openDb(cAllocator(), "app.db")
defer: db.destroy()

try exec(db, "CREATE TABLE users(id INTEGER, name TEXT)")
var ins = try prepare(db, "INSERT INTO users VALUES(?, ?)")
defer: ins.destroy()
try ins.bindInt(1, 1)
try ins.bindText(2, "Alice")
discard try ins.step()
```

- Opaque `sqlite3`/`sqlite3_stmt`, `Db`/`Statement`.
- `prepare`/`bind*`/`step`/`column*`.
- `bindText` копирует строку в statement.
- `exec` — один statement; callbacks не поддержаны.
- Сборка: `--cflags=-I<sqlite>` и `--ldflags=-lsqlite3`.

## Унифицированный destroy

```conv
type
  User = object
    name: string
    tags: seq[string]

var u = User(...)
u.destroy()          # string, seq, option, object — рекурсивно
```

- Для custom cleanup — `{.destructor.}` на `proc destroyX(x: var T)`.
- `Slice`/`ptr` невладеющие; `.destroy()` для них запрещён.
- `Seq[ptr T]` владеет pointee-элементами; `a.free(p)` освобождает только
  выделение, поля — через `p[].destroy()`.

## `{.autodestroy.}` — авто-`destroy` локальных значений

```conv
import core/mem
import core/string
import core/io

proc report(d: Allocator): !void {.autodestroy.} =
  let head = try concat(d, "hello", ", ")
  let full = try concat(head, "world")
  try println(full)

proc main(): !void =
  let d = initDebug(cAllocator())
  defer: d.destroy()
  try report(d)
  assert(debugReport(d) == 0)
```

Компилятор сам вставляет `defer: head.destroy()` и `defer: full.destroy()`
сразу после объявлений на верхнем уровне тела процедуры. Очистка идёт через
существующий механизм `defer`, поэтому срабатывает на **всех** выходах:
обычный `return`, ошибка `try`, `propagate` и конец процедуры, в порядке LIFO.

- Прагма — утверждение автора: «все владеющие локальные значения этой
  процедуры живут до её конца». Ничего не выводится автоматически; ставится
  там, где автор считает это уместным.
- Автоочистка применяется к типам, для которых допустим `.destroy()`:
  `string`, `Seq`, `Buffer`, `Table`, `Option` с владеющим значением, объекты
  с владеющими полями и типы с `{.destructor.}` (аллокаторы, `Channel`,
  `HttpConn`, `Statement`, ...). `Slice`, `ptr`, `pointer` и importc-типы без
  деструктора не затрагиваются — для них остаются `a.free(p)` и `close()`.
- `{.autodestroy.}` на модуле включает политику для всех процедур модуля;
  `{.noautodestroy.}` на процедуре её отменяет. `{.autodestroy.}` на
  generic-процедуре переносится на каждую инстанциацию.
- Компилятор проверяет утверждение и отказывается собирать процедуру, где оно
  невыполнимо:
  `E-AUTODESTROY-ESCAPE` — значение возвращается или уходит в `spawn`;
  `E-AUTODESTROY-ALIAS` — поверхностная копия вида `let x = y`;
  `E-AUTODESTROY-ASSIGN` — владение передаётся присваиванием в поле/переменную
  или копируется в поле конструктора `T(field: y)`.
  Лечение: убрать прагму из процедуры (и освобождать явно) либо не передавать
  значение наружу. `{.noautodestroy.}` на процедуре снимает и политику модуля.
- Ограничения (осознанные):
  - локальные значения внутри `if`/`while`/`for` не покрываются: `defer` там
    запрещён, поэтому тело цикла освобождает значения само;
  - функции, которые забирают или разделяют владение (`put`, `add`, `lookup`,
    `Seq.get` и т.п.), по типам неотличимы от обычной передачи параметра —
    такие значения нельзя оставлять под `{.autodestroy.}`. Поэтому
    `{.autodestroy.}` на модуле включайте только там, где заимствующих API нет,
    а по умолчанию предпочитайте прагму на конкретной процедуре;
  - срез/указатель, сохранённый в переменную и возвращённый позже, не
    отслеживается;
  - при переприсваивании `var x = ...` освобождается только последнее
    значение, промежуточные нужно освобождать самому.
- В debug-сборке ошибки автоочистки видны сразу: debug-аллокатор сообщает о
  двойном освобождении и утечках (код возврата 3).

## Fibers и producer–consumer

```conv
import core/concurrency
import core/mem
import core/io

proc producer(ch: Channel): !void {.propagate.} =
  ch.send("alpha")
  ch.send("beta")
  ch.send("gamma")
  ch.closeChannel()

proc consumer(ch: Channel): !int =
  var total = 0
  while true:
    let item = ch.recv() catch:
      error.Closed => break
      else => propagate
    total = total + item.len
    item.destroy()
  return total

proc main(): !void {.propagate.} =
  let ch = newChannel(cAllocator(), 1)
  defer: ch.destroy()

  let p = spawn producer(ch)
  let c = spawn consumer(ch)
  discard await p
  let total = await c
  assert(total == 14)
  println("producer-consumer-ok")
```

`Channel` ограниченный; `send`/`recv` уступают планировщику при заполнении и
опустошении. Работает и с `--workers=1`.

## Сокеты на `Slice[byte]`

```conv
import core/net
import core/slice
import core/mem
import core/io

proc handle(c: Socket): !void {.propagate.} =
  defer: c.close()
  let buf = newBuffer(cAllocator(), 4096)
  defer: buf.destroy()

  while true:
    let n = readInto(c, buf.slice()) catch:
      error.Closed => break
      error.WouldBlock => continue
    write(c, buf.view(n))

proc main(): !void {.propagate.} =
  let l = listen("0.0.0.0", 7700)
  println("echo server on 127.0.0.1:7700")
  while true:
    let c = l.accept()
    discard spawn handle(c)
```

`readInto` и `write` принимают `Slice[byte]`; `Buffer` — владелец памяти.
EOF/закрытие — `error.Closed`. DNS, IPv6, UDP и TLS пока нет.

На Windows сокеты работают через тот же порт завершения, что и файлы:
`WSARecv`/`WSASend`/`AcceptEx`/`ConnectEx` с overlapped-операциями, фибра
паркуется до пакета завершения — `WSAPoll` в event loop не используется.
На POSIX — epoll и ожидание готовности дескриптора (`cvn_task_wait_fd`).

## Файлы: синхронный и асинхронный ввод-вывод

```conv
import core/mem
import core/file
import core/slice
import core/io

proc main(): !void {.propagate.} =
  let a = cAllocator()
  var f = try openFile(a, "data.bin", "w+")
  try writeFile(f, "hello".bytes())
  try flushFile(f)                        # fsync / FlushFileBuffers
  assert(tellFile(f) == 5)
  try seekFile(f, 0)
  let buf = try newBuffer(a, 64)
  defer: buf.destroy()
  let n = try readIntoFile(f, buf.slice())   # 0 в конце файла, не ошибка
  assert(n == 5)
  try closeFile(f)
  f.destroy()
```

- `openFile` — операции блокируют текущую фиберу. Работает на всех платформах и
  **не требует fiber-рантайма**: линкуется только `cvnrt_file.c`.
- `openFileAsync` — те же операции, но фибра паркуется в event loop: воркер
  берёт другие задачи, пока идёт ввод-вывод. Windows — overlapped I/O + IOCP
  (`FILE_FLAG_OVERLAPPED`, порт завершения общий с сокетами). На остальных
  платформах — `error.Io`: backend добавляется за тем же интерфейсом
  (`cvn_file_async_ops`).
- Режимы: `r`, `w`, `a`, `r+`, `w+`, `a+` (+ необязательный `b`); путь — UTF-8
  (на Windows конвертируется в UTF-16).
- `readIntoFile` возвращает `0` в конце файла; `writeFile` принимает
  `Slice[byte]` — `"x".bytes()` или `buf.slice()`.
- На хэндл — одна операция: вторая во время первой получает
  `error.WouldBlock`. `closeFile` безопасен при операции в полёте — она
  завершится `error.Cancelled`, а состояние освободится после её завершения.
- `f.destroy()` освобождает состояние (деструктор); под `{.autodestroy.}`
  вызов не нужен. Копия `File` — поверхностная, как `Channel`/`Seq`:
  состояние одно, владелец один.
- Гранулярность: `cvnrt_file.c` попадает в бинарник только если файлы реально
  используются, а `cvnrt_file_async.c` + `cvnrt_fiber.c` — только при
  `openFileAsync`.
- [examples/file_io.conv](examples/file_io.conv) — оба пути в одной программе.

## Generics

```conv
type
  Box*[T] = object
    value*: T

proc get*[T](b: Box[T]): T =
  return b.value

proc main(): !void =
  let b = Box[int](value: 42)
  assert(get(b) == 42)
  try println("generic ok")
```

Инстанцирование мономорфное: каждый `Box[int]`/`Box[string]` — отдельный
C-тип, без runtime-стирания.

## UTF-8

```conv
import core/string
import core/io

proc main(): !void =
  let s = "привет🙂"
  assert(runeLen(s) == 7)
  try println(s)
```

`string` хранит UTF-8, NUL-инвариант и длину в байтах; `runeAt`,
`runeOffset`, `validate` и `fromRune` работают с Unicode.

## Что уже работает

| Возможность | Статус |
|---|---|
| `kernel`, C11, gcc, плоский набор C-единиц по модулям | да |
| Инкрементальная сборка: кэш объектов, выборочный runtime | да |
| Объекты, `ptr T`, `create`/`free` | да |
| Аллокаторы и debug-утечки | да |
| Дженерики | да |
| UTF-8-строки | да |
| `!T`, `try:`, `{.propagate.}`, `catch:` | да |
| `try:` … `catch:` — регион с обработчиком | да |
| Fibers, `spawn`/`await`, `sleep` | да |
| `Channel` (bounded, строки) | да |
| TCP IPv4-сокеты (Windows: IOCP, POSIX: epoll) | да |
| `Slice[T]`, `Slice[byte]`, `Buffer` | да |
| `seq[T]`, `newSeq`, `add`, `get`/`set` | да |
| `seq.asSlice`/`subSlice` → `Slice[T]` | да |
| `Table[K,V]` — хеш-таблица (chaining, рост) | да |
| `==`/`!=` для `string` по содержимому, `hash(x)` | да |
| `Option[T]`, концепт `Iterator[T]`, `for` | да |
| HTTP/1.1 primitives, keep-alive, pipelining, chunked | да |
| HTTP router, `:param`, `*`, 404/405/HEAD | да |
| `{.derive: json.}`, `toJson`/`fromJson` | да |
| FFI: `importc`, `var ptr`, `nullPointer`, `{.link.}`, SQLite | да |
| debug по умолчанию, `--release` | да |
| unified `x.destroy()` + `a.free(p)` | да |
| файлы: sync `open/read/write/seek/flush/close` | да |
| файлы: async (Windows: overlapped + IOCP) | да |
| файлы: async на Linux/macOS | нет (заглушка `error.Io`) |
| `{.autodestroy.}` / `{.noautodestroy.}` (процедура и модуль) | да |
| `user`-профиль, VM, GC | нет |
| `for` по диапазонам, generic constraints | нет |
| `class`, `union`/`enum` | нет |
| `thread`-исполнитель, TLS/DNS | нет |

## CLI

```text
cvn build <entry.conv> [-o <bin>]
cvn run <entry.conv> [-- args]
cvn clean [--cache-dir=DIR] [--older-than=DAYS] [--max-size=MB] [--dry-run]
cvn version
```

Полезные флаги: `--emit-c=DIR`, `--emit-c-single=FILE`, `--cc`, `--cflags`,
`--path`, `--runtime-path`, `--cache-dir=DIR`, `--no-cache`,
`--cache-max-age=DAYS`, `--cache-max-size=MB`, `--workers`, `--stack-size`,
`--dump-ast`, `--dump-hir`, `--keep-temp`, `--quiet`, `--verbose`.

### Стилизованный вывод

В интерактивном терминале сообщения компилятора окрашены и помечены
иконками: `➜` — стадия, `·` — подробность, `ℹ` — информация, `✓` — успех,
`✗` — ошибка. Диагностики выделяют путь, `line:col` и код ошибки.

- `NO_COLOR=1` — выключить цвета;
- `CVN_COLOR=1` (или `CLICOLOR_FORCE=1`) — включить принудительно, в том числе
  при перенаправлении в файл; эти переменные переопределяют `NO_COLOR`;
- `TERM=dumb` — выключить цвета;
- при перенаправлении вывода ANSI-коды не пишутся, поэтому логи и тесты
  остаются чистыми.

На Windows компилятор сам включает `ENABLE_VIRTUAL_TERMINAL_PROCESSING` для
stdout/stderr и UTF-8 code page; на старых консолях без VT автоматически
используется обычный текст.

### Инкрементальная сборка

Компилятор генерирует отдельный C-файл и заголовок на модуль и компилирует
только достижимые процедуры. Runtime разбит на мелкие единицы (core, string,
utf8, io, http, alloc/fixed/arena/stack/debug, fiber, net, channel, seq, hash,
json); они выбираются по фактически вызванным `cvn_*`-символам, а не по
фиксированному списку. Неиспользуемые функции выбранных файлов удаляются
`-ffunction-sections`/`--gc-sections`. Объектные файлы кэшируются: повторная
сборка без изменений не вызывает `cc -c`, только линковку. Фронтенд
(`sema`/`lower`/кодогенерация) остаётся whole-program.

```console
$ bin/cvn build examples/hello.conv --verbose
$ bin/cvn build examples/hello.conv --verbose   # cache hit для всех объектов
$ bin/cvn clean --older-than=7 --max-size=512
```

По умолчанию кэш лежит в `%LOCALAPPDATA%\cvn\cache` (Windows) или
`~/.cache/cvn` (Unix); каталог задаётся `--cache-dir` или `CVN_CACHE_DIR`,
отключается `--no-cache`. `cvn clean` удаляет весь кэш или чистит по возрасту
и размеру. Подробности — [BUILD](docs/BUILD.md).

## Документация

- [Описание языка](docs/LANGUAGE.md) — сводный компактный документ по всем
  разделам `docs/`.
- [Дизайн языка](docs/DESIGN.md) — типы, память, ошибки, ABI.
- [MVP и ограничения](docs/MVP.md) — что реализовано, примеры, тесты.
- [HTTP/1.1](docs/HTTP.md) — API, лимиты, производительность, безопасность.
- [JSON](docs/JSON.md) — derive, encode/decode, ownership.
- [FFI](docs/FFI.md) — importc, var-параметры, C-строки, link.
- [SQLite](docs/SQLITE.md) — binding, prepared statements.
- [Destroy](docs/DESTROY.md) — унифицированное освобождение.
- [Сборка](docs/BUILD.md) — единицы C, кэш объектов, выборочный runtime.
- [Аллокаторы](docs/MEMORY.md) — выбор allocator-а, arena, debug, lifetime.
- [Примеры](examples) — hello, объекты, аллокаторы, generics, seq, table,
  fibers, producer–consumer, сокеты, файлы, ошибки, Slice.

## Лицензия

См. файл `LICENSE` в корне репозитория, если он присутствует.
