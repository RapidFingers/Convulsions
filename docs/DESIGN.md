# Convulsions — дизайн языка

Статус: **v0.29.0, kernel MVP**. Реализация — компилятор на Nim, бэкенд
`native`: HIR → C11 → gcc. Спецификация ниже описывает то, что действительно
поддерживается в этой версии; подробности и тесты — в [MVP](MVP.md).

## 1. Цели и границы

- Статическая типизация, значения и явное владение памятью; GC нет.
- `kernel`-профиль: ошибки — значения `!T`, без исключений и раскрутки стека.
- Плоский набор C11-единиц (по одной на модуль) с отдельными модульными
  заголовками; инкрементальный кэш объектов, линковка с `cvnrt`.
- Исполнение — `fiber` с пулом воркеров и event loop.
- Бинарные данные — `Slice[byte]`/`Buffer`, без `string` и `ptr char` в API.
- `user`-профиль, VM, `thread`-исполнитель и GC в этой версии не реализованы.

## 2. Лексика и синтаксис

- Исходник — UTF-8; отступы пробелами, табы запрещены; точка с запятой
  запрещена; комментарии `#`.
- Блоки задаются отступом; `if`/`while`/`proc`/`type` — двоеточием.
- Ключевые слова: `proc`, `type`, `let`, `var`, `return`, `discard`, `defer`,
  `errdefer`, `try`, `catch`, `spawn`, `await`, `if`, `elif`, `else`, `while`,
  `break`, `continue`, `import`, `from`, `object`, `ptr`, `true`, `false`,
  `not`, `and`, `or`.
- Импорты — до объявлений; `import m` вносит все `*`-экспорты, `from m import a,b` — выборочно.
- Прагмы: `{.profile: kernel.}`, `{.header. "...".}`, `{.importc.}`,
  `{.cdecl.}`, `{.propagate.}`.

```conv
{.profile: kernel.}
import core/io

proc add(a: int, b: int): int =
  return a + b

proc main(): !void =
  let x = add(2, 3)
  assert(x == 5)
  try println("ok")
```

## 3. Типы

| Тип | Представление / смысл |
|---|---|
| `int` | `int64_t` |
| `bool` | `bool` |
| `char`, `byte` | `uint8_t`; `byte` — алиас `char` |
| `string` | `cvn_string` (40 байт), UTF-8, NUL в конце |
| `Rune` | `uint32_t`; скаляр Unicode |
| `pointer` | `void *` |
| `ptr T` | `T *`; `p[]`, `p.x` |
| `T` (`object`) | значение; копия поверхностная |
| `proc` | функция/импорт |
| `!T` | результат: `T` или `cvn_error` |
| `Task[T]` | задача `fiber` |
| `Slice[T]` | `{ data: ptr T, len: int }`, невладеющий |
| `seq[T]` | динамический массив; `data`/`len`/`cap`, владеющий backing |
| `Buffer` | владеющий байтовый буфер |
| `Channel` | ограниченный канал строк |
| `Option[T]` | `{ has: bool, value: T }`; value-объект |
| `concept` | compile-time набор требований к методам |
| `ErrorCode` | compile-time коды ошибок |

- Объекты: поля, `T(f: v)` (именованные поля), `a.create(T)`, `a.free(p)`,
  `p[]`.
- Дженерики: `Box[T]`, `proc f[T](x: T): T`; инстанцирование
  мономорфизируется, глубина — 64.
- Приведения — только явные для скаляров (`int(x)`, `Rune(c)`, `char`).
- `nil`/`null`-литерала нет; нулевой `ptr` получается из zero-инициализации.

### Концепты и `for`

```conv
type
  Iterator*[T] = concept it
    it.next(): Option[T]
```

- Концепт — compile-time набор требований; runtime-представления нет.
- Базовый matcher: zero-arg методы, self value/`var`, return `Option[T]` или
  именованный тип; параметры методов/композиция не поддержаны.
