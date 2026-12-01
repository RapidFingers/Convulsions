# Convulsions MVP (v0.29): kernel, UTF-8, объекты, аллокаторы, debug/release, unified destroy, generics, seq, Option, concepts, for, HTTP/1.1, router, JSON derive, FFI/SQLite, fibers, sockets, ошибки, Channel, Slice, инкрементальная сборка

Минимальный компилятор языка Convulsions: профиль `kernel`, бэкенд `native`
(HIR → C11 → gcc). Реализует hello world, UTF-8-модель `string`,
value-объекты и их аллокацию в куче, аллокаторы,
отчёт об утечках с типом и `file:line`, мономорфизируемые дженерики,
`spawn`/`await` под исполнителем `fiber` с пулом воркеров и event loop,
TCP-сокеты поверх фибр, уровни обработки ошибок `try:`/`{.propagate.}`/
частичный `catch:`/`errdefer`, fiber-aware `Channel`, `Slice[T]`/`Buffer`, `seq[T]` и видимый прогресс сборки.
Спецификация языка — [DESIGN.md](DESIGN.md).

## Сборка и запуск

```console
$ nimble build                      # -> bin/cvn.exe
$ bin/cvn run examples/hello.conv
hello, convulsions
$ bin/cvn run examples/objects.conv
objects ok
$ bin/cvn run examples/objects_alloc.conv
objects-alloc ok
$ bin/cvn run examples/allocators.conv
allocators ok
$ bin/cvn run examples/leak_debug.conv
leak-debug ok
$ bin/cvn run examples/generics.conv
generics ok
$ bin/cvn run examples/error_levels.conv
error-levels-ok
$ bin/cvn run examples/seq.conv
seq-objects-ok
$ bin/cvn run examples/seq_slice.conv
seq-slice-ok
$ bin/cvn run examples/iterator_for.conv
iterator-for-ok
$ bin/cvn run examples/iterator_break.conv
iterator-control-ok
$ bin/cvn run examples/for_collections.conv
for-collections-ok
$ bin/cvn run examples/http_server.conv
http server on 127.0.0.1:8080
$ bin/cvn run examples/json.conv
{"name":"Bob",...}
json-ok
$ bin/cvn run examples/producer_consumer.conv
producer-consumer-ok
$ bin/cvn run examples/fibers.conv
fibers ok
$ bin/cvn build examples/fibers.conv --workers=1 -o build/fibers1

$ bin/cvn build examples/echo_server.conv -o build/echo_server
$ build/echo_server        # слушает 127.0.0.1:7700
$ bin/cvn run examples/echo_client.conv
echo-client-ok
```

`stdlib` и `runtime` ищутся рядом с бинарником (`bin/../stdlib`,
`bin/../runtime`); из другого каталога задайте `--path` и `--runtime-path`.

## Вывод компилятора

По умолчанию прогресс идёт в **stderr**, поэтому stdout остаётся программе и
дампам. Пример:

```text
cvn: сборка examples/hello.conv
cvn: [1/6] импорт модулей
cvn:       модулей: 4 (0.001s)
cvn: [2/6] семантический анализ
cvn:       процедур: 42, типов: 0 (0.000s)
cvn: [3/6] понижение в HIR
cvn:       процедур: 1 из 42, инструкций: 21 (0.000s)
cvn: [4/6] генерация C
cvn:       файлов: 6, C: 2.0 КиБ (0.000s)
cvn: [5/6] подготовка
cvn:       сгенерировано: 6, runtime-файлов: 15 (0.001s)
cvn: [6/6] компиляция C
cvn:       gcc, объектов: 8, кэш: 8 hit / 0 miss (0.180s)
cvn: готово: build/hello.exe (0.332s)
```

- `--verbose` — пути, список модулей, HIR-счётчики, точная команда cc,
  `compile:`/`cache hit:`, список выбранных runtime-файлов.
- `--cache-dir=DIR`, `--no-cache`, `--cache-max-age=DAYS`,
  `--cache-max-size=MB` — управление объектным кэшем; `cvn clean` — очистка.
- `-q`/`--quiet` — без прогресса; ошибки остаются.
- `-v` — по-прежнему версия; подробный режим — `--verbose`.
- `--quiet --verbose` — `E-CLI`.
- `cvn run` добавляет строку `cvn: запуск: ...`; stdout программы не меняется.
- При ошибке печатается `cvn: ошибка на этапе: <стадия>`, затем `error[...]`.

## Поддерживаемое подмножество

