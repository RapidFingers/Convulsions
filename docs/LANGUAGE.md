# Convulsions — описание языка

Статус: **v0.31.0, профиль `system`, MVP**. Это сводный документ по всем
разделам `docs/`; подробности и примеры — в исходных файлах, ссылки в конце.

Convulsions — статически типизированный язык со значениями, явным владением
памятью и без GC. Бэкенд `native`: HIR → C11 → gcc. Исполнение — `fiber` с
пулом воркеров и event loop; бинарные данные — `Slice[byte]`/`Buffer`.
`user`-профиль, VM, `thread`-исполнитель и GC не реализованы.

## 1. Быстрый старт

```console
$ nimble build
$ bin/cvn run examples/hello.conv
hello, convulsions

$ bin/cvn build examples/hello.conv -o build/hello
$ bin/cvn build --release examples/hello.conv
$ bin/cvn build app.conv --cflags="-IC:/lib" --ldflags="-LC:/lib -lmylib"
```

Без `-o` результат собирается в `build/<имя>.exe` (`--lib` —
`build/<имя>.dll`/`.so`), а не в каталог исходника.

```conv
{.profile: system.}
import core/console

proc add(a: int, b: int): int =
  return a + b

proc main(): !void =
  let x = add(2, 3)
  assert(x == 5)
  try println("ok")
```

CLI:

```text
cvn build <entry.conv> [-o <bin>] [--emit-c=DIR] [--emit-c-single=FILE]
cvn run <entry.conv> [-- args]
cvn clean [--cache-dir=DIR] [--all] [--older-than=DAYS]
          [--max-size=MB] [--dry-run] [--force]
cvn version
```

Полезные флаги: `--debug` (по умолчанию), `--release`,
`--leak-check=report|fail`, `--define=NAME`,
`--target-os=OS`, `--cc=gcc|clang|msvc|auto|PATH`, `--backend=c|native`,
`--cflags`, `--ldflags`, `--path`, `--runtime-path`,
`--lib`, `--gui`, `--fiber-workers` (alias `--workers`), `--fiber-loop-workers`,
`--stack-size`,
`--cache-dir`, `--no-cache`, `--cache-max-age`, `--cache-max-size`,
`--dump-ast`, `--dump-hir`, `--keep-temp`, `--report-propagate[=text|json]`,
`--strict-propagate`, `--no-warnings`, `-q`/`--verbose`.

`--cc` — `gcc`, `clang`, `msvc`, `auto` или путь к компилятору; `msvc` требует
Developer Command Prompt (`vcvarsall.bat`). `--backend=c` — C11;
`--backend=native` пока отвечает ошибкой до генерации кода.

Диагностика неявной пропагации (Н8): `catch` без `else` в `!T`-функции даёт
предупреждение `W-CATCH-NO-ELSE` (отключается `--no-warnings`);
`--report-propagate` перечисляет все неявные точки выхода ошибки (text или
JSON), `--strict-propagate` превращает их в ошибку `E-PROPAGATE-IMPLICIT` —
гейт для CI. Подробно — `docs/ERRORS.md` §5.1.

## 2. Лексика и структура программы

- Исходник — UTF-8; отступы пробелами, табы запрещены; `;` запрещена;
  комментарии `#`.
- Блоки — отступом; `proc`/`type`/`if`/`while`/`for`/`try` — двоеточием.
- Ключевые слова: `proc`, `type`, `let`, `var`, `return`, `discard`, `defer`,
  `errdefer`, `try`, `catch`, `spawn`, `await`, `if`, `elif`, `else`, `while`,
  `for`, `break`, `continue`, `import`, `from`, `export`, `as`, `object`, `ptr`,
  `array`, `concept`, `true`, `false`, `not`, `and`, `or`, `cast`, `addr`,
  `unsafeAddr`.
- Прагмы: `{.profile: system.}`, `{.header: "...".}`, `{.importc: "...".}`,
  `{.dynlib: "...".}`, `{.cdecl.}`, `{.stdcall.}`, `{.propagate.}`,
  `{.destructor.}`, `{.derive: json.}`, `{.link: "...".}`, `{.autodestroy.}`,
  `{.threads: fiber.}` / `{.threads: threads.}` (модуль), `{.pure.}` и
  `{.lockfree.}` (процедуры).
- Модуль — файл с `{.profile: system.}`; циклические импорты запрещены.
- `import core/console` вносит все экспорты; `from core/mem import Allocator` —
  только перечисленные. Приватные имена не импортируются; конфликт —
  `E-DUP-SYMBOL`.
- `import path as alias` вносит только пространство имён: `alias.Client`,
  `alias.connect()`. `from path import X as Y` переименовывает один символ.
  Квалифицированные имена допустимы в выражениях, вызовах и позициях типа.
- `export from path` реэкспортирует все публичные имена уже импортированного
  модуля; `export X, Y` публикует выбранные имена; `export alias` публикует
  пространство имён. `*` после имени — по-прежнему экспорт.
- Внешняя библиотека подключается `--library=NAME=DIR`: `import NAME` читает
  `<DIR>/NAME.conv` или `<DIR>/init.conv`, `import NAME/sub` — `<DIR>/sub.conv`.
  Каноническое имя модуля включает имя библиотеки, поэтому одинаковые
  внутренние модули разных библиотек не конфликтуют. Одинаковые имена
  разрешаются алиасами; unqualified-коллизия — `E-DUP-SYMBOL`.
- Стандартные модули: общие — `core/mem`, `core/string`, `core/console`, `core/io`,
  `core/slice`, `core/seq`, `core/table`, `core/option`, `core/iter`,
  `core/json`, `core/sqlite`, `core/fs`, `core/time`, `core/random`,
  `core/html`, `core/fmt`, `core/log`, `core/panic`, `core/atomic`,
  `core/crypto`, `core/base64`, `core/file`, `core/args`, `core/mime`,
  `core/query`, `core/dynlib`; fiber — `core/fiber/concurrency`,
  `core/fiber/net`, `core/fiber/http`, `core/fiber/router`,
  `core/fiber/sync`, `core/fiber/signals`, `core/fiber/tls`,
  `core/fiber/asyncfile`;
  threads — `core/threads/thread`, `core/threads/sync`. Fiber-модули лежат в
  `stdlib/core/fiber/`, threads-модули — в `stdlib/core/threads/`.

## 3. Типы

| Тип | Смысл |
|---|---|
| `int`, `int64` | `int64_t`; `int` — не платформенный, всегда 64 бита |
| `int8`, `int16`, `int32` | знаковые фиксированной ширины |
| `uint8`, `char`, `byte` | `uint8_t`; все три — один тип |
| `uint16`, `uint32`, `uint64` | беззнаковые фиксированной ширины |
| `int128`, `uint128` | `__int128` / `unsigned __int128` (GCC/Clang) |
| `float64` | `double` |
| `float32` | `float` (IEEE-754 binary32; GPU/FFI-ABI) |
| `bool` | `bool` |
| `string` | UTF-8, NUL в конце, длина в байтах; 40 байт |
| `wstring` | UTF-16, NUL в конце, длина в code units; 40 байт |
| `Rune` | `uint32_t`, скаляр Unicode |
| `pointer` | `void *` |
| `ptr T` | `T *`; `p.x`, `p.x = v`, `p[]`; адрес lvalue — `addr x` |
| `array[N, T]` | массив фиксированной длины; C-раскладка как `T[N]` |
| `object` | значение; копия поверхностная |
| `proc` | C function pointer: значения-процедуры любых non-generic сигнатур |
| `!T` | `T` или `cvn_error` |
| `Task[T]` | задача `fiber` |
| `Slice[T]` | `{ data: ptr T, len: int }`, невладеющий, 16 байт |
| `seq[T]` / `Seq[T]` | динамический массив, владеет backing |
| `Buffer` | владеющий байтовый буфер |
| `Channel` | ограниченный канал строк |
| `Option[T]` | `{ has: bool, value: T }` |
| `Table[K, V]` | хеш-таблица с цепочками |
| `distinct B` | nominal-обёртка над scalar-базой; zero-cost |
| `enum` | ordinal-тип: члены — compile-time константы, ординалы `int64` |
| `concept` | compile-time требования к методам |
| `ErrorCode` | код ошибки (значение): 13 канонических имён `error.X` |

- Объекты: поля, `T(f: v, ...)`, `T()`, `p.x`, `p.a.b`, `p[]`.
- Массивы: `array[N, T]` — значение фиксированной длины; `N` — положительная
  compile-time int-константа (литерал, `const`, арифметика; не `sizeof`).
  Литерал `[a, b, c]` (число элементов обязано совпадать с `N`), `a[i]`
  (чтение и запись; индекс `int` или член enum для `array[Enum, T]`),
  `a.len`, `for x in a`, `sizeof/alignof/offsetof`. Индексация вложенная
  (`m[i][j]`), поле элемента (`a[i].x`), поле-массив в объекте/`ptr`-объекте.
  Массив — value-тип: копия независима, параметры/возврат по значению,
  `var`-параметр — ссылка. C-представление — `struct { T data[N]; }`,
  поэтому `sizeof`/`offsetof`/раскладка совпадают с C-массивом (`data` —
  внутреннее имя, пользовательский код его не использует).
  `array[Enum, T]` требует ординалов `0..N-1` (непрерывно от нуля); длина —
  число членов enum. Границы в рантайме не проверяются; литеральный индекс
  вне диапазона — ошибка компиляции.
- `nil`/`null`-литерала нет; нулевой `ptr` — zero-инициализация.
- Приведения только явные: `int(x)`, `uint16(x)`, `float64(x)`, `float32(x)`,
  `Rune(c)`, `char(x)`, `UserId(x)`; между разными числовыми типами неявных
  приведений нет. Исключение — числовой литерал в ожидаемом типе
  (`let x: uint8 = 5`, `let f: float32 = 1.5`, аргумент/поле/return/элемент
  массива), с проверкой диапазона для целых. Вещественный литерал по
  умолчанию — `float64`; суффикса `1.0f` нет.
- `cast[T](x)` — **побитовая реинтерпретация** значения при совпадении
  размеров (семантика Nim, не C-преобразование): скаляры/указатели/`proc`/
  enum/distinct, а также объекты и массивы равного размера (union-стиль).
  `cast[float32](uint32)` сохраняет биты (`0x3F800000` → `1.0`); числовое
  преобразование значения — это `T(x)`. Несовпадение известных размеров —
  `E-CAST-SIZE`; для объектов/`importc`-типов равенство проверяет C
  (`_Static_assert`). `cast[void]`/`cast[!T]` запрещены; `cast[ptr T](addr x)`
  работает: оба типа — указатели (8 байт).
- `int128`/`uint128` требуют `__int128` (GCC/Clang x86_64); MSVC/32-bit — нет.
- `distinct` — `type UserId = distinct uint64`; конструктор `UserId(x)`,
  разворачивание `uint64(id)`. База — целые, `char`/`uint8`, `Rune`, `bool`,
  `float32`/`float64`, указатели. Distinct не наследует арифметику; сравнения
  `==/!=/</<=/>/>=` — только между одинаковыми distinct.
- `enum` — `Color = enum red, green` или блоком с отступом; член
  `name [*] [= <int>]`, неявный ординал 0/предыдущий+1. Члены — константы в
  области модуля, доступны и как `Color.red`. Разрешены `==`/`!=` и сравнение
  по ординалу, явные приведения `int(c)`/`Color(n)`, поля объектов, параметры
  и возврат; арифметика над enum запрещена.
- `sizeof`, `alignof`, `offsetof` вычисляются C-компилятором.
- `const Name = expr`, `const Name: T = expr`, блок `const` с отступом;
  модульные и локальные. Значение — compile-time скаляр: литералы, арифметика
  и сравнения, другие const, члены enum, приведение `T(<константа>)`
  (`distinct`/enum). Массив — литералом: `const A = [1, 2, 3]` или
  `const A: array[N, T] = [...]`; элементы — те же compile-time константы.
  Неявных приведений const к другим числовым типам нет.
- `let` и value-параметры неизменяемы; `var`-параметры — мутабельные ссылки.
- Циклы по значению запрещены; через `ptr T` разрешены.

## 4. Выражения, операторы и поток управления

- Литералы: целые (включая `0x/0b/0o` и ширину до 128 бит через явное
  преобразование), `1.5`/`2.5e2`, `"..."`, байтовые `b"..."`,
  `'a'`/`'\xFF'`, `true/false`, массивы `[a, b, c]` (тип — из аннотации или
  по первому элементу; пустой литерал запрещён).
- Вызовы, UFCS (`x.f(y)`), `try`, `not`, арифметика, сравнения,
  `and`/`or`, `s.len`, `a[i]`, `a.len`, `cast[T](x)`,
  `sizeof/alignof/offsetof`, `T(x)`.
- Арифметика `+ - * / %` требует одинаковый числовой тип; mixed — ошибка.
  `%` для вещественных запрещён. Числовой литерал в бинарной операции
  приводится к типу второго операнда (в т.ч. `float32 * 2.0`).
- Битовые операторы: C-символы `& | ^ ~ << >>`; `and`/`or`/`not` остаются
  только для `bool`, `xor` — зарезервированное слово, не алиас `^`.
  Приоритет сверху вниз: `* / %` → `+ -` → `<< >>` → `&` → `^` → `|` →
  сравнения → `and` → `or`; бинарные левоассоциативны, `~` — на уровне
  унарных. Поэтому `flags & mask == 0` разбирается как `(flags & mask) == 0`,
  а `1 << 1 + 2` — как `1 << (1 + 2)`.
  Допустимы только `int` и `intN`/`uintN` (8/16/32/64 бит), оба операнда
  одного типа (литерал приводится ко второму операнду); результат — тот же
  тип. `float`, `bool`, `distinct`, `enum`, `char`, `Rune` → `E-TYPE`;
  `int128`/`uint128` — `E-UNSUPPORTED`. `~` — побитовая инверсия по ширине
  типа (`~uint8(0) == 255`).
- Контракт сдвига: count маскируется шириной типа — `count & (bits-1)`
  (`uint8(1) << 8 == 1`); в const-вычислении отрицательный count — ошибка
  компиляции. `<<` считается через беззнаковый тип; `>>` для знакового
  типа — арифметический, для беззнакового — логический. C- и native-бэкенды
  обязаны давать одинаковый результат.