- `for x in it:` требует видимый концепт `Iterator` и метод
  `next(): Option[U]`, либо коллекцию: `seq[T]`, `Slice[T]`, `string`,
  `Buffer`. Для коллекций `for` разворачивается в индексный цикл без
  `Iterator`.
- `seq[T]`/`Slice[T]` дают `T`; `string`/`Buffer` — байты UTF-8.
- Длина коллекции фиксируется на входе в цикл.
- `break`/`continue` и вложенные `for` поддержаны.
- Итератор в `for` копируется; `next(var T)` мутирует копию. Исходная
  переменная не обязана быть продвинутой после цикла.
- `Option[T]`: `has`/`value`; `some`, `none`, `isSome`.
- Generic-ограничения (`proc f[I: Iterator[T]]`) — следующий этап.

## 4. Память

Владение не отслеживается компилятором. Аллокатор — значение 16 байт
(`vtable + state`):

- `nullAllocator`, `cAllocator`, `pageAllocator`, `fixedAllocator`,
  `arenaAllocator`, `stackAllocator`;
- `initDebug(backing)` — redzone, теги типа/места, отчёт об утечках;
- `allocBytes`, `allocAligned`, `reallocBytes`, `freeBytes`, `memCopy`,
  `memFill`, `memByte`.

Правила:

- `defer` — LIFO при выходе из функции; `errdefer` — только при ошибке.
- `defer`/`errdefer` внутри `if`/`while` запрещены; внутри `try:` — function-level.
- Строка владеет памятью, `destroy()` освобождает; копия строки поверхностная.
- `Slice[T]` не владеет; `Buffer` владеет и освобождается `.destroy()`.
- `create` только выделяет объект; `free` не вызывает `destroy` полей.
- Debug-аллокатор не потокобезопасен.
- Аллокатор выбирается по времени жизни: `cAllocator` — глобальные/
  межзадачные данные; `arenaAllocator` — соединение/запрос; `stack` —
  LIFO; `fixed` — ограниченный буфер.
- Неявного per-task аллокатора нет; `taskAllocator` удалён в 0.22.

### Unified destroy

- `x.destroy()` — единая точка освобождения владеющих значений.
- `string`, `Buffer`, `Seq[T]`, `Option[T]`, object.
- Cgen генерирует `cvn_destroy_<type>` для не-opaque objects без
  пользовательского destructor-а.
- `{.destructor.}` на `var T`-процедуре регистрирует custom destructor
  (`HttpConn`, `Router`, `Buffer`, `Channel`, `Db`, `Statement`).
- `Seq`/`Option` обходятся рекурсивно; `Seq[ptr T]` владеет pointee-элементами,
  если `T` — object; объект обнуляется.
- `Slice`/`ptr` — невладеющие; `.destroy()` для них запрещён.
- Публичная модель: `.destroy()` для владеющих значений, `a.free(p)` для
  освобождения выделения.
- Ownership статически не проверяется.

### Debug/release

- `cvn build`/`cvn run` по умолчанию — **debug**:
  - `-O0 -g3 -fno-omit-frame-pointer`;
  - `-DCVN_DEBUG_ALLOC=1`;
  - `cAllocator()` возвращает глобальный debug-аллокатор;
  - redzone/double-free/leak tracking;
  - leak report на exit и код возврата 3.
- `--release`:
  - `-O2 -DNDEBUG`;
  - без глобального debug-аллокатора и leak tracking.
- `--debug` — явно debug.
- `initDebug(cAllocator())` в debug-режиме разворачивает глобальный
  wrapper в raw `cAllocator`, чтобы не было двойного учёта.
- Debug-аллокатор потокобезопасен (lock вокруг live/freed списков).
- `CVN_DEBUG_FAIL_ON_LEAK=1` дополнительно включает fail для явных
  `initDebug`-обёрток.

```conv
let a = cAllocator()
let p = try a.create(Point)
defer: a.free(p)

let buf = try newBuffer(a, 4096)
defer: buf.destroy()
```

## 5. Ошибки

`!T` — значение; ошибка не покидает программу сама.