| Область | Что работает |
|---|---|
| Модули | `{.profile: kernel.}`, `{.header.}`, `import m/path` (все экспорты), `from m/path import a, b`, `*`-экспорт, запрет циклов |
| Типы | `void`, `int`, `bool`, `char`, `string`, `Rune`, `pointer`, `ptr T`, `!T`, `object` с полями, непрозрачный `{.importc.}`-`object` |
| Литералы | целые, строковые `"..."`, байтовые `b"..."`, char `'a'`/`'\xFF'` |
| Объекты | `T(f: v, ...)`, `T()`, `p.x`, `p.a.b`, `p = q`, копии, вложенность, `ptr`-поля |
| Аллокация объектов | `a.create(T)`, `a.create(T, value)`, `a.free(p)`, `p.x` через `ptr`, `p[]` |
| Отладка утечек | тип и `file:line` для `create`, `debugReport`, автоотчёт на exit, `CVN_DEBUG_FAIL_ON_LEAK=1` |
| Дженерики | `[T]` у типов/процедур, `Box[int]`, вывод и явная конкретизация, вложенность, `create(Box[int])` |
| Fibers | `spawn f(args)`, `await t`, `sleep(ms)`, пул воркеров, event loop, `--workers`, `--stack-size` |
| Channel | `newChannel(a, capacity)`, `send`, `recv`, `closeChannel`, `.destroy()`; bounded строковый канал на fibers |
| Slice | `Slice[T]`, `Slice[byte]`, `sub`, `at`, `bytes`, `Buffer`, `newBuffer`, `slice`, `view`, `.destroy()` |
| Seq | `seq[T]`/`Seq[T]`, `newSeq`, `reserve`, `add`, `get`, `set`, `len`/`cap`, `.destroy()`, `asSlice`, `subSlice` |
| Option/concepts | `Option[T]`, `some`, `none`, `isSome`, `concept`, `Iterator[T]`, `for` по iterator |
| `for` collections | `for` по `seq[T]`, `Slice[T]`, `string`, `Buffer`; string/Buffer — байты |
| HTTP/1.1 | `HttpConn`, `readRequest`, `writeResponse`, keep-alive, pipelining, CL, chunked request, 100-continue |
| Router | `Handler`, `addRoute`, exact/`:param`/`*`, 404/405, HEAD→GET, function pointers |
| JSON | `{.derive: json.}`, `toJson`, `fromJson[T]`, `.destroy()`, Option/Seq/nested |
| Control flow | `if/elif/else`, `while`, `break`, `continue`, `true/false` |
| Ошибки | `try expr`, `try:`-блок, `{.propagate.}`, частичный `catch:` с `error.<Code>`, `errdefer:`, `panic` |
| Сокеты | `core/net`: `Socket`, `listen/accept/connect/readInto(Slice[byte])/write(Slice[byte])/close/shutdownWrite/localPort`, TCP IPv4 |
| Аллокаторы | `null/c/page/fixed/arena/stack/task`, `initDebug`, байтовые `alloc/free/realloc`, `memFill/memByte/...` |
| Выражения | имена, вызовы, UFCS, `try`, `-`, `not`, арифметика, сравнения скаляров, `s.len`, `sizeof/alignof/offsetof`, `T(x)` |
| Операторы | `let`, `var`, `return`, `discard`, `defer:`, `try`, `assert(cond[, "msg"])`, присваивание `lhs = expr` |
| UTF-8 | `runeAt`, `runeOffset`, `runeLen`, `validate`, `rune(x)`, `fromRune`, `Rune(char)`, `int(char/Rune)` |
| FFI | `{.importc, cdecl.}`, `{.header.}`, `{.link.}`, `var ptr T`, `pointer`, `nullPointer`, `toCString`/`fromCString`, `--cflags`/`--ldflags` |
| SQLite | opaque `sqlite3`/`sqlite3_stmt`, `openDb`, `prepare`, `bind*`, `step`, `column*`, `exec` |

`import core/mem` вносит все `*`-экспорты модуля; `from core/mem import a, b` —
только перечисленные. Конфликт имени с уже импортированным/объявленным —
`E-DUP-SYMBOL`; приватные имена не импортируются. Все примеры используют
`import`.

Не поддерживается (ошибка `E-UNSUPPORTED` с версией): `for` по
диапазонам/seq, `catch e:`-форма из спецификации, исключения/`throw`,
`union`/`enum`/`distinct`, `class`/`interface`,
`runes`, срезы строк, `addr`/`p[i]`, `nil`, `alloc[T]` для массивов,
constraints/`static`-параметры, UDP/IPv6/DNS/TLS, `{.packed.}`/`{.align.}`,
сравнение объектов и строк, `user`-профиль, VM.

## Аллокаторы

Выбор — по времени жизни: `cAllocator` для глобальных/межзадачных данных,
`arenaAllocator` для соединения/запроса, `stackAllocator` для LIFO,
`fixedAllocator` для ограниченного буфера. Неявного per-task аллокатора нет;
подробности — [MEMORY](MEMORY.md).

`cvn build`/`cvn run` по умолчанию — debug: `-O0 -g3`, глобальный
debug-аллокатор, leak report на exit и код 3. `--release` — `-O2`,
без debug tracking.