- Опорные выражения: `a & b == c` → `(a & b) == c`; `1 << 1 + 2` → `8`;
  `uint8(1) << 8` → `1`; `-1 >> 1` → `-1`; `~uint8(0)` → `255`; `1.0 & 2` →
  `E-TYPE`.
- Табличная эмуляция битовых операций (`core/bits`: `band/bor/bxor/shl/shr`)
  в stdlib не переносится — язык предоставляет операторы; после релиза в
  `core/bits` имеет смысл оставлять только `bitAt/lowBits/signed8/signed16`.
- `==`/`!=` работают для целых, `bool`, `char`, `Rune`, `float32`/`float64`,
  `ptr`, `pointer`, одинаковых distinct, enum и `string` (по содержимому).
  `<`/`<=`/`>`/`>=` для `string` не поддержаны; для enum — по ординалу.
  Массивы и объекты не сравниваются (`==`/`!=` для них нет).
- `hash(x)` — встроенный неотрицательный `int` для ключей `Table`:
  целые ≤64 бит, `bool`, `char`/`byte`, `Rune`, `string` (по содержимому),
  `ptr`/`pointer` (по адресу).
- `let`/`var`, присваивание `lhs = expr`, `return`, `discard`.
- `if`/`elif`/`else`, `while`, `break`, `continue`.
- `case expr:` + `of v1, v2:` / `else:` — ветвление по `int`, `intN`, `char`,
  `Rune`, `bool`, `string`, `enum` (и `distinct` над ними). Ветки — на отступе
  `case` (Nim-стиль) или в блоке с отступом. Селектор вычисляется один раз;
  паттерны — константы (литералы/const/члены enum); первое совпадение
  выигрывает; без `else` несовпадение — no-op; полнота не проверяется.
  `break`/`continue` относятся к объемлющему циклу, `defer` в ветвях
  запрещён (как в `if`/`while`).
- `assert(cond[, "msg"])`; `panic("msg")`.
- `for x in xs:` — по `seq[T]`, `Slice[T]`, `string`, `Buffer`, `array[N, T]`
  или пользовательскому итератору. Для коллекций длина фиксируется на входе;
  `string`/`Buffer` дают байты, массив — копию элемента (изменения `x` не
  влияют на массив). `for` по диапазонам не поддержан.
- `defer:` — LIFO при выходе из функции; `errdefer:` — только при ошибке.
  Внутри `if`/`while` они запрещены; внутри `try:` действуют на функцию.
  Ошибка очистки не подменяет исходную: она печатается в stderr
  (`cleanup failed: …`), остальные очистки выполняются; на успешном выходе
  первая ошибка очистки становится результатом функции.

```conv
type
  Color = enum
    red
    green = 5
    blue

const
  Name = "linkbox"
  Limit: uint16 = 8080
  Default: Color = green

proc name(c: Color): !string =
  case c:
  of red:
    return "red"
  of green, blue:
    return "cool"
  else:
    return "?"
```

### 4.1. Условная компиляция

`when` выбирает код на этапе загрузки модуля, до импортов и sema:

```conv
when defined(windows):
  import core/win
  proc ticks(): int {.importc: "GetTickCount64",
                     header: "<windows.h>", cdecl.}
elif defined(linux) or defined(macosx):
  import core/posix
  proc ticks(): int {.importc: "clock_gettime", header: "<time.h>", cdecl.}
else:
  proc ticks(): int = 0

proc localPick(): int =
  when defined(cvn_test):
    return 1
  else:
    return 2
```

- Условие: `defined(NAME)`, `not`, `and`, `or`, `true`/`false`, скобки.
  Другие выражения — `E-WHEN-COND`.
- Встроенные define: `windows`, `linux`, `macosx`, `other`, `posix`, `debug`,
  `release`, `system`. `posix` истинно для `linux`/`macosx`, ложно для
  `windows`/`other`.
- `--define=NAME`/`-d:NAME` добавляет пользовательский define;
  `--target-os=auto|windows|linux|macosx|other` задаёт набор (по умолчанию —
  ОС компилятора). Имена регистрозависимы.
- `when` — оператор/модульный элемент, не выражение. На верхнем уровне ветки
  содержат pragmas, `from/import`, `type`, `proc` и вложенные `when`; в
  процедуре — обычные операторы.
- Невыбранные ветки синтаксически разбираются, но не загружают импорты и не
  проходят sema/lower/codegen: чужие символы и модули в них не мешают.
- `--dump-ast`/`--dump-hir` показывают уже выбранный код.
- `--target-os` влияет только на `defined(...)`; C-тулчейн, заголовки и
  линковку задаёт пользователь (`--cc`/`--cflags`/`--ldflags`). Кросс-сборка
  не обещается.

### 4.2. `addr` и `unsafeAddr`: адрес lvalue

`addr x` берёт адрес места и даёт `ptr T`, где `T` — тип `x`. Это способ
передать значение «по ссылке» — в процедуру Convulsions или в C
(out-параметр `T*`). Операнд — postfix-выражение: `addr a.b[0]` читается как
`addr (a.b[0])`.

```conv
type
  Desc = object
    width: int32
    height: int32

proc fill(p: ptr Desc, w: int32, h: int32): void =
  p.width = w                     # запись через указатель
  p.height = h

proc bump(p: ptr int): void =
  p[] = p[] + 1

proc peek(p: ptr int32): int32 =
  return p[]

proc main(): !void =
  var d = Desc(width: 0, height: 0)
  fill(addr d, 3, 4)              # ptr Desc
  var n = 41
  bump(addr n)                    # ptr int; n == 42
  var a: array[2, int32] = [1, 2]
  assert(peek(addr a[1]) == 2)    # адрес элемента — тоже ptr T
  let m = cast[ptr uint8](addr a[0])
```

- **Что адресуемо:** переменная (`var`, `var`-параметр), поле объекта/
  `ptr`-объекта, элемент массива (`a[i]`, в т.ч. поле элемента), разыменование
  `p[]`. Адрес временного значения (результат вызова, литерал, арифметика) —
  `E-NOT-ADDRESSABLE`: такой указатель был бы висячим уже на следующем операторе.
- **Изменяемость.** `addr` требует изменяемое место; `let`, value-параметр и поле
  `let`-объекта дают `E-IMMUTABLE`. `unsafeAddr x` — тот же узел без этой
  проверки (адрес неизменяемого значения для чтения); за запись через такой
  указатель отвечает автор кода. Оба слова зарезервированы.
- **У константы адреса нет** (`const` и его элементы) — `E-NOT-ADDRESSABLE`:
  хранилища во времени исполнения не существует.
- **Тип результата** — `ptr T`; `addr p`, где `p: ptr T`, даёт `ptr ptr T`
  (C `T**`). `addr` — выражение, а не оператор: годится в аргументе,
  инициализации, `return`, поле конструктора.
- **`ptr T` → `pointer`** расширяется неявно в аргументах вызова, а также в
  инициализации `let`/`var`, присваивании, `return` и инициализации поля
  объекта. Обратно — только явно: `ptrCast[T](p)` / `cast[ptr T](p)`.
- **`cast[ptr T](addr x)`** — обычный `cast` (побитовая реинтерпретация
  указателей); так получают типизированный указатель на байтовый буфер.
- **Время жизни** не проверяется (как у `Slice`): следите, чтобы адрес не пережил
  своё значение (возврат `addr` локальной компилятор не ловит).
- **`{.pure.}`**: взятие адреса — доступ к памяти, поэтому внутри чистой
  процедуры `addr` запрещён (`E-PURE`), как `ptrCast`/`ptrAt`.

## 5. Процедуры, дженерики, концепты

```conv
proc swap[T](p: Pair[T]): Pair[T] =
  return Pair[T](first: p.second, second: p.first)

proc handle(req: Request, res: var Response): !void =
  res.status = 200
```

- Параметры: `name: T`, `name: var T`; возврат `: T` или `: !T`.
- Дженерики: `Box[T]`, `proc f[T](x: T): T`; мономорфизация, глубина 64
  (`E-MONO-DEPTH`). Работают `Box[Pair[int]]`, `ptr Node[T]`, `a.create(Node[int])`.
- Нет constraints, `static`-параметров, частичного вывода и generic-процедур
  как значений.
- Function values — C function pointer (`proc(...)`) на top-level non-generic
  процедуру **любой сигнатуры**: `void`, примитивы, `pointer`, `ptr T`,
  объекты/массивы по значению, `!T`/`!void`; в т.ч. `importc`-процедуры.
  Значение получают из имени процедуры (`let f: Fn = inc2`), из поля/массива
  (`vt.op`, `fns[i]`) и из `pointer` через `cast[Fn](p)` (адрес из
  `GetProcAddress`, слот vtable). Вызов — `f(args)`, `obj.op(args)`,
  `p.op(args)` (поле `ptr`-объекта), `fns[i](args)`, результат `cast[Fn](...)`
  можно звать сразу. Проверки: `isNull(f)`, `f == nullPointer()`, `f == g`.
  Нет замыканий/захвата, generic-процедур как значений и перегрузки по
  соглашению вызова (на x64 оно одно).
- `type Handler = proc(req: Request, res: var Response): !void` — алиас
  non-generic proc-типа; типовое значение можно хранить в поле, параметре и
  возврате, а `!T`-возврат даёт `typedef cvn_result_* (*...)(...)`.

Концепт — compile-time набор требований, runtime-представления нет:

```conv
type
  Iterator*[T] = concept it
    it.next(): Option[T]
```

- Matcher: zero-arg методы, self value/`var`, возврат `Option[T]` или
  именованный тип.
- `for x in it:` требует видимый `Iterator` и `next(): Option[U]`.
- `Option[T]`: `has`/`value`, `some`, `none`, `isSome`.
- Композиция, параметры методов и generic-ограничения не поддержаны.

### 5.1. distinct-типы

```conv
type
  UserId* = distinct uint64
  Year* = distinct uint16

let id = UserId(42)        # конструктор; литерал проверяется по базе
let raw = uint64(id)       # явное разворачивание
let year: Year = 2024      # литерал в ожидаемом distinct-типе
```

- `distinct` — nominal-тип с C-представлением базы; `sizeof`/`alignof`
  совпадают с базой, C-обёртки/структуры нет.
- Допустимые базы: `int`, `int8..int128`, `uint8..uint128`, `char`, `Rune`,
  `bool`, `float64`, `ptr`/`pointer`. `string`/`object`/`Seq`/`proc`/`!T`/
  `Task` — `E-DISTINCT-BASE`.
- Неявных преобразований между distinct и базой нет: только `T(x)` и
  `база(x)`.
- Арифметика над distinct запрещена (`E-TYPE`); сравнения — между
  одинаковыми distinct, если база сравнима. `hash` — если база ≤64-бит целая/
  char/Rune.
- `!UserId`, поля объектов, `Seq`/`Option`, `ptr UserId` поддерживаются.
  JSON для distinct/fixed/float — `E-JSON-TYPE` (вне v1).

## 6. Ошибки