- `try expr` разворачивает один `!T`.
- `try:` — блок-выражение: все `!T` внутри разворачиваются; требует `!T`-функцию.
- `{.propagate.}` — всё тело функции как `try:`.
- `catch:` — обработка выбранных кодов:
  ```conv
  let n = readInto(c, buf.slice()) catch:
    error.Closed => break
    error.WouldBlock => continue
    else => propagate
  ```
- В `!T`-функции непокрытые коды уходят наверх; в `void`-функции обязателен
  `else => panic(...)`.
- `panic("...")` завершает процесс с кодом 2.
- `errdefer` выполняется при ошибочном выходе, LIFO вместе с `defer`.
- Auto-try в `try:`/`.propagate` не разворачивает операнды `try`/`catch`,
  значение `return` и цель `spawn`.

Коды: `OutOfMemory`, `NoAllocator`, `Invalid`, `BadAlignment`, `Bounds`, `Io`,
`Eof`, `Cancelled`, `Task`, `Closed`, `WouldBlock` (`error.Closed` или
`error.closed`).

## 6. Память: строки и срезы

- `string` — UTF-8, NUL-инвариант, длина в байтах; `runes`, `runeAt`,
  `runeLen`, `validate`, `fromRune`.
- `"text".bytes()` — невладеющий `Slice[byte]` без копирования.
- `Slice[T].sub(start,count)`, `.at(i)` проверяют границы через `assert`.
- `Buffer`: `newBuffer(a, capacity)`, `.slice()`, `.view(n)`, `.destroy()`.
- `Slice` не продлевает жизнь backing storage; `Buffer` нельзя копировать
  как владельца.
- `seq[T]`: `newSeq(a,n)`, `reserve`, `add`, `get`, `set`, `.destroy()`;
  `len`/`cap` — поля. `asSlice()`/`subSlice(start,count)` возвращают
  read-only `Slice[T]` без копирования. Copy разделяет backing, владелец
  один; `add`/`reserve`/`.destroy()` инвалидируют срезы; индексации `s[i]`
  нет. `seq[ptr T]` хранит указатели; если `T` — object, seq владеет
  элементами и `.destroy()` разрушает их вместе с backing.

## 7. Конкурентность

- `spawn f(args)` создаёт `Task[T]`; `await` ждёт результат; `sleep(ms)`.
- Пул воркеров, event loop; задача привязана к воркеру, миграции нет.
- Аргументы/результат задачи копируются поверхностно; захвата замыканий нет.
- `Channel` — bounded, строковый: `newChannel(a, cap)`, `send`, `recv`,
  `closeChannel`, `.destroy()`. При заполнении/опустошении фибра уступает
  планировщику; EOF/закрытие — `error.Closed`.
- Сокеты — TCP IPv4, nonblocking, `readInto(Slice[byte])`,
  `write(Slice[byte])`, `close`, `shutdownWrite`, `localPort`.
  Одна незавершённая операция на сокет; `close` во время ожидания не поддержан.
- Нет DNS/IPv6/UDP/TLS, отмены, `select`, fan-in, миграции задач.

## 8. Модули и FFI

- Модуль — файл с `{.profile: kernel.}`; циклические импорты запрещены.
- `import core/io` — все экспорты; `from core/mem import Allocator` — выборочно.
- `*` — экспорт; конфликт имён — `E-DUP-SYMBOL`.
- `{.importc: "name", header: "<h.h>", cdecl.}` — C-функция/тип.
- `var ptr T` — C out-параметр `T**`; `var pointer` — `void**`.
- `nullPointer`, `isNull`, `toCString`/`fromCString`.
- `{.link: "sqlite3".}` и `--ldflags` для линковки.
- `core/sqlite` — opaque `sqlite3`/`sqlite3_stmt`, `Db`/`Statement`,
  prepare/bind/step/column; `exec` одним statement.
- C-callback-и, variadic и C-структуры не поддержаны.
- Внешние типы непрозрачны; поля недоступны.
- `core/net`, `core/slice`, `core/seq`, `core/mem`, `core/string`,
  `core/concurrency`, `core/option`, `core/iter`, `core/http`,
  `core/router`, `core/json`, `core/io` — стандартные модули.