`Allocator` — значение 16 байт `{vtable, state}`; операции — функции.

```console
$ bin/cvn run examples/allocators.conv
allocators ok
```

```conv
let page = pageAllocator()
let buf = try allocBytes(page, 1024)      # align 8
defer: freeBytes(page, buf, 1024)

let fx = fixedAllocator(buf, 1024)
let p = try allocBytes(fx, 64)
fixedReset(fx)
fx.destroy()

let ar = arenaAllocator(cAllocator(), 256)
let a = try allocBytes(ar, 100)
arenaReset(ar)                              # все чанки освобождены
ar.destroy()

let st = stackAllocator(cAllocator(), 4096)
let mark = stackMark(st)
let s1 = try allocBytes(st, 32)
let s2 = try allocBytes(st, 32)
freeBytes(st, s2, 32)                       # только LIFO
freeBytes(st, s1, 32)
st.destroy()

let dbg = initDebug(cAllocator())
let d = try allocZeroedBytes(dbg, 16)
assert(debugCheck(dbg))
freeBytes(dbg, d, 16)
assert(debugReport(dbg) == 0)
dbg.destroy()
```

Свойства: `alloc*` возвращают `!ptr char` (`outOfMemory`, `badAlignment`,
`noAllocator`, `invalidArgument`); `align` — степень двойки; `page` выравнивает
на 64 КиБ; `fixed/arena/stack` не потокобезопасны; `arena/fixed` игнорируют
индивидуальный `free`; `stack` требует LIFO (нарушение — `allocator error`,
exit 3); `debug` ловит double free, неверный размер, redzone и утечки
(`debugReport`/`debugFailOnLeak`); `cAllocator()` — общий heap;
неявного per-task аллокатора нет.

`seq[T]` и `Slice[T]`/`Buffer` реализованы; `alloc[T]` для массивов,
`free(Slice)` и `dupe` пока нет. Для одиночных объектов работают
`create`/`free`.

## Объекты

```conv
type
  Point* = object
    x*, y*: int

proc shift(p: Point, dx: int): !Point =
  var q = p
  q.x = q.x + dx
  return q
```

`object` — значение; копии поверхностные (строки/`ptr` делят ресурс);
опущенные поля — zero, строковые — пустая строка с NUL-инвариантом;
`let`/value-параметры неизменяемы, `var`-параметры — мутабельные ссылки; поля
видны по `*`; циклы по значению запрещены, через `ptr T` — разрешены;
`sizeof/alignof/offsetof` вычисляются C-компилятором.

## Аллокация объектов

```conv
type
  Node* = object
    id*: int
    name*: string
    next*: ptr Node

let a = pageAllocator()
let p = try a.create(Node)                  # zero/empty
defer: a.free(p)
p.id = 1
p.name = try concat(cAllocator(), "root", "")
defer: p.name.destroy()                      # destroy полей — вручную

let q = try a.create(Node, Node(id: 2))     # копия значения
p.next = q
assert(p.next.id == 2)
let v = p[]                                 # копия значения из указателя
```

`create` выделяет `sizeof(T)` с `_Alignof(T)` и заполняет `cvn_new_T()`
(строки — `cvn_str_empty`) либо копирует `value`; `free` только освобождает
память, не вызывая `destroy` полей. `p.x`/`p.x = v` авто-разыменовывают `ptr T`;
`p[]` читает/пишет значение цели; `let p` не мешает менять поля через указатель,
но запрещает `p = q`. `p[i]`, `nil`, `addr`, массивы объектов в куче — позже.

## Отладка утечек

`create` в debug-аллокаторе запоминает тип и место:

```console
$ bin/cvn run examples/leak_debug.conv
leak-debug ok
[debug allocator] leaked 1 block(s), 16 byte(s)
  #1 Node (16 byte(s)) at .../examples/leak_debug.conv:14 ptr=000001...
  by type:
    Node x1, 16 byte(s)
```

- `debugReport(a)` печатает детали и сводку по типам, возвращает число блоков.
- `debugCheck(a)` проверяет заголовки и tail-redzone.
- `debugFailOnLeak(a)` печатает отчёт и завершает процесс с кодом 3.
- Без `.destroy()`/освобождения блоков отчёт печатается автоматически на
  выходе (atexit). `CVN_DEBUG_FAIL_ON_LEAK=1` в окружении делает это exit 3 —
  удобно для CI.
- Double free, неверный размер и повреждение redzone сообщают тип и исходное
  `file:line` из места `create`.
- Байтовые `allocBytes` попадают в отчёт как `bytes` с местом `?`.

Ограничения: это не stack trace и не heap-профилировщик; строки/`concat`
не тегируются, пока не появится единый учёт `string`.

## Дженерики