`!T` — значение; ошибка не покидает программу сама.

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
```

- `try expr` разворачивает один `!T`.
- `try:` — блок-выражение, требует `!T`-функцию.
- `{.propagate.}` — всё тело функции как `try:`.
- Auto-try не разворачивает операнды `try`/`catch`, `return` и цель `spawn`.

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
- Коды: `OutOfMemory`, `NoAllocator`, `Invalid`, `BadAlignment`, `Bounds`,
  `Io`, `Eof`, `Cancelled`, `Task`, `Closed`, `WouldBlock`, `Timeout`, `Panic`.
  Имена только канонические: `error.closed` и `invalidArgument` — `E-ERROR-CODE`.
- `error.X` — значение типа `ErrorCode`: его можно хранить в `let`/`var`,
  передавать параметром, возвращать из процедуры и сравнивать `==`/`!=`;
  арифметика над `ErrorCode` запрещена (`E-TYPE`).
- `fail[T](code)` принимает только `ErrorCode`; числовой код — `E-FAIL-CODE`
  с подсказкой `error.<Имя>`. Второй аргумент — строковый литерал сообщения:
  `fail[void](error.Io, "open failed")` (переменная — `E-FAIL-MESSAGE`).
- В ветви `catch:` доступны `errorDetail()` (`int` — errno/WinError/смещение),
  `errorMessage()` (`string` — сообщение сайта или стандартное) и
  `errorOrigin()` (`string` — `file:line` сайта `fail`, пусто у ошибки
  рантайма). Вне `catch:` — `E-UNSUPPORTED`. Строки статические: `destroy` —
  no-op.
- `errdefer:` выполняется при ошибочном выходе, LIFO вместе с `defer`.
  Ошибка очистки репортится в stderr и не затирает исходную (на успешном
  выходе — становится результатом); `return`/`break`/`continue` внутри
  очистки запрещены.
- `panic(msg)` завершает процесс с кодом 2.

## 7. Память и владение

Владение не проверяется статически. Аллокатор — значение 16 байт
(`vtable + state`):

| Данные | Аллокатор |
|---|---|
| глобальные, межзадачные, результат `spawn` | `cAllocator()` |
| соединение, запрос, пакет | `arenaAllocator(cAllocator(), chunk)` |
| временные LIFO | `stackAllocator(backing, size)` |
| ограниченный буфер | `fixedAllocator(buf, size)` |
| отладка утечек | `initDebug(backing)` |

- `nullAllocator`, `cAllocator`, `pageAllocator`, `fixedAllocator`,
  `arenaAllocator`, `stackAllocator`, `initDebug`.
- `allocBytes`, `allocAligned`, `allocZeroedBytes`, `reallocBytes`,
  `freeBytes`, `memCopy`, `memFill`, `memByte`.
- `a.create(T)` / `a.create(T, value)` выделяют объект; `a.free(p)` освобождает
  только выделение и **не** вызывает деструктор полей.
- `x.destroy()` — единая точка освобождения владеющих значений:
  `string`, `Buffer`, `Seq[T]`, `Option[T]`, object, `Allocator`
  (arena/fixed/stack/debug освобождают state; c/page — no-op).
- `Seq`/`Option`/object/`Table` обходятся рекурсивно; `Seq[ptr T]` владеет
  pointee-элементами, если `T` — object.
- `Table[K,V]` владеет ключами и значениями: замена, `remove` и `clearAll`
  освобождают старые пары; `destroy()` освобождает бакеты, слоты и данные.
- `Slice[T]` и `ptr T` невладеющие; `.destroy()` для них запрещён. Для
  выделения `ptr T` используйте `a.free(p)`, для полей — `p[].destroy()`.
- Контракт `destroy()`: ровно один раз на значение. Повторный `destroy()` —
  ошибка программиста: в отладочной сборке процесс завершается кодом 3 и
  печатает места первого и второго вызова (`first destroy at` /
  `second destroy at`), в release — неопределённое поведение. Debug держит
  реестр уничтоженных адресов (адрес, тип, сайт); запись снимается при `free`
  и при новом выделении по тому же адресу, поэтому переиспользование памяти
  не даёт ложного срабатывания. Реестр — фиксированная таблица: при
  переполнении на выходе печатается `destroy registry: N eviction(s)`, а
  проверка отравленной памяти продолжает работать. После `destroy()`
  значение не используется, память объекта не обнуляется.
- Double free ловится только у debug-аллокатора: `cAllocator()` в debug-сборке
  и `initDebug(...)` в любом режиме. `page`/`arena`/`fixed`/`stack`
  индивидуальный `free` не отслеживают (`arena`/`fixed` его игнорируют,
  `stack` требует LIFO), поэтому повторное освобождение там не
  диагностируется. `free` неотслеживаемого или чужого указателя в debug
  завершает процесс кодом 3 с отдельным текстом (`free of untracked pointer`,
  `free with wrong allocator`). В `--release` double free — неопределённое
  поведение (на Windows — падение внутри кучи, `0xC0000374`), своего
  сообщения нет.
- `{.destructor.}` на `proc f(x: var T)` регистрирует custom destructor;
  он освобождает ресурсы и не обязан обнулять объект — повторный `destroy()`
  по контракту запрещён.
- `defer`/`errdefer` — LIFO. Для `a.create` объявляйте `defer: a.free(p)`,
  затем `defer: p[].destroy()` — при выходе LIFO сначала разрушит поля.
- `arena/fixed` игнорируют индивидуальный `free`; `stack` требует LIFO
  (нарушение — fatal). `arena/fixed/stack` не потокобезопасны.
- `cAllocator` — общий heap; `pageAllocator` выравнивает на 64 КиБ.
- `taskAllocator` удалён: неявного per-task аллокатора нет.

По умолчанию `cvn build`/`run` — **debug**: `-O0 -g3`,
`-DCVN_DEBUG_ALLOC=1`, глобальный debug-аллокатор, redzone/double-free/leak
tracking. Утечки на выходе печатаются в stderr, но **код возврата не
меняют**. Строгий режим: `--leak-check=fail` (добавляет
`-DCVN_DEBUG_LEAK_FAIL=1`) или env `CVN_DEBUG_FAIL_ON_LEAK=1` — утечка даёт
exit 3; `CVN_DEBUG_FAIL_ON_LEAK=0` перекрывает strict. `--release` —
`-O2 -DNDEBUG`, без tracking; `--release --leak-check=fail` — `E-CLI`.
`debugCheck`, `debugReport`, `debugFailOnLeak` доступны в debug;
`debugFailOnLeak(a)` завершает процесс с кодом 3 немедленно, независимо от
строгого режима.

## 8. Строки, UTF-8, Slice, Buffer, Seq, Option, Table

- `string`: UTF-8, NUL-инвариант, `len` — байты; `"text".bytes()` —
  невладеющий `Slice[byte]` без копирования.
- `wstring`: UTF-16, NUL-инвариант, `len` — code units (суррогатная пара
  даёт 2). Литерал `"..."` в позиции `wstring` (инициализатор, аргумент,
  `return`) кодируется в UTF-16 на компиляции; невалидный UTF-8 — ошибка
  компиляции. Поддержаны `==`/`!=`, `hash`, `.len`, `.destroy()`. Конверсии —
  `core/wstring`: `toWString(a, s)` и `toString(a, w)` (строгая проверка,
  ошибка — `error.Invalid`), `validate`, `codePointCount`, `equal`.
- UTF-8 API: `runeAt`, `runeOffset`, `runeLen`, `validate`, `fromRune`,
  `Rune(char)`, `int(char/Rune)`. Невалидный байт/границы — `error.Invalid`/
  `error.Bounds`; `runeOffset(s, runeLen(s)) == s.len`.
- `core/string` byte helpers: `startsWith`/`endsWith`, `indexOf`/`indexOfFrom`,
  `trim` (возвращает `Slice[byte]`), `substring`, `split`,
  `toLower`/`toUpper` (только ASCII), `percentDecode`/`formDecode`
  (NUL и битый escape — `error.Invalid`).
- `Slice[T].sub(start,count)`, `.at(i)` проверяют границы через `assert`.
  Срез не продлевает жизнь backing storage.
- `Buffer`: `newBuffer(a, capacity)`, `.slice()`, `.view(n)`, `.destroy()`.
  Владеющий; копирование как владельца запрещено соглашением.
- `seq[T]`: `newSeq(a,n)`, `reserve`, `add`, `get`, `set`, `asSlice`,
  `subSlice`; `len`/`cap` — поля; `.destroy()`. `get`/`set` проверяют границы.
  `s[i]` нет. Копия делит backing, владелец один; `add`/`reserve`/`destroy`
  инвалидируют срезы. `Seq[ptr T]` владеет pointee при `T` — object.
- `Option[T]`: `some(value)`, `none()`, `isSome`; поля `has`/`value`.
- `Table[K,V]`: `newTable[K,V](a)`, `len()`, `isEmpty()`, `hasKey(key)`,
  `lookup(key)` → `Option[V]`, `put(key, value)`, `remove(key)`, `clearAll()`,
  `.destroy()`. Хеш-таблица с цепочками: старт с 8 бакетов, рост при load
  factor > 1, средняя O(1), худшая O(n). Ключи — типы с `==` и `hash`
  (`int`, `bool`, `char`, `Rune`, `string`, `ptr`, `pointer`). `put` передаёт
  владение key/value; `lookup` возвращает заимствованную поверхностную копию,
  которую нельзя уничтожать или передавать обратно в `put`. Копия `Table` —
  поверхностная и делит хранилище; владелец один.

### 8.1. Файловая система: каталоги, обход, поиск

`core/fs` — синхронный слой поверх wide-API на Windows и POSIX-вызовов.
Вызовы блокируют текущую фиберу/воркер, как синхронный `openFile`; async-версий
и watcher-ов нет. Пути — UTF-8; на Windows runtime конвертирует их в UTF-16.
Лимит пути — 1024 символа (длиннее — `error.Invalid`).

```conv
import core/fs

try createDirs("data/cache")          # рекурсивно, идемпотентно
let names = try listDir(a, "data")    # Seq[DirEntry], сортировка по имени
defer: names.destroy()
for e in names:
  if e.kind == kindDir():
    try println(e.path)

let files = try findFiles(a, "data", "*.json")  # рекурсивно, basename-glob
defer: files.destroy()
try movePath("data/old.json", "data/new.json")
try removeTree("data/cache")          # симлинки не раскрываются
```

Операции:
- `createDir` — один каталог, существующий — ошибка; `createDirs`/`ensureDir` —
  рекурсивно, существующий каталог — успех;
- `movePath`/`renamePath` — одна операция (синонимы): файл или каталог,
  `dst` не должен существовать, только в пределах тома;
- `removePath` — файл/симлинк, `removeDir` — пустой каталог, `removeTree` —
  рекурсивно; `removeTree` отказывается от корня, `.`, `..` и путей с
  `..`-компонентом, симлинки удаляет как ссылки;
- `statPath` (симлинк раскрывается) и `lstatPath` (нет): `kind`, `size`,
  `mtime` (Unix seconds); `pathExists`/`pathIsFile`/`pathIsDir`/`pathIsLink` —
  булевы проверки без ошибок;
- `pathJoin`/`pathBase` — нативный разделитель, без нормализации;
- `openDir`/`nextDir` — потоковый обход больших каталогов; конец — `error.Eof`;
  `dirKind`/`dirSize` относятся к последнему имени.

Владение: `Seq[DirEntry]`, `Seq[string]`, `Dir` и `DirEntry.name/path` —
владеющие; `Seq`/`Dir` требуют `destroy()`. `DirEntry` — значение с двумя
строками, копия поверхностная. `Dir` не копируется.

Сортировка `listDir` — байтовая лексикографическая; `walkDir` — depth-first
с сортировкой внутри каталога, симлинк-каталоги не раскрываются.
`findFiles` ищет только обычные файлы; маска — basename, `*`/`?` байтовые,
регистрозависимые, без `**`; пустая маска — все файлы.

### 8.2. Дата, время, Span

`core/time` — лёгкие value-объекты без heap:

| Тип | Поля | Размер |
|---|---|---|
| `Time` | `secs: int64`, `nanos: uint32` | 16 байт |
| `Span` | `secs: int64`, `nanos: uint32` | 16 байт |
| `Date` | `year: uint16`, `month/day: uint8` | 4 байта |
| `TimeOfDay` | `hour/minute/second: uint8`, `nanos: uint32` | 8 байт |
| `DateTime` | дата + время, UTC, фиксированные поля | 12 байт |

Поля даты/времени имеют фиксированную ширину (`uint16`/`uint8`/`uint32`),
`secs` — `int64`. Конструкторы `date`, `timeOfDay`, `dateTime` принимают
целые значения, проверяют диапазон и складывают поля; доступ к полям —
`int(dt.year)`/`uint16(dt.year)`, `int(dt.nanos)` и т.п.

```conv
import core/time

let t = now()                            # wall clock UTC
let iso = try formatTime(a, t)           # 2026-01-01T12:00:00.123Z
let dt = try toDateTime(t)               # DateTime UTC
let later = timeAdd(t, spanMinutes(5))   # Time + Span
let delta = diff(later, t)               # Span
let text = try formatSpan(a, delta)      # 5m
let parsed = try parseTime("2026-01-01T12:00:00Z")
```

- `Time` — момент UTC; `DateTime` — гражданские поля UTC без зоны. Для
  другого пояса передаётся явное `offsetSeconds` (секунды восточнее UTC):
  `toDateTimeAt`, `fromDateTimeAt`, `formatTimeAt`; `parseTime` понимает
  `Z` и `±HH:MM`. Базы зон/DST нет.
- `nanos` нормализуется в `[0, 1_000_000_000)`, `secs` может быть
  отрицательным (floor): `-0.5s` — это `secs=-1, nanos=500_000_000`.
- `now`, `nowUnix`, `nowMillis` — wall clock; `monotonicMillis` — только для
  дельт. C-runtime `cvnrt_time.c` подключается только при использовании.
- Календарь: `isLeapYear`, `daysInMonth`, `date`, `timeOfDay`, `dateTime`,
  `combine`, `withDate`, `withTimeOfDay`, `dayOfYear`, `weekday`
  (0 = воскресенье), `daysBetween`, `addDays`, `addMonths`, `addYears`,
  `startOfDay`, `endOfDay`.
- `Span`: `spanSeconds`/`spanMinutes`/`spanHours`/`spanDays`/`spanWeeks`/
  `spanMillis`/`spanMicros`/`spanNanos`, `spanAdd`/`spanSub`/`spanNeg`/
  `spanAbs`/`spanMul`/`spanDiv`, сравнения и `totalSeconds`/`totalMillis`/
  `totalMicros`/`totalNanos`.
- Форматирование: `formatDate`, `formatTimeOfDay`, `formatDateTime`,
  `formatTime` (суффикс `Z`), `formatTimeAt`, `formatSpan`
  (`1d2h3m4.500s`, `12ms`), `formatSpanIso` (`P1DT2H3M4.500S`).
- Разбор: `parseDate`, `parseTimeOfDay`, `parseDateTime` (UTC; допускается
  `Z`), `parseTime` (`Z`/`±HH:MM`/без зоны = UTC), `parseSpanIso`.
- Ошибки: `Invalid` — невалидные поля/строки/нулевой делитель; `Bounds` —
  год вне 1..9999. Строки форматирования владеющие (`destroy()`); сами
  объекты и арифметика не аллоцируют.
- Точность wall clock зависит от ОС; `nowMillis`/`now` не гарантируют
  монотонность. Overflow `spanMul`/`totalNanos`/`toUnixNanos` не проверяется.

### 8.3. Случайность

`core/random` — CSPRNG из OS-источника: Windows `rand_s` (RtlGenRandom),
POSIX `/dev/urandom`. Детерминированного seed и fallback на `rand()`/`time()`/
SQLite нет; отказ источника — `error.Io`.

```conv
import core/mem
import core/slice
import core/seq
import core/random

var buf = try randomBytesSeq(a, 16)  # Seq[byte], владеющий
defer: buf.destroy()
try randomBytes(buf.asSlice())       # заполнить готовый Slice[byte]

let n = try randomInt(62)            # 0..61, без modulo bias
let u = try randomU64()
let code = try randomBase62(a, 7)    # 7-символьный код для короткой ссылки
defer: code.destroy()
```

- `randomBytes(buf: Slice[byte]): !void` — zero-allocation заполнение;
  нулевая длина — успех.
- `randomBytesSeq(a, n): !Seq[byte]` — владеющий результат.
- `randomU64`/`randomU32` — равномерные биты.
- `randomInt(maxExclusive)` — rejection sampling, `0 <= x < maxExclusive`.
- `randomRange(min, maxExclusive)` — `min <= x < max`.
- `randomString(a, length, alphabet)` — случайные байты из алфавита;
  алфавит байтовый, не руны.
- `randomBase62(a, length)` — алфавит
  `0-9A-Za-z`; `length=7` — код LinkBox.
- Ошибки аргументов — `error.Invalid` (`maxExclusive <= 0`, пустой алфавит,
  отрицательная длина).
- API потокобезопасен: общего состояния/seed нет.

### 8.4. HTML: экранирование, builder, шаблоны

`core/html` — чистый Convulsions-модуль:

```conv
import core/mem
import core/table
import core/html

let safe = try escapeHtml(a, "<b>Tom & Jerry's</b>")
# &lt;b&gt;Tom &amp; Jerry&#39;s&lt;/b&gt;

var b = try newBuilder(a)
defer: b.destroy()
try b.write("<a href=\"")
try b.writeEscaped("/x?a=1&b=2")
try b.write("\">")
try b.writeEscaped("<label>")
try b.write("</a>")
let html = try b.finish()
defer: html.destroy()
```

Экранируются только `& < > " '`:
`&amp; &lt; &gt; &quot; &#39;`. UTF-8 не декодируется и сохраняется
байт-в-байт. Это text/attribute-escaping для quoted-атрибутов; JS/CSS/URL и
unquoted-атрибуты — отдельная политика.