## HTTP/1.1

`core/http` — buffered parser/writer поверх `core/net`, без TLS/HTTP2.

- `Request`/`Response`: заголовки и тело — `Slice[byte]`, без копирования.
- `HttpConn`: 16 KiB connection buffer, `Seq[Header]`, body/wire buffers.
- Keep-alive, pipelining, `Content-Length`, chunked request body,
  `100-continue`.
- Лимиты: 16 KiB head, 8 MiB body, 100 headers; ошибки 400/413/417/431/
  501/505.
- `write2`, `TCP_NODELAY`, `listenBacklog`, HTTP `Date`.
- Reference server: `core/router`, fiber на соединение.
- Таймауты чтения/slowloris пока не реализованы; сервер за reverse proxy.

### Procedure values и роутинг

- `type Handler = proc(req: Request, res: var Response): !void`.
- Top-level non-generic `!void`-процедуры — значения (C function pointers).
- Type aliases (`type Handler = proc(...)`) поддерживаются для non-generic.
- Indirect call с `var`-параметрами; closures/захват — нет.
- `core/router`:
  - `Router.addRoute(method, path, handler)`;
  - exact, `:param`, `*`;
  - `Router.handle(req,res,params)` → `0/404/405`;
  - `Request.params` и `param(req,name)`.
- Routes — registration order; HEAD fallback на GET; `*` method.
- Handler получает borrowed `Request`/`Response`; ошибки — `!void`.

### Derive JSON

```conv
type
  User* = object {.derive: json.}
    name*: string
    age*: int
```

- `{.derive: json.}` — встроенный provider, не произвольная macro-система.
- Только non-generic objects; поля — `int`/`bool`/`string`, `Option[T]`,
  `Seq[T]`, вложенные derived objects.
- `core/json`: `toJson`, `fromJson[T]`, `.destroy()`.
- Cgen генерирует `cvn_json_type` descriptors (`offsetof`, elem, size/align).
- `cvnrt_json.c`: compact encode/decode, `\u` escapes, unknown skip,
  missing zero, recursive cleanup.
- `\u0000` отклоняется; float/map/pointer не поддержаны.
- Ownership: строка от `toJson` — `destroy`; результат `fromJson` —
  `.destroy()`.

## 9. ABI и рантайм

- `cvn_allocator_vtable` — ABI 2: `alloc`/`realloc`/`free` + `destroy`/`tag`
  callbacks; `cvn_allocator` остаётся 16 байт.
- `cvn_string` — 40 байт (`ptr`, `len`, `cap`, `alloc`), NUL-инвариант.
- `cvn_error` — 24 байта (`code`, `payload`, `ctx`).
- `!T` — тегированный union (`tag 0/1`); `!void` — `cvn_error`.
- `cvn_socket` — value-структура (`fd`, `kind`); C-API принимает
  `pointer + length`.
- `Channel` — непрозрачное состояние; C-API `cvn_channel_*`.
- `main.c` + `cvn_types.h` + `cvn_mod_*.h` + `cvn_program.h`-агрегатор;
  `cvn_program.c`, `cvn_types.c`, `cvn_json.c`, по одному `cvn_mod_*.c` на
  модуль.
- Runtime разбит на `cvnrt_core.c`, `cvnrt_string.c`, `cvnrt_utf8.c`,
  `cvnrt_io.c`, `cvnrt_http.c`, `cvnrt_alloc_base.c`, `cvnrt_fixed.c`,
  `cvnrt_arena.c`, `cvnrt_stack.c`, `cvnrt_debug.c`, `cvnrt_fiber.c`,
  `cvnrt_net.c`, `cvnrt_channel.c`, `cvnrt_seq.c`, `cvnrt_json.c`;
  выбираются по фактически вызванным `cvn_*`-символам с учётом препроцессора.
- `-ffunction-sections -fdata-sections` + `--gc-sections`/`-dead_strip`
  убирают неиспользуемые функции/данные выбранных единиц.