```conv
type
  Box*[T] = object
    value*: T
  Pair*[T] = object
    first*: T
    second*: T

proc identity[T](x: T): T =
  return x

proc swap[T](p: Pair[T]): Pair[T] =
  return Pair[T](first: p.second, second: p.first)

let b = Box[int](value: 7)        # явная конкретизация
let p = Pair(first: 1, second: 2) # вывод T=int из полей
let q = swap(p)                   # вывод T из аргумента
assert(identity(5) == 5)
assert(Pair[int](first: 1, second: 2).first == 1)
```

Мономорфизация: каждое сочетание типов даёт отдельные C-структуру/функцию
(имена с `_g_`); кэш переиспользует инстанцирования, глубина ограничена 64
(`E-MONO-DEPTH`). Работают `Box[Pair[int]]`, `ptr Node[T]`, `!Box[T]`,
`a.create(Node[int])`, generic-процедуры в UFCS и `var`-параметрах.

Ограничения: нет constraints/concepts (`[T: Numeric]`), `static`-параметров,
частичного вывода, generic-процедуры как значения; `from m import *` не нужен —
есть `import m`.

## Fibers, воркеры и event loop

```conv
import core/concurrency
import core/io

proc work(x: int): !int =
  sleep(20)
  return x * 2

proc main(): !void =
  let a = spawn work(1)
  let b = spawn work(2)
  let ra = try await a
  let rb = try await b
  assert(ra == 2)
  assert(rb == 4)
  try println("fibers ok")
```

`spawn f(args)` создаёт задачу `Task[U]` для `f: !U`; аргументы копируются в
env задачи. Готовые задачи берут воркеры из общей очереди (автоматическое
распределение по потокам); `await` паркует текущую фибру и возобновляет её при
завершении задачи. `sleep(ms)` паркует фибру через таймер event loop; event loop
также умеет будить задачи по готовности fd (`cvn_task_wait_fd`, внутренний API
для будущих сокетов). `--workers=N` задаёт число потоков (0 = auto),
`--stack-size=KB` — стек фибры (по умолчанию 256). `--workers=1` — один поток.

Ограничения MVP: только прямой вызов процедуры и только её аргументы (нет
замыканий/захвата локальных), задачи с `var`-параметрами запрещены, нет
preemption, `thread`-исполнителя, каналов/мьютексов/отмены и per-task арен;
`string`/объекты в аргументах копируются поверхностно; записи задач живут до
завершения программы. Программы без `spawn`/`await` не запускают потоки.
Сетевые сокеты — следующий милстоун поверх event loop.

## Option, концепты и for

`core/iter` определяет:

```conv
type
  Iterator*[T] = concept it
    it.next(): Option[T]
```

Итератор:

```conv
type Counter = object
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

- `Option[T]` — `has`/`value`; `some`, `none`, `isSome`.
- `for` проверяет `Iterator`, вызывает `next`, проверяет `has`, читает
  `value`.
- `break`/`continue`, вложенные `for`.
- Итератор копируется; `next(var T)` мутирует копию.
- Концепты базовые: zero-arg методы, без generic-ограничений и композиции.

### `for` по коллекциям

```conv
for x in xs:                  # seq[int] -> int
  sum = sum + x

for x in xs.subSlice(1, 2):   # Slice[int] -> int
  sum = sum + x

for b in "abc":               # string -> byte
  bytes = bytes + int(b)

for b in buf:                 # Buffer -> byte
  count = count + 1
```

- `seq[T]`/`Slice[T]` дают `T`; `string`/`Buffer` — байты UTF-8.
- Длина фиксируется на входе в цикл; не делайте `add`/`reserve` внутри.
- `break`/`continue`, вложенные циклы.
- Для коллекций `core/iter` не нужен; кастомный iterator — нужен.
- `Channel` не итерируется (бесконечный поток); `Option` — не коллекция.

## Router

```conv
type
  Handler* = proc(req: Request, res: var Response): !void

proc hello(req: Request, res: var Response): !void =
  res.status = 200
  res.body = "hello\n".bytes()

var router = try newRouter(a)
try router.addRoute("GET", "/hello", hello)
try router.addRoute("GET", "/users/:id", user)

let status = try router.handle(req, res, params)  # 0/404/405
```

- `core/router`, `Handler` — C function pointer.
- Exact, `:param`, `*`; query отрезается; percent-decode нет.
- `Request.params`/`param(req,"id")`; params — borrowed slices.
- 405 если path есть, method нет; HEAD fallback на GET; `*` method.
- Routes — порядок регистрации; первый match.
- Function values только top-level non-generic `!void`; closures нет.

## JSON

```conv
type
  User* = object {.derive: json.}
    name*: string
    age*: int
    tags*: seq[string]