- `Builder`: `newBuilder`, `write` (доверенная разметка), `writeEscaped`,
  `writeSlice`, `finish`; `builderDestroy` освобождает `Seq[byte]`.
  `finish` возвращает владеющую строку и не инвалидирует builder.
- `escapeHtml(a, s)` — builder + escape за один проход.

Минимальный шаблон:

```conv
let tpl = try compileTemplate(a,
  "<a href=\"{{url}}\">{{label}}</a>")
defer: tpl.destroy()

var values = try newTable[string, string](a)
defer: values.destroy()
try values.put("url", "/abc?x=1&y=2")
try values.put("label", "<код>")

let html = try renderTemplate(a, tpl, values)
# <a href="/abc?x=1&amp;y=2">&lt;код&gt;</a>
```

- `{{name}}` — escaped-подстановка; пробелы вокруг имени обрезаются.
- Статический текст шаблона выводится как есть.
- `{{` без `}}`, `{{}}` и отсутствующий ключ — `error.Invalid`.
- Нет условий/циклов/partials/raw-подстановок; literal `{{` не экранируется.
- `compileTemplate` владеет частями; `templateDestroy` освобождает их.

### 8.5. Числа: формат и разбор

`core/fmt` — десятичные целые без FFI и `toJson`-хаков:

```conv
import core/fmt

let status = try formatInt(a, 201)       # "201"
let ms = try formatInt(a, 12)            # "12" + "ms" через concat
let port = try parseInt("8080")          # 8080
let limit = try parseInt("50")
let id = try formatU64(a, uint64(42))
```

- `formatInt(a, v)` — `int`/`int64`, включая `INT64_MIN`/`INT64_MAX`.
- `formatU64`, `formatI32`/`U32`/`I16`/`U16`/`I8`/`U8`.
- `parseInt` — необязательный `+`/`-`, затем цифры; `parseU64` — только `+`.
- `parseI32`/`U32`/`I16`/`U16`/`I8`/`U8` проверяют диапазон.
- Только ASCII decimal: без пробелов, `0x`, `_`, локали. `parse` не делает
  `trim`.
- Синтаксис/пустой ввод — `error.Invalid`; переполнение или выход за
  диапазон — `error.Bounds`.
- Возвращаемые строки владеющие; `format` не добавляет разделителей/валюту.

### 8.6. Access-log

`core/log` получил отдельный access-формат:

```conv
logAccess("POST", "/api/links", 201, 12)
# 2026-01-01T12:00:00Z POST /api/links 201 12ms
```

- Ровно `TIMESTAMP METHOD TARGET STATUS LATENCYms`; без `INFO`/тега.
- Timestamp — UTC-секунды (`...Z`), без миллисекунд, независимо от
  `logSetTimestamps`.
- `logAccess` не зависит от `logSetLevel` (access-log не отключается уровнем);
  использует общий target/queue, `logDropped`/`logFlush`.
- `latencyMs` — вызывающий измеряет сам (`core/time.monotonicMillis`);
  отрицательное значение приводится к 0.
- Управляющие байты в method/target заменяются пробелами; строка
  ограничена размером записи.
- Цвета к access-строкам не применяются.
- **Гарантия доставки (по умолчанию).** При полном кольце `logAccess` ждёт,
  пока writer освободит слот (backpressure), поэтому каждая строка попадает
  в приёмник. `CVN_LOG_QUEUE` (по умолчанию 128) — буфер всплеска, а не
  предел числа строк. Медленный/зависший приёмник останавливает продюсеров;
  для lossy-режима — `logSetAccessPolicy(logPolicyDrop())` или
  `CVN_LOG_ACCESS_POLICY=drop` (тогда работают `logDropped` и notice).
- Обычные записи (`logInfo`/`logWrite`/…) по умолчанию не блокируют: при
  переполнении теряются, `logDropped()` растёт, в вывод добавляется строка
  «dropped N message(s)». Политика переключается `logSetPolicy` /
  `CVN_LOG_POLICY` (`block|drop`); `logGetPolicy`/`logGetAccessPolicy` —
  текущие значения.
- Гарантия действует до `logShutdown()`: перед выходом вызывайте
  `logFlush()` (или полагайтесь на atexit), иначе принятые, но ещё не
  выведенные строки могут не дойти. `logFlush()` — не барьер против
  параллельных продюсеров.

### 8.7. Восстановление после panic/assert

`core/panic` добавляет границу восстановления:

```conv
import core/panic
import core/mem

proc guarded(ctx: pointer): !void =
  let app = ptrCast[App](ctx)
  handle(app)          # может panic/assert

proc main(): !void =
  let app = try newApp()
  try recover(guarded, ptrCast[pointer](app))
  catch:
    error.Panic =>
      let msg = try panicMessage(cAllocator())
      logError(msg)
      msg.destroy()
    else => propagate
```

- `PanicHandler` — `proc(ctx: pointer): !void` (function values в языке
  поддерживают только `!void`).
- `recover` вызывает handler в `setjmp`-рамке; `panic`/`assert` делают
  `longjmp` и возвращают `error.Panic` (13).
- `panicMessage(a)` — текст последней паники (thread-local, копируется в
  строку).
- Рамка привязана к фибере: при `sleep`/`await`/I/O она сохраняется и
  восстанавливается планировщиком.
- Без `recover` паника по-прежнему завершает процесс с кодом 2.
- `defer` внутри handler при `longjmp` **не выполняется**: очистку соединения
  и арены держите снаружи, в вызывающем коде; внутри handler — только
  вычисления, которые не владеют ресурсами.
- `assert` внутри handler также ловится.

### 8.8. Query-строки и percent-decoding

`core/query` разбирает query-компонент и полный request-target:

```conv
import core/query

var q = try parseTargetQueryBytes(a, req.target)
defer: q.destroy()

let limit = try queryInt(q, "limit", 20)   # нет параметра -> 20
let offset = try queryInt(q, "offset", 0)
let search = queryGet(q, "q")              # Option[string], заимствовано
if search.has:
  use(search.value)
```

- `parseQuery`/`parseQueryBytes` — query-компонент (ведущий `?` необязателен);
  `parseTargetQuery`/`parseTargetQueryBytes` — полный `/path?query#frag`.
- Пары разделяются `&`, первый `=` отделяет имя; пустые сегменты (`&&`,
  хвостовой `&`) пропускаются; `a` без `=` даёт пустое значение; при
  дубликатах `queryGet` возвращает последнее.
- `+` в имени/значении — пробел; `%XX` — байт. NUL (raw или `%00`) и битый
  escape (`%`, `%2`, не-hex) — `error.Invalid`. Остальные байты копируются как
  есть, UTF-8 не валидируется (проверяйте `core/string.validate` при
  необходимости).
- `queryLen`/`queryIsEmpty`/`queryAt` — доступ по порядку; `queryGet`/
  `queryHas` — поиск по имени; `queryInt(q, name, fallback)` — отсутствие даёт
  fallback, нечисловое значение — `Invalid`, переполнение — `Bounds`.
  Знак/диапазон (`limit > 0`) `queryInt` не проверяет — это делает вызывающий.
- `queryAt`/`queryGet` возвращают **заимствованные** значения: их нельзя
  `destroy()` и нельзя передавать во владение. `Query.destroy()` освобождает
  все имена/значения; копия `Query` поверхностная, владелец один.
- Нет `;`-разделителей, массивов (`a[]=1`) и вложенных ключей. Размер query
  ограничен лимитом head HTTP-парсера (16 KiB).

### 8.9. Файлы, MIME и статика

`core/file` — path-хелперы поверх синхронного `File`:

```conv
import core/file

var data = try readFile(a, "data/app.bin")   # Seq[byte], бинарно-безопасно
defer: data.destroy()
try writeFileAll(a, "data/out.bin", data.asSlice())
```

- `readFile` читает файл целиком чанками, возвращает владеющий `Seq[byte]`;
  NUL и произвольные байты допустимы, пустой файл — пустой `Seq`.
- `writeFileAll` создаёт/усекает файл, пишет все байты, делает `flush`;
  родительские каталоги не создаёт (`createDirs` — отдельно), атомарности нет.
- Обе операции синхронные, блокируют текущую фиберу/воркер; существующий
  handle-API `openFile`/`readIntoFile`/`writeFile` не меняется.
- Синхронный `core/file` — общий модуль: им пользуются и fiber-, и threads-программы
  (`{.threads: threads.}`). Асинхронное открытие вынесено в отдельный fiber-модуль
  `core/fiber/asyncfile`: `openFileAsync` паркует фиберу, поэтому threads-программа
  импортировать его не может (`E-THREADS-CONFLICT`).

`core/mime` — MIME по расширению, без аллокаций:

```conv
import core/mime

let ct = mimeForPath("static/app.css")   # text/css; charset=utf-8
let raw = mimeForPath("img/photo.bin")   # application/octet-stream
```

- `mimeForPath`/`mimeForExtension` возвращают static-литералы; `destroy()`
  не нужен. Сравнение расширений — ASCII case-insensitive; dotfile (`.env`)
  считается файлом без расширения.
- Известны html/htm, css, js/mjs, json/map, txt/md/csv/xml, svg/png/jpg/gif/
  webp/avif/ico, woff/woff2/ttf/otf, wasm, pdf, zip, gz; остальное —
  `application/octet-stream`.

`core/fiber/http` — traversal-safe статика:

```conv
import core/fiber/http

proc hStatic(req: Request, res: var Response): !void =
  discard try serveStatic(res, "public", req.target, 8 * 1024 * 1024)
```

- `serveStatic(res, root, urlPath, maxBytes)` всегда ставит `res.status`:
  `200` — body/`Content-Type` заполнены, `404` — нет/небезопасно/каталог/
  symlink, `413` — больше `maxBytes`; `maxBytes <= 0` — без лимита.
- `urlPath` — `Request.target` или путь относительно `root`; ведущий `/`
  отбрасывается, `?query`/`#fragment` отрезаются до percent-decode.
- `resolveStaticPath(a, root, urlPath)` отдаёт `Option[string]` для
  собственной обработки: `none` — пусто, битый escape, `..`/`.`,
  dotfile, `\`, `:`, управляющие байты, symlink-компонент или путь > 1024.
  Файл существовать не обязан; строка владеющая (`destroy()`).
- `serveStatic` читает файл в arena запроса через `responseAllocator(res)`
  и передаёт body через `setBodyOwned` — без второго копирования.
- `setBodyOwned(res, body: Seq[byte])` забирает владение `Seq`; после успеха
  `body.destroy()` не вызывается. `setBodyBytes` по-прежнему копирует.
- Ограничения: нет streaming/Range/ETag/Last-Modified и авто-`index.html`;
  файл целиком в памяти, размер ограничивается `maxBytes`; dotfiles и
  symlink-компоненты не отдаются; проверка symlink не устраняет TOCTOU —
  `root` должен быть доверенным каталогом.

### 8.10. Криптографические хэши, base64 и WebSocket

`core/crypto` — хэши (сейчас SHA-1; SHA-256/HMAC появятся в этом же модуле):

```conv
import core/crypto

let hex = try sha1Hex(a, "abc".bytes())   # 40 hex-символов
defer: hex.destroy()
let raw = try sha1(a, data.asSlice())     # 20 байт, binary-safe
```

- `sha1`/`sha1Text` — 20-байтовый дайджест в `string` (NUL внутри допустим);
  `sha1Hex`/`sha1HexText` — lowercase-hex из 40 символов.
- C-рантайм `cvnrt_crypto.c` линкуется только при использовании.

`core/base64` — стандартный алфавит RFC 4648:

```conv
import core/base64

let enc = try base64Encode(a, bytes.asSlice())   # с '=' padding
let dec = try base64Decode(a, enc)               # сырые байты в string
```

- Декодер строгий: длина кратна 4, только алфавит, padding только в конце;
  иначе `error.Invalid`. Пробелы и переводы строк не допускаются.

Серверный WebSocket (RFC 6455) — в `core/fiber/http`:

```conv
proc hWs(ctx: pointer, req: Request, res: var Response): !void =
  if not wsIsUpgrade(req):
    res.status = 400
    return
  var ws = try wsAccept(responseAllocator(res), req, res, 1024 * 1024)
  defer: ws.destroy()
  defer: wsEnd(ws)
  while true:
    let f = try wsRead(ws)
    if not f.has:
      break
    if f.value.opcode == wsOpText:
      try wsSendText(ws, f.value.payload)
