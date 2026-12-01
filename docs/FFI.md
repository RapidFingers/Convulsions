# FFI в Convulsions

`kernel`-профиль вызывает C-функции напрямую через `{.importc.}`. Это не
автоматический binding-generator, а минимальный C-interop.

## Объявление

```conv
proc strlen(s: pointer): int
  {.importc: "strlen", header: "<string.h>", cdecl.}
```

- `importc` — имя C-символа;
- `header` — C-header, который попадёт в общий `cvn_types.h`
  (`cvn_program.h` его агрегирует);
- `cdecl` — C ABI;
- тело запрещено.

## Типы

- `int` ↔ C `int`/`long long` в вызовах (по прототипу из header);
- `bool`, `char`, `ptr T`, `pointer`;
- opaque-типы:

```conv
type
  Sqlite* {.importc: "sqlite3", header: "<sqlite3.h>".} = object
```

- `ptr Sqlite` — указатель на opaque-тип;
- поля opaque-типа недоступны.

## var-параметры

`var`-параметр передаёт адрес. Работает и для указателей:

```conv
proc sqlite3_open(filename: pointer, db: var ptr Sqlite): int
  {.importc: "sqlite3_open", header: "<sqlite3.h>", cdecl.}

var h: ptr Sqlite = ptrCast[Sqlite](nullPointer())
let rc = sqlite3_open(toCString(path), h)
```

`var ptr T` — это C `T**` для out-параметров.

## Null

```conv
let p = nullPointer()               # void*
let s = ptrCast[char](nullPointer())
assert(isNull(p))
```

`isNull` — builtin для `pointer`/`ptr T`.

## Ошибки из FFI

```conv
return fail[Db](3)
```

`fail[T](code)` создаёт `!T` с кодом ошибки; для `!void`:

```conv
try fail[void](3)
```

`sqlite`/bindings используют это вместо возврата сырого кода.

## C-строки

```conv
proc toCString*(s: string): pointer
proc fromCString*(a: Allocator, p: pointer): !string
proc fromCStringLen*(a: Allocator, p: pointer, n: int): !string
```

- `toCString` — zero-copy; строка должна жить до конца C-вызова;
- `fromCString` — копирует до NUL;
- `fromCStringLen` — копирует ровно `n` байт.

## Include и link

```conv
{.header: "<sqlite3.h>".}
{.link: "sqlite3".}
```

```console
$ bin/cvn build app.conv --cflags="-IC:/sqlite" \
    --ldflags="-LC:/sqlite -lsqlite3"
```

- `{.link.}` добавляет `-l<name>`;
- `--cflags` — include/defines;
- `--ldflags` — raw linker-флаги после runtime.

## Ограничения

- Нет C-callback-ов: сигнатуры `int (*)(...)`, `void (*)(...)` нельзя
  передать как Convulsions-функции.
- Нет variadic C-функций.
- Нет `const`-типов; предупреждения о qualifier-ах подавлены для FFI.
- Нет C-структур с layout; только opaque и указатели.
- C `int` представлен `int64_t` в языке; ABI вызова соответствует
  прототипу header, но callback-сигнатуры с точным `int` не поддержаны.
- `var`-параметр типа `pointer` может требовать C-header с `void**`;
  для SQLite tail используется `pointer` (null).