let text = try toJson(user, a)
defer: text.destroy()
var copy = try fromJson[User](text, a)
defer: copy.destroy()
```

- `{.derive: json.}` — встроенный provider.
- `int`, `bool`, `string`, `Option[T]`, `Seq[T]`, nested derived objects.
- Unknown fields skip; missing → zero/default; duplicate → last.
- `\u0000` отклоняется; float/map/pointer не поддержаны.
- `.destroy()` освобождает вложенные string/seq.
- Cgen metadata (`cvn_json_type`), C-кодек `cvnrt_json.c`.

## Унифицированный destroy

```conv
var u = User(name: try concat(a, "Ann", ""), tags: tags)
u.destroy()
```

- `string`, `Buffer`, `Seq[T]`, `Option[T]`, object.
- `Seq`/`Option`/object обходятся рекурсивно; `Seq[ptr T]` владеет
  pointee-элементами при `T` — object.
- `{.destructor.}` для custom cleanup (`HttpConn`, `Router`, `Db`,
  `Statement`, `Channel`).
- `Slice`/`ptr` невладеющие; `.destroy()` для них запрещён; `ptr` освобождается
  через `a.free(p)`.
- Публичная модель: `.destroy()` для владеющих значений, `a.free(p)` для
  выделения.
- Ownership статически не проверяется.

## SQLite

```conv
import core/sqlite
let a = cAllocator()
var db = try openDb(a, "app.db")
defer: db.destroy()
try exec(db, "CREATE TABLE t(x)")
var s = try prepare(db, "INSERT INTO t VALUES(?)")
defer: s.destroy()
try s.bindInt(1, 1)
discard try s.step()
```

- `{.link: "sqlite3".}`, header `<sqlite3.h>`.
- `--cflags`/`--ldflags` для include/lib.
- `bindText` копирует строку в `Statement`.
- `exec` — один statement; callbacks не поддержаны.
- `columnText` копирует в allocator.

## HTTP/1.1

`core/http` — parser/writer поверх `core/net`:

```conv
var conn = try newHttpConn(a, c, defaultHttpConfig())
defer: conn.destroy()

let req = try readRequest(conn)
if req.status != 0:
  return
let res = Response(status: 200, body: "hello\n".bytes(),
                   contentType: "text/plain".bytes())
try writeResponse(conn, req, res)
```

- `HttpConn`: 16 KiB buffer, `Seq[Header]`, body/wire buffers.
- Headers/body — `Slice[byte]`; zero-copy.
- Keep-alive, pipelining, `Content-Length`, chunked request body,
  `100-continue`; HEAD/204/304 без тела.
- Chunked ответы/стриминг не поддержаны: response body всегда с CL.
  Chunked request body должен помещаться в connection buffer (16 KiB).
- Лимиты: 16 KiB head, 8 MiB body, 100 headers.
- Ошибки: 400/413/417/431/501/505.
- `write2`, `TCP_NODELAY`, `listenBacklog`, HTTP `Date`.
- Таймаутов чтения/slowloris нет — reverse proxy обязателен.

## Seq

`seq[T]` — динамический массив; `seq[int]` и `Seq[int]` эквивалентны.

```conv
type Node = object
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

- `newSeq(a,n)` создаёт `n` zero-инициализированных элементов.
- `reserve`/`add` растут геометрически; `len`/`cap` — поля.
- `get`/`set` проверяют границы через `assert`.
- `.destroy()` освобождает backing; копия `Seq` делит данные, владелец один.
- `Seq[ptr T]` владеет pointee-элементами при `T` — object: `.destroy()`
  разрушает элементы, затем backing.
- Для заимствованных указателей используйте `Slice[ptr T]` или поле `ptr`.
- `s[i]` пока нет; `for x in xs` работает по seq; изменение — `get`/`set`.
- Срезы seq через `Slice[T]`:

```conv
let all = xs.asSlice()
let mid = xs.subSlice(1, 2)
assert(mid.len == 2)
let p = mid.at(0)
```

  `asSlice`/`subSlice` — zero-copy read-only view. `Slice` не владеет
  backing; `add`/`reserve`/`.destroy()` инвалидируют срез. Для объявления
  `Slice[T]` нужен `import core/slice`. Изменение элемента — через
  `Seq.set`, пока backing не переаллоцирован.

## Slice и Buffer

`Slice[T]` — невладеющий срез (`data: ptr T`, `len`), 16 байт:

```conv
let s = "hello".bytes()      # Slice[byte], zero-copy
assert(s.len == 5)
assert(s.at(1) == 'e')
let t = s.sub(1, 3)
assert(t.at(0) == 'e')
```

`byte` — алиас `char`/`uint8_t`; `Slice[byte]` — основной бинарный тип.
`sub`/`at` проверяют границы через `assert`; срез не продлевает жизнь
backing storage.

`Buffer` — владеющий байтовый буфер:

```conv
let buf = try newBuffer(cAllocator(), 4096)
defer: buf.destroy()
let all = buf.slice()
let part = buf.view(100)
```