```

- `Request.sock` — сырой сокет соединения для протоколов поверх HTTP.
- `Request.leftover` — уже прочитанные байты сверх запроса (pipelining);
  валидны до следующего `readRequest`/закрытия.
- `wsAccept` проверяет handshake (`Upgrade`, `Connection`, версия 13, ключ =
  base64 из 16 байт), сам пишет `101 Switching Protocols`, ставит
  `res.status = 101` и `res.hijacked = true`; при ошибке — `error.Invalid`.
- После hijack `writeResponse` ничего не пишет. Цикл соединения должен
  завершиться: проверять `res.hijacked` или полагаться на то, что `wsEnd`
  делает `shutdown` (следующий `readRequest` даст `error.Closed`).
- `wsEnd` шлёт close 1000 (если сессия ещё открыта) и делает `shutdown`;
  сокет закрывает владелец соединения (`HttpConn`/цикл) — двойного `close` нет.
- `wsRead` собирает фрагменты, автоматически отвечает на ping, отдаёт
  `none` после close/EOF; text валидируется как UTF-8 (иначе close 1007),
  unmasked-кадр — close 1002, payload больше `maxPayload` — close 1009.
- `wsEncodeFrame(a, opcode, payload, fin, masked, maskKey)` — низкоуровневая
  сборка кадра (клиенты/тесты); серверные `wsSendText/Binary/Ping/Close`
  отправляют без маски.
- `httpConnSock(c)`/`httpConnLeftover(c)` — то же для кода, который работает
  с `HttpConn` напрямую (свой цикл соединения).

### 8.11. Форматированный вывод: `print`

`print` — встроенный (импорт не нужен) вывод в stdout с переводом строки и
подстановкой значений в шаблон. Строка не собирается: части пишутся по
очереди, аллокатора у вызова нет.

```conv
try print("name = {}, port = {}", name, port)
try print("{0} + {0} = {1}", port, port * 2)
try print("{{debug}} = {}", debug)
```

- `{}` — следующий аргумент по порядку появления; `{N}` — явный индекс
  (с нуля). Повтор индекса допустим и не вычисляет аргумент повторно.
- `{{` и `}}` печатают литеральные скобки; одиночная `{` или `}` —
  `E-FMT-PLACEHOLDER`.
- Шаблон обязан быть строковым литералом: переменная в позиции шаблона —
  `E-UNSUPPORTED`.
- Поддерживаются `int`, `string`, `bool`; остальные типы — `E-TYPE`.
- Число плейсхолдеров, границы индексов и неиспользованные аргументы
  проверяются на компиляции (`E-ARG-COUNT`).
- Возврат — `!void`: ошибку записи обрабатывают через `try`, как у `println`.

### 8.12. Потоки и бинарные данные: `core/io`

Печать в консоль живёт в `core/console` (`println`, `eprintln`). На один
минор `core/io` реэкспортирует их через `export from core/console`.

`core/io` — единый поток в духе Crystal `IO` и процедуры чтения/записи
бинарных данных поверх памяти.

- `ByteReader` — курсор по невладеющему `Slice[byte]`: `newByteReader`,
  `readerPos`, `readerRemaining`, `readerEof`, `readerSeek`, `readerSkip`,
  `readerReadBytes`. Чтение за границей — `error.Bounds`.
- `ByteWriter` — владеет растущим `Seq[byte]` и аллокатором: `newByteWriter`,
  `writerLen`, `writerAsSlice`, `writerReserve`, `writeBytes`, `writeZeros`,
  `writerTake`, `writerReset`, `.destroy()`. `writerTake` забирает владение
  `Seq[byte]`; после него writer не используется.
- Примитивы: `readU8/U16/U32/U64`, `readI8/I16/I32/I64`, `readF32/F64`,
  `readBool` и парные `write…`; порядок байт задаёт суффикс `Le`/`Be`
  (`readU16Le`, `writeU32Be`). Неверный `bool` (не 0/1) — `error.Invalid`.
- Строки: `writeStringU16Le/Be`, `writeStringU32Le/Be`, `writeCString`,
  `readStringU16Le/Be`, `readStringU32Le/Be`, `readCString` (префикс длины
  или нуль-терминатор). Строки — валидный UTF-8 без байта `0x00`; бинарные
  данные с нулями хранятся в `Seq[byte]`/`Slice[byte]`.
- `IO` — объект с полями-указателями на процедуры (`readFn`, `writeFn`,
  `flushFn`, `closeFn`) и `state`; конструктор `makeIO(state, readFn,
  writeFn)`. Обёртки: `ioReadSome` (возвращает 0 на конце потока — не
  ошибка), `ioWrite`, `ioFlush`, `ioClose`, `ioReadExact` (недобор —
  `error.Eof`), `ioReadAll`, `ioReadLine` (конец без данных — `error.Eof`,
  CRLF/LF снимаются), `ioWriteString`, `ioWriteLine`.
- Адаптеры: `newMemIO`/`memIO` (память; `memIOReset`, `memIOSeek`,
  `memIOBytes`, `memIOLen`, `memIOPos`) и `fileIO(f)` (файл; `closeFn` не
  задан — файл закрывает владелец через `closeFile`/`destroy`). Адаптер
  сокета — `core/fiber/netio`: `netIO(s)` в fiber-режиме.
- `IO.state` — невладеющий указатель на объект вызывающего; объект должен
  жить дольше потока и не копироваться, пока поток используется.
- Объекты сериализуются явными кодеками в модуле типа:
  `encodeX(w: var ByteWriter, x: X)` и `decodeX(r: var ByteReader): !X`;
  порядок полей — порядок чтения, первое поле — версия формата. Рефлексии и
  макросов в языке нет. Коллекции пишет и читает цикл потребителя.
## 9. Конкурентность и сеть

```conv
let t = spawn work(1)
let v = try await t
sleep(20)
```

- `spawn f(args)` создаёт `Task[U]` для `f: !U`; аргументы копируются в env.
- `await` паркует текущую фибру; `sleep(ms)` — таймер event loop.
- **Задача линейна.** Хендл ожидается ровно один раз: второй `await` —
  ошибка `E-AWAIT-ONCE`, хендл без ожидания — тоже. Фоновая задача
  запускается как `discard spawn f()`: хендла нет, и рантайм освобождает
  запись по завершении сам. `var`-хендл запрещён. Результат `await`
  копируется в переменную вызывающего, после чего запись задачи
  освобождается — память не растёт с числом обработанных задач.
  ```conv
  let t = spawn work(1)        # хендл
  let v = try await t          # единственное ожидание
  discard spawn work(2)        # отсоединённая задача, освободится сама
  ```
- Пул воркеров (`--fiber-workers=N`, alias `--workers`, 0 = auto — по числу
  логических процессоров; это **общее** число воркеров всех доменов), стек
  фибры (`--stack-size=KB`, по умолчанию 256).
  `--fiber-loop-workers=N` (1..16, по умолчанию 1) задаёт число потоков event loop:
  сейчас на Windows это несколько потоков `GetQueuedCompletionStatus` на одном IOCP
  с общим таймерным heap под lock; POSIX-шардирование loop пока не реализовано
  (один epoll-поток).
  Impure-задачи идут в serial lane своего домена и не крадутся; lock-free —
  параллельно (см. §9.1, домены — §9.3). **Начатая** задача остаётся на своём
  воркере (фибра
  привязана к потоку), а ещё не начатые параллельные задачи может снять другой
  воркер (кража работы) — поэтому параллельная задача может исполниться и на
  воркере 0, если тот свободен.
- Замыканий/захвата локальных нет; `var`-параметры в `spawn` запрещены;
  строки/объекты копируются поверхностно.
- `Channel` — bounded, строковый: `newChannel(a, cap)`, `send`, `recv`,
  `closeChannel`, `.destroy()`. `send` передаёт владение, `recv` возвращает;
  закрытие/EOF — `error.Closed`. Ожидание — **парковка фибры**: `send` при
  полном буфере и `recv` при пустом спят до появления места/значения, а не
  крутят уступку. `closeChannel` будит всех ждущих, и они получают
  `error.Closed`. Канал нельзя уничтожать, пока на нём кто-то ждёт.
- `core/fiber/sync`: `WaitGroup` (`newWaitGroup`, `waitGroupAdd`,
  `waitGroupDone`, `waitTimeout`) для in-flight задач и `Cancel`
  (`newCancel`, `cancel`, `isCancelled`). Без глобальных переменных.
  `waitGroupWait`/`wait()` паркует фибру до обнуления счётчика; `waitTimeout`
  паркуется с дедлайном (точность — системная гранулярность таймера, единицы
  мс). `WaitGroup` одноразовый: после обнуления повторный `add` не
  поддерживается.
- Сокеты — TCP IPv4, nonblocking: `listen(host,port)`, `accept`, `connect`,
  `readInto(s, Slice[byte])`, `write(s, Slice[byte])`, `close`,
  `shutdown`, `shutdownWrite`, `localPort`, `peerAddr(a, s)`.
- `peerAddr(a, s)` — IPv4-адрес удалённой стороны (`"a.b.c.d"`); слушающий
  или невалидный сокет — `error.Invalid`, сбой `getpeername` (в т.ч. закрытый
  сокет) — `error.Io`. Адрес также доступен как `Request.remoteAddr` (см. §11).
- `acceptTimeout(s, ms)`/`readIntoTimeout(s, buf, ms)` — кооперативный
  таймаут; `error.Timeout`. `ms <= 0` — `Invalid`; обычные `accept`/`readInto`
  без таймаута.
- `SocketSet` (`newSocketSet`, `addSocket`, `removeSocket`, `shutdownAll`,
  `socketCount`) — потокобезопасный реестр активных соединений для
  graceful shutdown; `shutdownAll` делает `SHUT_RDWR`, handler после этого
  делает `removeSocket`+`close`.
- `close` из другой фибры будит ожидающий accept/read: POSIX — команда
  `CVN_LOOP_FD_CLOSE` в event loop (loop снимает регистрацию и будит задачу с
  ошибкой), Windows — отмена IOCP-операции или AFD-опроса. Гарантия та же:
  ожидающий не остаётся припаркованным.
- Нет DNS/IPv6/UDP/TLS, отмены, `select`, fan-in, миграции задач.

### 9.1. Модель потоков: serial lane + чистые задачи

Режим программы задаёт **входной модуль** своей прагмой `{.threads: …}`;
если её нет — это `fiber`. Модули без `{.threads.}` считаются общими и
совместимы с любым режимом, а модуль с явной прагмой обязан совпадать с
режимом программы, иначе `E-THREADS-CONFLICT`. Реализованы `fiber` и
`threads` (§9.4); `tasks` и `off` отклоняются с `E-THREADS-UNSUPPORTED`.
Прежние имена переименованы без alias: `fiber-sync` → `fiber`, `raw` →
`threads`; `{.threads: fiber-sync.}` и `{.threads: raw.}` — `E-THREADS-MODE`
с подсказкой.

- **Serial lane.** Impure-задачи (и `main`) привязаны к лейну своего домена
  (у домена `main` это воркер 0) и исполняются только там. Общий изменяемый
  state между ними безопасен без
  `Mutex`: в каждый момент исполняется не более одной impure-фибры домена.
  Парковка (`await`/`sleep`/I/O/канал) отдаёт поток другим serial-фибрам;
  синхронный блокирующий вызов (file/sqlite/FFI/тяжёлый CPU) останавливает
  всю serial-работу домена — для I/O используйте async API, а для блокирующих
  вызовов — отдельный домен (§9.3).
- **Parallel lane.** Задача уходит на воркеры `1..N-1`, если выполнены два
  условия, и остаётся в serial lane, если хотя бы одно не доказано:
  1. **тело безопасно** — нет аллокаций/освобождений, I/O и внешних вызовов
     (кроме whitelist атомиков), нет вызовов impure-процедур и косвенных
     вызовов. Доступ через указатели при этом **разрешён**: в языке нет
     переменных уровня модуля, поэтому память приходит только из аргументов,
     а не из окружающего состояния. `spawn`/`await` внутри тела разрешены.
  2. **аргументы изолированы** — для всех буферных аргументов (`Slice`, `ptr`)
     провенанс прослеживается до параметра через `sub(base, off, len)`, а
     регионы разных spawn-сайтов одной процедуры попарно не пересекаются;
     плюс родитель не трогает эти регионы между `spawn` и `await`.
  Недоказанное ⇒ serial lane (fail-closed). Лейн домена не берёт глобальную
  parallel-очередь своего пула и не крадёт её (кроме домена из одного воркера,
  когда он вынужден
  делать всё последовательно), но может исполнить своего первого нефибрового
  ребёнка из слота `runnext` — поэтому параллельная задача иногда исполняется и
  на лейне, если он в этот момент свободен. Это условие дешёвой пары
  `spawn`+`await` из `main`; доли и замеры — `FIBER-PLAN.md` §5. Причину
  вердикта по каждому сайту показывает `--dump-isolation`, сводку — `--verbose`.
- **Контракт буферов.** Параметры-регионы параллельной процедуры считаются
  попарно непересекающимися; компилятор проверяет это на каждом spawn-сайте.
  Классический шаблон — деление пополам:
  ```conv
  let mid = s.len / 2
  let left = s.sub(0, mid)
  let right = s.sub(mid, s.len - mid)
  let tl = spawn sumRange(left, depth - 1)
  let tr = spawn sumRange(right, depth - 1)
  ```
  `sub`-разбиение доказывается линейной арифметикой (`mid <= mid`), а
  рекурсия сохраняет дизъюнктность по индукции.
- **`{.pure.}`** — проверяемая чистая функция: параметры scalar/enum или
  `AtomicInt`/`AtomicBool`, возврат `!scalar`/scalar/void; без alloc, I/O,
  указателей, string/Slice/Seq/объектов, атомарных операций, `spawn`/
  `await`, `panic`; вызовы — только к чистым процедурам. Чистая функция
  всегда параллельна.
- **`{.parallel.}`** — проверяемое намерение: автор утверждает, что
  процедура должна идти в parallel lane. Прагма ничего не разрешает — если
  тело не безопасно или её spawn-сайты не изолированы, компиляция падает с
  `E-PARALLEL` и указывает причину. Нужна, чтобы зафиксировать ожидание и
  поймать регрессию анализа, а не молчаливое замедление.
- **`{.lockfree.}`** — доверенное обещание: процедура безопасна для
  параллельного исполнения даже при изменении состояния (например, слой
  БД с внутренней синхронизацией). Компилятор тело **не проверяет** — в том
  числе не проверяет `spawn`/`await` внутри неё; список доверенных виден в
  `--verbose`. Ответственность за гонки — на авторе. Для буферных задач
  метка больше не нужна: их разбирает автоматический анализ.
- **Автоматика.** Аннотации не обязательны: анализ сам решает по каждому
  `spawn`-сайту, руководствуясь двумя условиями выше. `{.pure.}`
  проверяется, `{.parallel.}` проверяет намерение, `{.lockfree.}` — trust.
- **`core/atomic`.** `AtomicInt`/`AtomicBool`: `new/destroy`,
  `load/store/add/sub/swap/cas` (seq_cst). Хэндл копируется по значению и
  разделяет атомик; освобождать один раз после завершения задач.
- **Сбой задачи.** `panic` внутри фибры, порождённой `spawn`, не завершает
  процесс: `await` возвращает `error.Panic`, и сервер переживает сбой одного
  обработчика. В `main` и в C-коде паника по-прежнему даёт код 2; `defer` при
  панике не выполняется (см. `docs/ERRORS.md` §9).
- **Ограничения.** Провенанс буферов отслеживается только через `sub` и
  только внутри процедуры: срез, вернувшийся из вызова, даёт «неизвестный
  регион» ⇒ serial lane. В параллельном теле запрещены аллокация и внешние
  вызовы, поэтому каналы и `println` в задаче означают serial lane. `spawn`
  копирует аргументы поверхностно; `--fiber-workers=1` отключает
  параллелизм; GIL не нужен, потому что serial-фибры не возобновляются вне
  лейна своего домена (инвариант проверяется всегда).
- **Протокол парковки.** Пробуждение задачи и её переключение к планировщику
  согласованы: задача попадает в очередь только после того, как перестала
  исполняться, поэтому разбудить её дважды нельзя. Инварианты протокола
  проверяются всегда, а не только в debug-сборке: нарушение печатает
  `fiber error: …` и завершает процесс кодом 3. Это предусловие кражи работы
  между воркерами.
- **Будущее.** `{.threads: tasks.}` (Task API как в C#, ручные
  `Mutex`/атомики), `{.threads: off.}` (без потоков), буферы через
  copy-on-spawn/borrow, yield-точки для синхронного I/O.

### 9.2. Контекст хендлеров без глобалов

`core/fiber/router` поддерживает два вида хендлеров:

```conv
Handler* = proc(req: Request, res: var Response): !void
ContextHandler* = proc(ctx: pointer, req: Request,
                       res: var Response): !void