- Объектные файлы кэшируются по содержимому и deps заголовков;
  `--cache-dir`, `--no-cache`, `--cache-max-age`, `--cache-max-size`.

## 10. Инструменты

```text
cvn build <entry.conv> [-o <bin>] [--emit-c=DIR] [--emit-c-single=FILE]
cvn run <entry.conv> [-- args]
cvn clean [--cache-dir=DIR] [--older-than=DAYS] [--max-size=MB] [--dry-run]
cvn version
```

- `--cc`, `--cflags`, `--path`, `--runtime-path`, `--workers`, `--stack-size`.
- `--cache-dir=DIR`, `--no-cache`, `--cache-max-age=DAYS`, `--cache-max-size=MB`.
- `--dump-ast`, `--dump-hir`, `--keep-temp`.
- `-q`/`--quiet` — без прогресса; `--verbose` — подробно; `-v` — версия.
- Прогресс идёт в stderr; stdout — программа и дампы.
- Стадии: импорт → семантика → HIR → C → подготовка → компиляция C/линковка.

## 11. Ограничения v0.29

- Только `kernel`; `user`, VM, GC нет.
- HTTP/1.1: нет TLS/HTTP2/WebSocket, chunked/streaming responses,
  middleware/route groups и таймаутов чтения.
- Function values: только top-level non-generic `!void`; closures,
  bound methods и generic handler values отсутствуют.
- Derive: только встроенный `json`, non-generic objects; нет custom names,
  map/enum/float, JSON tree/streaming.
- Нет `for` по диапазонам, `union`/`enum`/`distinct`, `class`,
  массивов, `nil`, срезов строк, `addr`/`cast`, `p[i]`.
- Концепты базовые: только zero-arg методы; нет generic-ограничений,
  композиции и параметров методов.
- Нет `catch e:`-формы из старой спецификации; используется `catch:` с кодами.
- `Slice[T]` невладеющий и без lifetime-проверок; `Buffer` только байтовый.
- `seq[T]`: нет `s[i]`; `Seq[ptr T]` владеет элементами при `T` — object;
  shallow-копия разделяет backing; срезы seq read-only и инвалидируются
  при `add`/`reserve`/`.destroy()`.
- `Channel` только строковый, bounded; busy-yield вместо wait queue.
- Сокеты: только TCP IPv4 numeric/`localhost`; нет DNS/IPv6/UDP/TLS.
- Нет preemption, миграции задач, отмены, `select`, per-task арен.
- Debug-аллокатор не потокобезопасен.
- FFI: нет C-callback-ов, variadic, const-типов, C-структур; `int` — int64.
- SQLite: `exec` одним statement, без callbacks/custom functions/blob API.
- Инкрементальность: фронтенд (parse/sema/lower/cgen) перезапускается целиком;
  кэшируются C-объекты и линковка. Кэш AST/HIR/symbol id по модулям — отдельный
  проект. Общий `cvn_types.h` при смене типа перекомпилирует все generated-единицы;
  смена сигнатуры — только модуль и вызывающих.
- Runtime-гранулярность — по файлам; внутри `cvnrt_fiber.c`/`net`/`json`/`channel`
  остаются function sections/GC, без дробления static state.

## 12. Дальше

1. Generic `Channel[T]`, per-task арены, освобождение записей задач.
2. `for`/строковые срезы, `user`-профиль, VM.
3. Отмена/таймауты, `Scope`, `select`.
4. DNS/IPv6/TLS, промышленный event loop.
5. Preemption и `thread`-исполнитель.

## 13. Тесты

`nimble test` покрывает: лексер/парсер, типы/объекты, строки/UTF-8,
аллокаторы/утечки, generics, модули/FFI, ошибки, control flow, fibers,
Channel, сокеты, Slice/Buffer, `seq[T]`/`asSlice`/`subSlice`, `Option`,
концепты/`for`, `for` по seq/Slice/string/Buffer, HTTP/router, derive JSON,
FFI/SQLite, function pointers, debug/release+leak, unified destroy, примеры
и C-юниты рантайма. Подробности — [MVP](MVP.md).