`Buffer` освобождает память в `.destroy()`; копирование владеющего буфера
запрещено соглашением (иначе double free). Для чтения из сокета используется
`readInto(s, buf.slice())`, затем `buf.view(n)`.

## Сокеты

TCP IPv4 поверх `fiber`: все ожидания (`accept`, `connect`, `read`, `write`)
паркуют текущую фибру; event loop пробуждает её по готовности fd. Сервер
принимает соединения в цикле и делает `spawn` на каждое — клиенты
обрабатываются параллельно на пуле воркеров.

```conv
# сервер
proc handle(c: Socket): !void {.propagate.} =
  defer: c.close()
  let buf = newBuffer(cAllocator(), 4096)
  defer: buf.destroy()
  while true:
    let n = readInto(c, buf.slice()) catch:
      error.Closed => break
      error.WouldBlock => continue
    write(c, buf.view(n))

let l = try listen("0.0.0.0", 7700)
while true:
  let c = try l.accept()
  discard spawn handle(c)

# клиент
let buf = try newBuffer(cAllocator(), 4096)
defer: buf.destroy()
let s = try connect("127.0.0.1", 7700)
defer: s.close()
try write(s, "hello".bytes())
let n = try readInto(s, buf.slice())
```

API: `listen(host, port)`, `accept`, `connect`, `readInto(s, Slice[byte])`,
`write(s, Slice[byte])`, `close`, `shutdownWrite`, `localPort`. Payload —
только `Slice[byte]`; строки/`ptr char` из бинарного API удалены. Хост — строка.
`"hello".bytes()` — zero-copy view; `Buffer` — владеющий буфер для чтения.
EOF/закрытие — `error.Closed`. Одна незавершённая операция на сокет;
`close` во время ожидания не поддержан. В `if`/`while` нельзя `defer`
(`E-DEFER-CONTROL`); в сервере defer — на уровне `handle`.

## Producer–consumer на fibers

`Channel` — ограниченный канал строк. `send` при заполнении и `recv` при
опустошении уступают планировщику; это работает и с одним воркером.

```conv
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

- `send` передаёт владение строкой; `recv` возвращает владение; потребитель
  обязан `destroy`.
- `closeChannel` запрещает новые `send`, но позволяет дочитать очередь;
  после опустошения `recv` даёт `error.Closed`.
- `.destroy()` — только после завершения всех задач; пример делает это в
  `defer` после `await`.
- MVP: строковый payload и фиксированная ёмкость; generic `Channel[T]`,
  unbounded, `select`/fan-in — позже. Ожидание — cooperative yield, не
  wait queue.

## Ошибки: `try:`, `{.propagate.}`, `catch:`, `errdefer`

Три уровня разворачивания `!T`:

```conv
# один вызов
let x = try call()

# регион-выражение: все !T внутри разворачиваются
let cfg = try:
  let raw = readFile(a, path)
  parseConfig(a, raw)

# вся функция
proc main(): !void {.propagate.} =
  let l = listen("0.0.0.0", 7700)
  while true:
    let c = l.accept()
    discard spawn handle(c)
```

В propagating-контексте (`try:`/`{.propagate.}`) auto-try применяется к
выражению `!T` в позиции значения: инициализатор, RHS, аргумент, условие,
результат блока. Исключения: операнд явного `try`/`catch`, `return`
(сохраняет `!T`) и цель `spawn`.

Частичный `catch:`:

```conv
let n = readInto(c, buf.slice()) catch:
  error.Closed => break
  error.WouldBlock => continue
  else => propagate