proc addRouteCtx*(r: var Router, method, path: string,
                  h: ContextHandler, ctx: pointer): !void
```

`App` создаётся в `main` и живёт в `Seq[App]`/арене; router хранит `ptr App`
как `pointer`, хендлер разворачивает его через `ptrCast`:

```conv
type App = object
  db: Db
  dataDir: string
  hits: int

proc hIndex(ctx: pointer, req: Request, res: var Response): !void =
  let app = ptrCast[App](ctx)
  app.hits = app.hits + 1
  res.status = 200

var holder = try newSeq[App](a, 1)
defer: holder.destroy()
holder.set(0, App(...))
let hs = holder.asSlice()
let app = hs.data                 # ptr App

var router = try newRouter(a)
defer: router.destroy()
try router.addRouteCtx("GET", "/", hIndex, app)  # ptr App -> pointer
```

- `ptr T` неявно приводится к `pointer` **только в аргументах вызова**;
  обратно — явный `ptrCast[T](ctx)`.

### 9.3. Домены-пулы (`{.pool.}`)

Домен — именованный пул воркеров со своей очередью и **своим serial lane**.
Смысл: синхронный блокирующий вызов (sqlite, FFI, тяжёлый CPU) останавливает
только свой домен, а не всю impure-работу программы. Один домен `main`
существует всегда, поэтому программы без прагм работают ровно как раньше.

```conv
{.profile: system.}
{.pool: "db", poolsize: 1.}   # объявление домена и его размера

proc dbQuery(n: int): !int =          # тело задачи этого модуля → домен db
  return n + 1

proc netHandler(n: int): !void {.pool: "main".} =   # явный выбор домена
  let t = spawn dbQuery(n)
  let v = try await t
  assert(v == n + 1)

proc main(): !void =
  try netHandler(41)
```

- **Объявление.** `{.pool: "name".}` на модуле объявляет домен (размер по
  умолчанию 1, `{.poolsize: N.}` рядом — `1 ≤ N ≤ 63`); на процедуре прагма
  *выбирает* уже объявленный домен (неизвестное имя — `E-POOL`, опечатка не
  создаёт новый домен). `main` зарезервирован: он получает остаток воркеров
  `--fiber-workers`, поэтому `poolsize` на нём — `E-POOL`.
- **Кому принадлежит задача.** Домен задачи — свойство её *калибра*: явная
  прагма процедуры → прагма модуля (только для процедур, которые где-то
  являются целью `spawn`) → наследование домена порождающей задачи. Поэтому
  `spawn` хелпера из задачи домена `db` остаётся в `db`, а программа без
  прагм целиком живёт в `main`.
- **Свой лейн.** В каждом домене первый воркер — лейн: impure-задачи домена
  пиннятся на него, он не берёт очередь домена и не крадёт (если в домене
  больше одного воркера). Гарантия «общий изменяемый state безопасен без
  `Mutex`» действует **внутри** домена; между доменами состояние общим быть
  не должно.
- **Пересечение.** Разрешены `await` задачи чужого домена (пробуждение
  возвращает её в свой домен), каналы (передача владения) и `discard spawn`.
  Передача буфера в задачу другого домена — передача владения: родитель не
  обращается к региону между `spawn` и `await` (`E-POOL-XFER`), регионы разных
  одновременных сайтов не пересекаются (`E-POOL-XFER`). Проверяется то, что
  доказуемо: параметр/`sub`/литерал. Результат вызова (`recv`, `newSeq`, …)
  непроверяем — передача идёт по контракту владения (сводка в `--verbose`).
- **Аллокаторы.** `cAllocator` потокобезопасен и годится для передачи между
  доменами. `arena`, `stack`, `fixed` — нет: они привязаны к домену создания,
  и debug-сборка завершает процесс
  (`allocator error: arenaAllocator is not thread-safe: created in pool 0,
  used in pool 1`). В release проверки нет — это контракт, а не гарантия.
- **Синхронный вызов.** Вызов процедуры с явной прагмой `{.pool.}` из другого
  домена — ошибка `E-POOL-CALL`: он занял бы лейн вызывающего. Вызывайте через
  `spawn`/`await`. Деструкторы исключены — они исполняются там, где умирает
  значение.
- **Диагностика.** `--dump-pools` печатает таблицу доменов, процедуры по
  доменам и кросс-пуловые сайты; `--verbose` — сводку. Исполнение задачи не в
  своём домене — фатальная ошибка рантайма (инвариант, а не эвристика).
- **Watchdog.** В debug-сборке `CVN_WATCHDOG_MS=<мс>` включает сторожевой
  поток: если фибра держит воркер дольше порога, в stderr печатается строка
  `cvn-watchdog: pool=… worker=… elapsed_ms=… mark=…`, где `mark` — последняя
  точка в коде (вызов, тело цикла или пролог spawn-обёртки). По умолчанию
  выключен; в release не компилируется и ничего не стоит.
- **Счётчики.** В `cvn-stats` добавлены `pools`, `pool_cross` (spawn в чужой
  домен) и `watchdog_hits`; `tasks_run_serial`/`tasks_run_parallel` считают
  запуски на лейне своего домена и вне него.
- **Ограничения.** Домены не создают изоляцию памяти: общий указатель между
  доменами — гонка. Отсоединённая задача, не завершившаяся к выходу из `main`,
  обрывается на shutdown (как и раньше); ждите задачи через `await`.
- Контекст не проверяется компилятором: тип и lifetime — ответственность
  вызывающего. `holder` должен жить дольше router/server, `destroy` — после
  `await`/остановки.
- `addRoute` без контекста остаётся совместимым.
- Глобальных переменных и closures не требуется.

- **Размер пула и проценты (контракт для деклараций `domain`).** Число — ровно
  N доменов; `cpu` — все ядра рантайма; `N%` — `max(1, round(ядра × N / 100))`.
  На этапе 1 ядра определяет компилятор: `--cvn-nproc=N`, иначе число
  логических процессоров сборочной машины; чтение cgroup-квоты рантаймом и
  ленивая материализация — следующий шаг. Строковая спецификация принимает
  `"cpu"`, `"N"` и `"N%"`; `const`-спецификация (`const spec = "cpu"`,
  затем `domain spec`) тоже поддержана. Динамическое выражение `domain(expr)` принимает
  целочисленный ранг на этапе выполнения: семейство материализуется из хвоста пула main
  до первых `spawn`, должно быть последним и единственным динамическим доменом;
  `lane.len` возвращает фактический размер. Чтение TOML выполняет прикладной код
  (например, через `importc`-хелпер в фикстуре `domain_config`), а `domain(expr)`
  получает из него целое число доменов; дефолты живут в коде, битая или отсутствующая
  конфигурация не ломает старт, строка лога старта печатает фактические размеры. `N%` выше 100% — легальная переподписка под
  блокирующий I/O; ноль и отрицательные значения отклоняются компилятором.
  `size` — воркеры на домен
  (`1 ≤ size ≤ 63`, суммарный лимит прежний — 63 дополнительных воркера,
  по умолчанию 1).

- **Осознанно отложено до следующего минора (решение 19.12.2026).** Три строки
  §4.4 исходного плана доменов: чтение cgroup-квоты рантаймом (сейчас ядра для
  `cpu` и `N%` определяет компилятор — `--cvn-nproc=N` или логические CPU
  сборочной машины), ленивая материализация пулов и семантика `domain(expr)`
  как ранга из хвоста пула main (сейчас реализовано именно так, см. выше;
  в исходном плане предлагалась константа, вычисляемая до `main`). Это
  зафиксированный долг, а не баг: поведение описано выше и покрыто
  фикстурами `domain_*`.

- **Контракт деклараций `domain` (этап 1; работает статический срез).**
  Объявление пула — `let имя = domain СПЕЦ`, где `СПЕЦ` — `cpu`, число `N`,
  процент `N%` или строка/выражение с той же спецификацией из настроек; `size`
  необязателен. `СПЕЦ` вычисляется один раз до `main`; `var` для пула — ошибка,
  ноль и отрицательные значения отклоняются компилятором, `domain` в threads-
  режиме — ошибка. Выбор домена в сайте `spawn`: `spawn: f()` — наследование
  домена порождающей задачи; `spawn in pool: f()` — автобаланс по наименьшему
  `depth` с round-robin тай-брейком; `spawn in pool[i]: f()` — жёсткий индекс.
  Литеральный индекс вне диапазона — `E-POOL-RANGE`; динамический индекс вне
  диапазона — фатальная ошибка рантайма (как `unknown pool id`). Блочная форма
  `in pool:` задаёт домен по умолчанию для процедур блока. Наследование не даёт
  CPU-параллелизма: задача остаётся на serial lane своего домена; гарантии
  локальности и порядка даёт только явный индекс. Пул — иммутабельная
  константа уровня модуля, библиотеки собственных пулов не создают (получают
  `Pool` параметром или наследуют домен вызывающего). Прагмы `{.pool.}` и
  `{.pool: "name".}` сохраняются в v0.x как deprecated-сахар с предупреждением
  компилятора; `poolId()` остаётся отладочным помощником, ветвление логики по
  нему — анти-паттерн.

  Наблюдаемость доменов: рантайм-функции `cvn_pool_depth(id)` и
  `cvn_pool_depth_total()`, поле `pool_depth_total` в строке `cvn-stats`;
  `--dump-pools` печатает строку `depth-counters` со ссылкой на эти счётчики.
  Корневая задача `main` учитывается в `depth` пула 0, поэтому после завершения
  всех задач сумма `depth` возвращается к нулю.

- **Замена прагм (deprecated).** `{.pool: "db", poolsize: 1.}` эквивалентен
  `let db = domain 1` (размер пула задаётся спецификацией `domain`, например
  `size = 2` — два воркера на домен) плюс блочная привязка `in db:` для
  модулей. Компилятор печатает `W-POOL-DEPRECATED` с подсказкой замены;
  в v0.x прагмы продолжают работать и удаляются в мажорной версии.

### 9.4. Режим threads (`{.threads: threads.}`)

Полный отказ от fiber-исполнителя: потоки создаёт ОС, парковки, каналов,
пулов и async I/O нет, синхронизация — только примитивами ОС. Нужен для
плагинов/DLL и утилит, где планировщик нежелателен; подробности, ограничения
и рецепт сборки библиотеки — [THREADS.md](THREADS.md).

```conv
{.profile: system.}
{.threads: threads.}
import core/mem
import core/threads/thread
import core/threads/sync

type Shared = object
  m: Mutex
  n: int64