```

- В `!T`-функции непокрытые коды уходят наверх; `else` необязателен.
- В `void`-функции `else` обязателен и должен быть `panic(...)`/дивергентным.
- `else => propagate` допустим только в `!T`-функции.
- Ошибка не глотается: либо явная ветка, либо propagate/panic.

`errdefer:` выполняется только при ошибочном выходе, LIFO вместе с `defer`.
`error.*` — compile-time коды: `Closed`, `WouldBlock`, `Io`, `Eof`,
`Invalid`, `OutOfMemory`, `NoAllocator`, `BadAlignment`, `Bounds`,
`Cancelled`, `Task`; принимаются и спецификационные написания
`closed`, `wouldBlock`, `io`, `eof`, `invalidArgument`, `outOfMemory`,
`noAllocator`, `badAlignment`, `bounds`, `cancelled`, `task`.
`panic(msg)` завершает процесс с кодом 2.

Сокеты: EOF/закрытие соединения — `error.Closed` (не `0`/пустая строка).
`defer`/`errdefer` остаются function-level; block-scope cleanup — позже.

## UTF-8

`len` — байты, `s[i]` — байт, NUL в конце; `validate` — строгая проверка;
`runeLen` считает невалидный байт за один; `runeAt`/`runeOffset` на невалидном
байте — `error.invalidArgument`, вне диапазона — `error.bounds`;
`runeOffset(s, runeLen(s)) == s.len`.

## Устройство

```
src/cvn.nim             CLI
src/cvnc/lexer.nim      UTF-8 исходника, INDENT/DEDENT, литералы
src/cvnc/parser.nim     рекурсивный спуск по подмножеству
src/cvnc/sema.nim       типы/поля/видимость, Rune, конструкторы, мутабельность
src/cvnc/lower.nim      AST -> HIR (try, defer, объекты, пути, by-ref)
src/cvnc/cgen.nim       HIR -> C11 (структуры, zero/new, путёвая запись)
src/cvnc/usage.nim      отсечение процедур/типов/строк по reachable HIR
src/cvnc/cacheclean.nim очистка кэша (возраст/размер/active markers)
src/cvnc/driver.nim     пайплайн, поиск cc, временный каталог, кэш
stdlib/core/*.conv      importc-объявления поверх cvnrt
runtime/cvnrt.h         ABI: allocator/string/error/result
runtime/cvnrt_core.c    ошибки, init/report, assert/panic
runtime/cvnrt_string.c  строки
runtime/cvnrt_utf8.c    UTF-8/Rune
runtime/cvnrt_io.c      println
runtime/cvnrt_http.c    HTTP Date
runtime/cvnrt_alloc_base.c  null/c/page, byte-API, память
runtime/cvnrt_fixed.c   fixedAllocator
runtime/cvnrt_arena.c   arenaAllocator
runtime/cvnrt_stack.c   stackAllocator
runtime/cvnrt_debug.c   debugAllocator
runtime/cvnrt_fiber.c   задачи/executor
runtime/cvnrt_net.c     сокеты
runtime/cvnrt_channel.c Channel
runtime/cvnrt_seq.c     seq alloc/free
runtime/cvnrt_json.c    JSON
```

### Отличия MVP от полной спецификации

- Stdlib — не реализация на Convulsions, а `importc`-объявления над `cvnrt`.
- C-бэкенд выпускает плоский набор единиц по модулям и отдельные модульные
  заголовки; объекты кэшируются, runtime выбирается по символам. Фронтенд
  (parse/sema/lower/cgen) не инкрементален; общий `cvn_types.h` при смене типа
  перекомпилирует все generated-единицы, смена сигнатуры — только вызывающих.
- HIR без оптимизаций; `defer`-очистки дублируются на каждом выходе.
- `destroy` и `assert` встроены в компилятор.
- Нет классов/методов: аллокаторы и `destroy` — функции/встроенные операции.
- `seq[T]`: нет `s[i]`; `Seq[ptr T]` владеет pointee-элементами при `T` — object;
  shallow-копия разделяет backing; `get`/`set` — assert.
- Отладка утечек даёт тип/`file:line` и автоотчёт, но не stack trace,
  не символизацию и не heap-профилирование; строки/`concat` не тегируются.
- Дженерики: мономорфизация без constraints/`static`/частичного вывода;
  generic-процедура не является значением; перегрузки по типам нет.
- Fibers: нет замыканий/захвата, preemption, `thread`-исполнителя, отмены и
  per-task арен; задачa не мигрирует между воркерами; записи задач
  освобождаются только на shutdown.
- Channel: только строковый payload и фиксированная ёмкость; нет generic
  `Channel[T]`, unbounded, `select`/fan-in, отмены; ожидание — cooperative
  yield (busy-переключения), а не wait queue; `.destroy()` только после
  завершения всех задач.
- Slice/Buffer: `Slice[T]` невладеющий и без lifetime-проверок; `byte` — алиас
  `char`; `Buffer` только байтовый и передаётся по значению (копия = два
  владельца); нет `Slice[T]`-cap, range-синтаксиса, `s[i]`, growable buffer;
  `sub`/`at` — assert, не `!T`.
- Seq: `seq[T]` — shallow-копия backing; нет индексации `s[i]`, COW/move;
  `Seq[ptr T]` владеет pointee-элементами при `T` — object; `get`/`set` — assert.
  Срезы seq (`asSlice`/`subSlice`) read-only и инвалидируются при
  `add`/`reserve`/`.destroy()`; mutable `Slice`/range-синтаксиса нет.
- Сокеты: только TCP IPv4 (numeric/`localhost`), без DNS/IPv6/UDP/TLS; одна
  незавершённая операция на сокет; `close` во время ожидания не поддержан;
  EOF — `error.Closed`. `defer`/`errdefer` внутри `if`/`while` запрещены
  (`E-DEFER-CONTROL`); block-scope cleanup внутри `try:` не реализован.
- Ошибки: спецификационная форма `catch e:` не реализована (MVP — `catch:` с
  `error.<Code>`); нет guards/`_`/payload; `WouldBlock` не выходит из сокетов;
  auto-try не разворачивает `return`/`spawn`/`try`/`catch`.
- Концепты: zero-arg методы, без generic-ограничений/композиции; `for`
  по коллекциям встроен (`seq[T]`, `Slice[T]`, `string`, `Buffer`),
  кастомный — только через `Iterator` и `next(): Option[T]`; нет for по
  диапазонам.
- HTTP/1.1: нет TLS/HTTP2/WebSocket, chunked/streaming responses,
  middleware/route groups, таймаутов чтения (slowloris) и graceful shutdown.
- Function values: только top-level non-generic `!void`-процедуры; нет
  closures, bound methods, generic handler values.
- JSON: только встроенный `derive json`, non-generic objects; нет custom
  names, map/enum/float, JSON tree/streaming.
- `runes`, срезы, `union`/`enum`, `addr`/`p[i]`, `nil`, `{.packed.}`,
  сравнение объектов и строк, debug-аллокатор по умолчанию не реализованы.

## Тесты

```console
$ nimble test
```

- unit: лексер, парсер, sema/lower/cgen;
- C-юниты: `tests/rt/test_utf.c` (декодер), `tests/rt/test_alloc.c`
  (c/page/fixed/arena/stack/debug, выравнивание, redzone, отчёты);
- e2e: hello, defer-LIFO, UTF-8, объекты, аллокация объектов
  (`examples/objects_alloc.conv`), отладка утечек
  (`examples/leak_debug.conv`, `obj_leak_auto.conv`), `examples/allocators.conv`,
  import-all (`import m`), дженерики (`examples/generics.conv`,
  `generics_*.conv`), fibers (`examples/fibers.conv`, `fiber_*.conv`),
  producer/consumer (`examples/producer_consumer.conv`,
  `producer_consumer.conv` с `--workers=1` и обычным пулом),
  control flow (`flow_*.conv`), сокеты (`sockets_*.conv`,
  `examples/echo_server.conv`, `examples/echo_client.conv`),
  ошибки (`err_*.conv`, `examples/error_levels.conv`), `--emit-c`
  (детерминизм, все generated-файлы), Slice/Buffer (`slice_basic.conv`,
  `slice_bounds.conv`, `slice_buffer_bounds.conv`, `--workers=1` для
  producer/consumer),
  seq (`seq_basic.conv`, `seq_initial.conv`, `seq_grow.conv`,
  `seq_bounds.conv`, `seq_negative.conv`, `seq_slice.conv`,
  `seq_slice_empty.conv`, `seq_slice_bounds.conv`,
  `seq_slice_start_negative.conv`, `seq_ptr_destroy.conv`,
  `examples/seq.conv`, `examples/seq_slice.conv`),
  Option/concepts/for (`option_basic.conv`, `iterator_break_continue.conv`,
  `iterator_nested.conv`, негативы `iterator_missing_concept`,
  `iterator_missing_next`, `iterator_bad_ret`, `iterator_bad_params`,
  `iterator_defer`, `examples/iterator_for.conv`,
  `examples/iterator_break.conv`),
  for по коллекциям (`for_seq.conv`, `for_slice.conv`, `for_string.conv`,
  `for_buffer.conv`, `for_seq_control.conv`, `for_empty.conv`,
  `for_option.conv` — негатив, `examples/for_collections.conv`),
  HTTP (`http_parser.conv`, `http_e2e.conv`, `examples/http_server.conv`),
  router (`router_basic.conv`, `router_e2e.conv`),
  JSON (`json_basic.conv`, `json_nested.conv`, `json_option.conv`,
  `json_errors.conv`, негативы `json_bad_field`, `json_nested_missing`,
  `json_from_undrived`, `json_generic_derive`, `examples/json.conv`),
  FFI (`ffi_cstring.conv`, `ffi_outparam.conv`, `ffi_fail.conv`),
  debug/release (`debug_mode_clean.conv`, `debug_mode_nested.conv`,
  `debug_mode_leak.conv`), unified destroy (`destroy_unified.conv`,
  негатив `bad_deinit.conv`), выборочный runtime (hello/fibers/json/channel),
  инкрементальный кэш (повторная сборка — cache hit, `--no-cache`),
  очистка кэша (`cvn clean --dry-run/--older-than/--max-size/--force`),
  single-file `--emit-c-single`, per-module заголовки,
  progress (`--quiet`/`--verbose`/конфликт флагов/стадия ошибки);
- C-fiber: барьер автораспределения, вложенный await, таймеры, fd-readiness.
- C-net: listen/accept/connect/read/write, EOF, invalid host/port/kind.
- C-channel: bounded ring, backpressure на одном воркере, close/Closed,
  invalid capacity.
- C-seq: alloc/realloc/free, zero-init, сохранение данных, invalid bytes.
- негативы: ошибки компилятора, OOM fixed, bad align, null allocator,
  stack LIFO, double free, неверный размер, redzone, утечка.