proc worker(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  try mutexLock(env.m)         # общий state — только под замком
  env.n = env.n + 1
  try mutexUnlock(env.m)

proc main(): !void =
  let a = cAllocator()
  let env = try a.create(Shared)
  defer: a.free(env)
  env.m = try mutexNew(a)
  env.n = 0
  let t = try start(a, worker, env, 0)   # ptr Shared -> pointer
  try join(t)                            # ошибка тела и Panic — здесь
  assert(env.n == 1)
  env.m.destroy()
```

- Режим задаёт входной модуль; модули без `{.threads.}` — общие. Fiber-модули
  (`core/fiber/concurrency`, `core/fiber/sync`, `core/fiber/net`,
  `core/fiber/http`, `core/fiber/router`, `core/fiber/signals`,
  `core/fiber/tls`, `core/fiber/asyncfile`) в threads недоступны —
  `E-THREADS-CONFLICT`; импорт `core/threads/*` из fiber-программы — тоже.
  Синхронный `core/file` и остальные общие модули доступны.
- `spawn`/`await` — `E-SPAWN-THREADS`/`E-AWAIT-THREADS`; `{.pool.}`/`{.poolsize.}` —
  `E-POOL-THREADS`; `tasks`/`off` — `E-THREADS-UNSUPPORTED`.
- `core/threads/thread`: `start`/`join`/`detach`/`sleepMs`/`selfId`; тело —
  `proc (ctx: pointer): !void`; хендл линеен (ровно один `join` либо
  `detach`), деструктора у `Thread` нет.
- `core/threads/sync`: `Mutex`, `CondVar`, `Once`, `Semaphore`; операции с
  таймаутом возвращают `error.Timeout`; деструкторы освобождают состояние и
  обнуляют его.
- Паника тела: `join` → `error.Panic`, текст доступен в `panicMessage()`;
  паника в отсоединённом потоке печатается и процесс не убивает; `defer` при
  панике не выполняется.
- Аллокаторы: `cAllocator` потокобезопасен; `arena`/`fixed`/`stack` — только
  в потоке-создателе.
- Примеры: `examples/threads.conv` (счётчик под `Mutex`),
  `examples/threads_sync.conv` (`Mutex`/`CondVar`/`Once`),
  `examples/threads_panic.conv` (атомики, паника из `join`, `detach`+семафор);
  плагин-DLL и C-хост — `examples/threads_dll/`.

## 10. FFI и SQLite

```conv
proc strlen(s: pointer): int
  {.importc: "strlen", header: "<string.h>", cdecl.}

type
  Sqlite* {.importc: "sqlite3".} = object
```

`core/sqlite` не требует `sqlite3.h` или `-lsqlite3`: `runtime/cvnrt_sqlite.c`
динамически загружает системный SQLite (`winsqlite3.dll` на Windows,
`libsqlite3.so.0`/`libsqlite3.dylib` на POSIX) и предоставляет те же
`sqlite3_*` символы. Если runtime отсутствует, `openDb` возвращает
`error.Invalid`, а `errmsg` — `"sqlite3 runtime not found"`.

- `importc` — C-символ; `header` попадает в `cvn_types.h`; `cdecl` — C ABI;
  тело запрещено.
- `int` — всегда `int64_t`; для C `int`/`size_t` используйте
  `int32`/`uint64` и объявляйте прототип с той же шириной. `int8..uint128`,
  `float64`, `bool`, `char`, `ptr T`, `pointer` передаются как
  соответствующие C-типы.
- `ptr T` можно передать в `pointer`-параметр вызова (безопасный upcast); то же
  неявное расширение действует в инициализации `let`/`var`, присваивании,
  `return` и инициализации поля объекта. Обратно — только `ptrCast[T](p)`
  (или `cast[ptr T](p)`).
- `var ptr T` — C `T**` для out-параметров; `var pointer` — `void**`.
- `addr x` даёт `ptr T` на lvalue — так вызываются C-функции с `T*`:
  `proc getRect(out: ptr Rect): int32 {.importc: "GetRect".}` →
  `getRect(addr rect)`; для `void*` работает тот же upcast.
- `nullPointer()`, `isNull(p)`, `ptrCast[T](nullPointer())`.
- `cast[Fn](p)` — получить вызываемое значение из `pointer` (адрес функции из
  `GetProcAddress`, слот vtable); `cast[pointer](f)` — обратно. `isNull(f)` и
  `f == nullPointer()` проверяют null-proc. На x64 и POSIX соглашение вызова
  одно, поэтому `{.stdcall.}` там ничего не меняет; на 32-битном Windows
  прагма даёт `__stdcall` в C-объявлении (см. ниже). `{.dynlib.}` — см. ниже.
- C-callback: proc-значение можно передать в C-параметр proc-типа
  (`proc probe_call_cb(cb: Fn, ...) {.importc.}`) — адрес берётся у top-level
  процедуры; контекст — явный `pointer`-параметр (замыканий нет).
- `fail[T](code)` создаёт `!T`; для `!void` — `try fail[void](code)`.
- `toCString(s)` — zero-copy, строка должна жить до конца C-вызова;
  `fromCString(a,p)`, `fromCStringLen(a,p,n)` копируют.
- `{.link: "name".}` добавляет `-lname`; `--cflags`/`--ldflags` — include/lib.
- Нет variadic, `const`-типов, C-структур с автоматическим layout; opaque-типы,
  указатели и function values (callbacks без замыканий) поддерживаются.

### Динамические библиотеки

```conv
# Символ ищется по имени процедуры: dynlib_add.
proc dynlib_add(a: int32, b: int32): int32 {.dynlib: "mymath".}

# Или имя символа задаётся явно:
proc add(a: int32, b: int32): int32
  {.dynlib: "mymath", importc: "dynlib_add", cdecl.}
```

- `{.dynlib: "name".}` — внешняя процедура без тела. `importc` задаёт имя
  искомого символа (C-имя обёртки генерируется); без `importc` символ равен
  имени процедуры.
- Библиотека загружается **лениво**, при первом вызове; повторные вызовы идут
  через закэшированный указатель. Ошибка загрузки/поиска символа — `panic`
  с именами библиотеки и символа: без `recover` процесс завершается с кодом 2,
  в fiber-исполнителе паника приходит как `error.Panic`.
- Короткое имя разворачивается по платформе: Windows — `<name>.dll`;
  Linux — `lib<name>.so`, затем `lib<name>.so.0`; macOS — `lib<name>.dylib`,
  затем `lib<name>.so`. Имя с путём или расширением используется как есть
  (в литерале Windows-путь пишется с `\\` или `/`).
  Загруженные прагмой библиотеки не выгружаются и живут до конца процесса.
- Несовместимо с телом, `{.propagate.}`, `{.pure.}`, `{.pool.}`,
  `{.autodestroy.}` и generic — те же правила, что у `importc`.
- Для опциональных библиотек (отсутствие — штатная ситуация) — `core/dynlib`:

```conv
import core/dynlib
import core/mem

type AddFn = proc(a: int32, b: int32): int32

proc main(): !void =
  let a = cAllocator()
  var lib = try loadLibrary("mymath")
  defer: lib.destroy()
  let p = try librarySymbol(lib, "add")
  let add = cast[AddFn](p)
  assert(add(2, 3) == 5)
```

- `loadLibrary(name)` — `!Library`, независимый handle; ошибка —
  `error.Invalid`, текст — `libraryError(a)`.
- `librarySymbol(lib, name)` — `!pointer`; отсутствие символа или закрытый
  handle — `error.Invalid`.
- `Library` владеющий: `lib.destroy()` (`libraryDestroy`) закрывает handle
  ровно один раз; повторный destroy — ошибка (в debug — код 3). Копировать
  `Library` нельзя.
- `libraryError(a)` копирует в allocator последнее сообщение загрузчика
  текущего потока (`!string`).

`core/sqlite`:

```conv
var db = try openDb(a, "app.db")
defer: db.destroy()
var s = try prepare(db, "INSERT INTO users VALUES(?, ?)")
defer: s.destroy()
try s.bindInt(1, 1)
try s.bindText(2, "Alice")
try s.step()
```

- `Db`/`Statement` владеющие; `destroy()` закрывает/finalize; `Statement`
  нельзя копировать. При живых statement-ах `db.destroy()` может вернуть BUSY.
- `bindText` копирует строку в `Statement.owned`; `reset`/`clearBindings`
  освобождают.
- `columnText` копирует в allocator statement-а; вызывающий делает `destroy`;
  для NULL возвращается пустая строка (используйте `columnType`).
- `exec` — один statement; callbacks/custom functions/blob API/async/ORM нет.
- Ошибки `openDb`/`prepare`/`step`/`bind*` — `!T` с `error.Invalid`.

## 11. HTTP/1.1, router, JSON

`core/fiber/http` — parser/writer поверх `core/fiber/net` и fibers.

```conv
var conn = try newHttpConn(a, sock, defaultHttpConfig())
defer: conn.destroy()

let req = try readRequest(conn)
if req.status != 0:
  return
let res = Response(status: 200, body: "hello\n".bytes(),
                   contentType: "text/plain".bytes())
try writeResponse(conn, req, res)
```

- `HttpConn` владеет сокетом/буферами; `Request`/`Response` — значения.
- `Request.headers/body` — borrowed `Slice[byte]`; живут до следующего
  `readRequest` или `conn.destroy()`. `Request.remoteAddr` — IPv4 клиента
  (borrowed string, `destroy` вызывать нельзя; живёт так же).
- Для `Response` используйте owned-API и per-request arena:

```conv
let respA = arenaAllocator(cAllocator(), 16 * 1024)
defer: respA.destroy()

while true:
  arenaReset(respA)
  let req = try readRequest(conn)
  var res = try newResponse(respA, 404)
  res.status = 200
  try res.addHeader("X-Test", "yes")
  try res.setContentType("text/html")
  try res.setBody("<h1>LinkBox</h1>")
  try writeResponse(conn, req, res)   # данные живы до reset
```

  `newResponse`/`addHeader`/`setBody`/`setBodyBytes`/`setContentType`
  копируют данные в `respA`; handler не вызывает `destroy` для body/headers.
  `arenaReset` — только после `writeResponse`.
- `setBodyOwned(res, seq)` передаёт владение готовым `Seq[byte]` без копии:
  после успеха `seq.destroy()` не вызывается. `responseAllocator(res)` даёт
  arena запроса — так `serveStatic`/`readFile` читают файл сразу в неё.
- `serveStatic(res, root, req.target, maxBytes)` — traversal-safe отдача
  статики, см. §8.9; `resolveStaticPath` доступен отдельно.
- `Response(status: ..., body: ...)` со static/borrowed body остаётся
  совместимым; `addHeader`/`setBody` на нём дают `error.Invalid`.
- `header(req,"host")`, `headerInt`, `methodIs`, `targetIs`, `writeError`.
- `reasonPhrase(status)` (экспортируется) знает стандартные 1xx–5xx
  (`201 Created`, `302 Found`, `405 Method Not Allowed`, `429 Too Many
  Requests`, …); неизвестный код — `"Error"`. `statusBody` даёт тела для
  частых 4xx/5xx; `writeError` использует его.
- Keep-alive, pipelining, `Content-Length`, chunked request body,
  `100-continue`; HEAD/204/304 без тела. Chunked request body должен помещаться
  в connection buffer (16 KiB), иначе 413. TE+CL и duplicate CL → 400.
- Лимиты: head 16 KiB, body 8 MiB, headers 100. Ошибки 400/413/417/431/
  501/505.
- `HttpConfig.readTimeoutMs` (0 = выключено) ограничивает всё чтение запроса,
  включая keep-alive idle и slowloris. Истечение — `error.Timeout` (12);
  `serve` закрывает соединение. Таймаут реализован через
  `acceptTimeout`/`readIntoTimeout` (`core/fiber/net`).
- Chunked/streaming responses нет: response body всегда с `Content-Length`.
- `write2` — два write-вызова с `TCP_NODELAY`; `Date` кэшируется.
- `readTimeoutMs` закрывает slowloris/idle keep-alive; отдельного write
  timeout нет — при shutdown активные записи прерывает `SocketSet.shutdownAll`.
- `Request.sock`/`Request.leftover` дают сырой сокет и уже прочитанный остаток
  буфера — для WebSocket/upgrade и протоколов поверх HTTP (§8.10).
- `Response.hijacked` говорит, что хендлер забрал соединение: `writeResponse`
  ничего не пишет; цикл должен завершиться (`if req.close or res.hijacked:
  break`) либо дождаться `error.Closed` после `shutdown`.
- `httpConnSock(c)`/`httpConnLeftover(c)` — доступ к тем же данным из кода,
  который владеет `HttpConn` (без `Request`).
- `wsIsUpgrade`/`wsAccept`/`wsRead`/`wsSend*`/`wsEnd` — серверный WebSocket,
  см. §8.10. Handshake — только серверный (клиентского `wsConnect` нет).

Router:

```conv
type Handler = proc(req: Request, res: var Response): !void

var router = try newRouter(a)
try router.addRoute("GET", "/users/:id", user)
let status = try router.handle(req, res, params)  # 0/404/405
```

- Exact, `:param` (один сегмент), `*` (остаток); query отрезается,
  path-параметры не percent-decode; query разбирается `core/query`
  (`parseTargetQueryBytes`).
- Routes — порядок регистрации, первый match; HEAD fallback на GET; `*` method.
- `Request.params`/`param(req,"id")` — borrowed slices.
- 405, если path совпал, method — нет. Middleware/групп/regex нет.

JSON:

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

- `{.derive: json.}` — встроенный provider; только non-generic objects.
- Поддержаны `int`, `bool`, `string`, `Option[T]`, `Seq[T]`, вложенные
  derived objects; float/map/ptr/Slice/Buffer/Channel/Task/proc нет.
- Компактный UTF-8 JSON; поля в порядке объявления; `\uXXXX`/surrogate pairs;
  `\u0000` отклоняется; overflow → `error.Invalid`.
- Unknown fields skip; missing → zero (`Option` none, seq empty, string empty);
  duplicate — last; trailing nonspace — ошибка.
- `toJson` возвращает владеющую строку; `fromJson[T]` — владеющее значение;
  `.destroy()` обязателен для декодированных string/seq/object.

## 12. ABI, кодогенерация и сборка

- `cvn_allocator` — 16 байт; vtable ABI 2: `alloc`/`realloc`/`free` +
  `destroy`/`tag`.
- `cvn_string` — 40 байт (`ptr`, `len`, `cap`, `alloc`), NUL-инвариант.
- `cvn_wstring` — 40 байт (`uint16_t *ptr`, `len`, `cap`, `alloc`), NUL-
  инвариант; `cap` — размер буфера в байтах. `!wstring` — 48 байт.
- `cvn_error` — 8 байт (`uint16 code`, `uint16 origin`, `int32 detail`);
  поля читаются через accessor'ы `cvn_error_code`/`cvn_error_origin`/
  `cvn_error_detail`. `!T` — тегированный union (`tag 0/1`); `!void` —
  `cvn_error` (8 байт), `!int`/`!ptr`/`!u32` — 16 байт, `!string` — 48.
  Таблица происхождения (`cvn_errdiag`) генерируется компилятором и
  регистрируется при старте. Стоимость (`--release`): `!int`-вызов — 0.94–1.26 нс,
  ошибка в `catch` — 2.35–3.90 нс, очистка `defer` — ≈15 нс; на SysV x86-64
  16-байтовый результат возвращается в регистрах (без скрытого `sret`).
  Замеры и методика — [`bench/error_path/README.md`](../bench/error_path/README.md).
- `cvn_socket` — value-структура (`fd`, `kind`); `Channel` — opaque state.
- Generated C: `main.c`, `cvn_types.h`, `cvn_mod_*.h`, агрегатор
  `cvn_program.h`, `cvn_program.c`, `cvn_types.c`, `cvn_json.c`,
  `cvn_dynlib.c` (обёртки `{.dynlib.}`), по одному `cvn_mod_*.c` на модуль.
- `--lib` — разделяемая библиотека (`.dll`/`.so`): `main.c` не генерируется,
  точки входа — процедуры из таблицы экспортов входного модуля (`*`, `export`
  и реэкспорт через `export from`; C-имена `cvn_m_<module>_<proc>`);
  `--extra-c=FILE` добавляет C-файлы (мост ABI, обёртка `cvn_recover_call`) в
  ту же линковку. Библиотеки собираются только в `{.threads: threads.}`.
- `--gui` — Windows GUI-подсистема (`-mwindows`): при запуске не создаётся
  консольное окно. `main` остаётся обычным; на других ОС флаг игнорируется,
  с `--lib` несовместим. Проверка: PE `Subsystem` равен 2 вместо 3.
- `--lib` и инициализация: сгенерированная библиотека экспортирует
  `void cvn_lib_init(void)` — она вызывает `cvn_rt_init()` и регистрирует
  таблицу происхождения ошибок. C-хост обязан вызвать её до первого экспорта
  (атрибуты-конструкторы намеренно не используются). Без вызова код и `detail`
  работают, но отчёт не печатает `at file:line`, а `errorOrigin()` пуст.
  Пример — [`examples/threads_dll`](../examples/threads_dll) (`bridge.c`).
- Runtime разбит на `cvnrt_core.c`, `cvnrt_string.c`, `cvnrt_utf8.c`,
  `cvnrt_io.c`, `cvnrt_http.c`, `cvnrt_alloc_base.c`, `cvnrt_fixed.c`,
  `cvnrt_arena.c`, `cvnrt_stack.c`, `cvnrt_debug.c`, `cvnrt_fiber.c`,
  `cvnrt_net.c`, `cvnrt_channel.c`, `cvnrt_seq.c`, `cvnrt_hash.c`,
  `cvnrt_json.c`, `cvnrt_crypto.c`, `cvnrt_base64.c`, `cvnrt_ws.c`,
  `cvnrt_thread.c` (threads-потоки), `cvnrt_thread_sync.c` (threads-примитивы синхронизации),
  `cvnrt_panic.c` (recover/panic), `cvnrt_dynlib.c` (динамические библиотеки);
  выбираются по вызванным `cvn_*`-символам с учётом препроцессора.
- `-ffunction-sections -fdata-sections` + `--gc-sections`/`-dead_strip`
  убирают неиспользуемые функции/данные.
- Объектные файлы кэшируются по содержимому и deps заголовков. `cvn clean`
  удаляет кэш по возрасту/размеру; `--cache-max-age`, `--cache-max-size`.
- **Инкрементален только backend**: C-единицы, объекты, линковка. Фронтенд
  (`parse`/`sema`/`lower`/`cgen`) перезапускается целиком; кэш AST/HIR по
  модулям — отдельный проект. Смена типа в `cvn_types.h` перекомпилирует все
  generated-единицы; смена сигнатуры — только модуль и вызывающих.
- Проверка: `nimble test` (unit, C-юниты runtime, e2e всех примеров).
- Вывод в TTY стилизован (`➜`/`✓`/`✗`, цвета диагностик); `NO_COLOR=1`
  отключает, `CVN_COLOR=1`/`CLICOLOR_FORCE=1` включает принудительно и
  переопределяет `NO_COLOR`; перенаправленный вывод — чистый текст. На Windows
  VT и UTF-8 code page включаются автоматически.

## 13. Ограничения v0.31

- Только `system`; `user`, VM, GC, `thread`-исполнитель — нет.
- Нет `for` по диапазонам, `union`, `class`/`interface`, `nil`,
  срезов строк, `p[i]` (для `ptr T`). `distinct` есть для scalar-баз.
- Нет перегрузки по сигнатуре: одинаковые имена процедур/типов разрешаются
  только алиасами импорта и пространствами имён (§2). Нет манифеста/пакетного
  менеджера и транзитивных зависимостей: корни библиотек передаются
  `--library=NAME=DIR` (или `--path`) в командной строке.
- `cast[T](x)` — побитовая реинтерпретация равных размеров: несовпадение
  известных размеров — `E-CAST-SIZE`, для объектов/`importc`-типов —
  `_Static_assert` в C; `cast[void]`/`cast[!T]` запрещены; числовое
  преобразование значения — `T(x)`, а не `cast`; `cast[ptr T](addr x)` — да
  (§4.2).
- `addr`/`unsafeAddr` (§4.2): адресуемы только lvalue; время жизни адреса не
  проверяется (нет escape-анализа); `addr` в `{.pure.}` — `E-PURE`; неявное
  расширение `ptr T` → `pointer` есть, обратное — только `cast`/`ptrCast`.
- Function values: только non-generic top-level процедуры (без замыканий),
  адрес из `pointer` — `cast[Fn](p)`; `{.stdcall.}` допустим у процедуры и
  превращается в `CVN_STDCALL` (на 32-битном Windows — `__stdcall`);
  `{.dynlib.}` — §10.
- `array[N, T]`: длина — compile-time int-константа; нет срезов, динамики,
  bounds-check в рантайме (проверяется только литеральный индекс),
  `destroy(arrayValue)` и автоуничтожения массивов-локальных; элемент —
  value-тип (`void`/`!T`/`Task` запрещены); `array[Enum, T]` требует
  ординалов `0..N-1`, индекс — `int` или член enum; массивы не сравниваются
  и не хешируются; `var x: T` без инициализации по-прежнему не поддержан
  (для массива: `var a: array[N, T] = [T(), ...]`); передача массива в C как
  `T*` — через `addr a[i]` (§4.2).
- `const`: compile-time скаляры/enum/distinct и литералы массивов; арифметика в
  `int64` (переполнение — `E-CONST-EXPR`), без вызовов процедур, конкатенации
  строк и значений > `high(int64)`; порядок объявлений значим (ссылка вперёд —
  `E-UNDEF`); неявного приведения const к другому числовому типу нет;
  const-массив нельзя использовать внутри скалярного const-выражения.
- `enum`: ординалы `int64`, C-представление — `typedef int64_t`; нет `$`/
  строковых имён, JSON, `for`, арифметики, generic/importc и `distinct` от
  enum; члены попадают в область модуля (плюс `Type.member`); нулевое
  значение поля может не быть объявленным членом.
- `case`: только значения (без диапазонов и типовых паттернов), паттерны —
  константы; полнота не проверяется, `float64`-селектор запрещён; `defer`
  внутри ветвей запрещён, `break`/`continue` — к объемлющему циклу.
- `==`/`!=` есть у числовых скаляров, `bool`, `ptr`, `pointer`, `string` и
  одинаковых distinct; `<`/`>` для строк и сравнение объектов/`Slice`/`Buffer`
  не поддержаны.
- `Table[K,V]` — хеш-таблица с цепочками без рандомизации; ключи ограничены
  типами с `==`/`hash`, итерации по таблице нет.
- Нет `catch e:`-формы; используется `catch:` с кодами.
- Нет constraints/`static`-параметров, частичного вывода, generic procedure
  values, closures, bound methods.
- `Slice[T]` невладеющий и без lifetime-проверок; `Buffer` только байтовый.
- `seq[T]`: нет `s[i]`; shallow-копия делит backing; срезы read-only и
  инвалидируются при `add`/`reserve`/`.destroy()`.
- `Channel` только строковый, bounded; busy-yield вместо wait queue.
- Сокеты: TCP IPv4 numeric/`localhost`; нет DNS/IPv6/UDP/TLS.
- HTTP: нет HTTP/2, chunked/streaming responses, middleware/route groups,
  отдельного write timeout; TLS — через `core/fiber/tls`, не в `core/fiber/http`.
- WebSocket: только серверный handshake (клиентского `wsConnect` нет),
  без permessage-deflate/расширений и subprotocol negotiation; один
  writer-фибер на соединение, broadcast-чат возможен в fiber без
  `Mutex` (serial lane), но требует аккуратного ownership соединений;
  64-битные длины ограничены `maxPayload`; WSS возможен через
  TLS-обёрнутый сокет, но отдельно не тестировался.
- Модель потоков: impure-фибры исполняются на одном воркере (serial lane)
  без GIL; параллелизм — только у задач, признанных lock-free. Lock-free
  v1: только scalar/atomic-параметры и scalar-возврат, без alloc/IO/буферов.
  Синхронные file/sqlite/FFI держат serial lane. `Mutex`/условные переменные
  есть только в режиме threads (`core/threads/sync`); в fiber общие счётчики —
  `core/atomic`, а общий state безопасен благодаря serial lane. Ручные
  ОС-потоки — `{.threads: threads.}` (§9.4, `docs/THREADS.md`); режимы
  `tasks`/`off` не реализованы.
- Access-log по умолчанию блокирует продюсера при полном кольце
  (backpressure); медленный/зависший приёмник останавливает impure-фибры.
  Асинхронного sink с собственным backpressure нет; гарантия заканчивается
  на `logShutdown()`.
- Debug-утечки по умолчанию только отчёт (код возврата сохраняется);
  строгий exit 3 — opt-in (`--leak-check=fail` или
  `CVN_DEBUG_FAIL_ON_LEAK=1`). `--release` утечки не проверяет.
- `core/crypto`: только SHA-1 (без streaming-состояния наружу, без HMAC);
  `core/base64`: стандартный алфавит, без URL-safe и без переносов строк,
  декодер отвергает пробелы/неканоничный padding, но не проверяет
  незначащие биты последней четвёрки.
- `core/fs`: операции синхронные; `movePath` только в пределах тома и не
  перезаписывает `dst`; `findFiles` — basename-glob без `**` и без
  case-insensitive; пути >1024 символов не поддержаны; на Windows без
  `\\?\` действует обычный `MAX_PATH`, а `statPath`/`lstatPath` и симлинки
  зависят от wide-API и прав.
- `core/time`: каноническое время — UTC; локальная зона/DST и база зон не
  поддержаны (только явный `offsetSeconds`); нет leap seconds; год 1..9999;
  переполнение больших `Span`/`totalNanos` не проверяется; точность
  wall clock зависит от ОС.
- `core/fmt`: только десятичные целые; нет float-формата, hex/underscore,
  пробелов и локали; `parse` не делает `trim`.
- `core/string`: `toLower`/`toUpper` — только ASCII, UTF-8 не декодируется;
  `trim` обрезает ASCII-пробелы и возвращает невладеющий `Slice`; percent-decode
  не валидирует UTF-8 и отвергает только `%00`/битый escape.
- `core/query`: разделитель только `&`; нет `;`, массивов и вложенных ключей;
  duplicate — last wins для `queryGet`; getters возвращают заимствованные
  значения.
- `when`: только оператор, не выражение; условие — `defined`/`not`/`and`/`or`/
  `true`/`false`, без произвольных const-выражений; невыбранные ветки всё равно
  парсятся; `--target-os` меняет только define, не C-тулчейн; кросс-сборка
  требует своих `--cc/--cflags/--ldflags`.
- `core/file`: `readFile` держит файл целиком в памяти; `writeFileAll` не
  атомарен (temp + `renamePath` — отдельный рецепт), не создаёт каталоги и не
  умеет append; обе операции синхронные.
- `core/mime`: фиксированная таблица расширений, без content sniffing;
  незнакомое расширение — `application/octet-stream`.
- `core/fiber/http` статика: нет streaming/Range/ETag/Last-Modified и авто-index;
  файл целиком в памяти, `maxBytes` ограничивает размер; dotfiles и
  symlink-компоненты не отдаются; проверка symlink не устраняет TOCTOU, `root`
  должен быть доверенным; URL-путь ограничен 1024 байтами.
- `core/panic`: recovery — только handler `proc(ctx:pointer): !void`; `defer`
  внутри handler при panic не выполняется; без `recover` panic завершает
  процесс с кодом 2.
- `core/log`: access-log — текстовый формат, не JSON; latency задаёт
  вызывающий; `logSetTimestamps(false)`/`logSetLevel` на access не влияют.
- `core/fiber/sync`: `WaitGroup.waitTimeout` — polling 1ms; отмена кооперативная
  (`Cancel` + `SocketSet.shutdownAll`), preemptive cancel нет; `WaitGroup`
  destructor — после `wait`/всех `done`.
- `core/fiber/net`: таймауты — polling готовности (точность десятки мс); TLS-shutdown
  raw, без close_notify orchestration; `ms<=0` — `Invalid`.
- `core/fiber/http`: `readTimeoutMs` покрывает чтение, не write; keep-alive/partial
  header закрываются без 408 (v1).
- `core/fiber/http`: `Response` body/headers владеет per-request arena; `Response`
  без `newResponse` не поддерживает `addHeader`/`setBody`/`setBodyOwned`;
  lifetime — до `writeResponse`/`arenaReset`.
- Библиотеки (`--lib`): только режим threads; экспортируется весь `*`-набор
  процедур входного модуля (выборочного списка/`.def` нет); `main` в
  библиотеке не нужен; кросс-сборка не поддерживается.
- `core/fiber/router`: контекст — `pointer` без проверки типа/lifetime; `ptr T ->
  pointer` разрешён только в аргументах вызова; closures/типизированного
  generic-context нет.
- `core/html`: только text/attribute-escaping `& < > " '`; нет
  JS/CSS/URL-политик и unquoted-атрибутов; шаблон не поддерживает условия,
  циклы, partials, raw-подстановки; literal `{{` не экранируется.
- `core/random`: CSPRNG без seed/детерминированного режима; алфавит
  `randomString` — байтовый; при отказе OS-источника ошибка, без fallback;
  нет `randomFloat64`, UUID и shuffle.
- Числовые типы: нет неявных преобразований между переменными (только
  литералы в ожидаемом типе); `int128`/`uint128` требуют `__int128`
  (GCC/Clang x86_64; MSVC/32-bit нет); `float32` — C `float`, но `%` для
  вещественных и float-формат/`parse`/JSON не поддержаны; overflow
  fixed-арифметики не проверяется.
- `distinct`: только scalar-базы; нет арифметики, методов/операторов,
  owning-баз (`string`/`object`/`Seq`); `hash` — только база ≤64 бит.
- JSON: нет float/map/enum/union, custom names/skip/default/rename,
  JSON tree/streaming/pretty.
- FFI: нет variadic, const-типов, автоматического layout C-структур; callbacks
  поддержаны как function values без замыканий (контекст — явный `pointer`);
  `int` — int64; `{.stdcall.}` есть, но действует только на 32-битном Windows,
  где соглашение вызова реально различается (на x64/POSIX макрос пуст, а
  смешивать его с `{.cdecl.}` нельзя — `E-CALLCONV`). `{.dynlib.}` (x64, C ABI)
  резолвит символ
  лениво и паникует при отсутствии библиотеки/символа, прагма-библиотеки не
  выгружаются; кандидаты имён фиксированы (см. §10).
- `core/dynlib`: `Library` закрывается только явным `destroy()`; сообщение
  `libraryError` — per-thread и валидно до следующего вызова загрузчика;
  копировать `Library` нельзя.
- SQLite: нужен системный runtime (`winsqlite3.dll`/`libsqlite3.so.0`); нет
  callbacks/custom functions/blob API; `exec` — один statement.
- Debug-аллокатор использует lock для live/freed, но общая конкурентная
  дисциплина владения не проверяется; `arena/fixed/stack` не потокобезопасны.
- Runtime-гранулярность — файловая; внутри `cvnrt_fiber.c`/`net`/`json`/
  `channel` остаются function sections/GC, без дробления static state.

## 14. Исходные документы

- [DESIGN.md](DESIGN.md) — дизайн, типы, ABI, ограничения.
- [MVP.md](MVP.md) — поддерживаемое подмножество и примеры.
- [BUILD.md](BUILD.md) — C-единицы, runtime, кэш, очистка, `--emit-c`.
- [MEMORY.md](MEMORY.md) — аллокаторы и время жизни.
- [DESTROY.md](DESTROY.md) — unified destroy и custom destructor.
- [FFI.md](FFI.md) — importc, var-параметры, C-строки, link.
- [JSON.md](JSON.md) — derive/encode/decode.
- [HTTP.md](HTTP.md) — HTTP/1.1, router, лимиты.
- [SQLITE.md](SQLITE.md) — SQLite binding.
