# SQLite

`core/sqlite` — тонкий binding без `sqlite3.h` и `-lsqlite3` на этапе сборки.

## Runtime

Используется системный SQLite:

- Windows: `winsqlite3.dll` из `System32` (Windows 10+);
- Linux: `libsqlite3.so.0` (fallback `libsqlite3.so`);
- macOS: `libsqlite3.dylib`.

`runtime/cvnrt_sqlite.c` загружает библиотеку через `LoadLibrary`/`dlopen` и
предоставляет используемые символы `sqlite3_*`. Если runtime не найден:

- `openDb` возвращает `error.Invalid`;
- `errmsg` возвращает `"sqlite3 runtime not found"`;
- линковка программы проходит.

Не нужны `sqlite3.h`, `libsqlite3-dev`/MSYS2 sqlite3 package и
`--ldflags="-lsqlite3"`.

## Пример

```conv
import core/sqlite
import core/mem
import core/string

let a = cAllocator()
var db = try openDb(a, ":memory:")
defer: db.destroy()

try exec(db, "CREATE TABLE users(id INTEGER, name TEXT)")
var ins = try prepare(db, "INSERT INTO users VALUES(?, ?)")
defer: ins.destroy()
try ins.bindInt(1, 1)
try ins.bindText(2, "Alice")
assert(try ins.step() == sqliteDone())

var q = try prepare(db, "SELECT id, name FROM users")
defer: q.destroy()
while (try q.step()) == sqliteRow():
  let name = try q.columnText(1)
  println(name)
  name.destroy()
```

## API

- `openDb(a, path)`, `Db.destroy()`, `errmsg`.
- `prepare`, `Statement.destroy`, `reset`, `clearBindings`.
- `bindInt`, `bindNull`, `bindText`.
- `step` → `sqliteRow()`/`sqliteDone()`.
- `columnInt`, `columnText`, `columnType`, `columnCount`.
- `changes`, `lastInsertRowid`, `busyTimeout`, `exec`.

`bindText` копирует строку (`SQLITE_TRANSIENT`), поэтому временные `string`
безопасны.

## Ограничения

- Нет callbacks, custom SQL functions, blob API, расширений.
- Транзакции — вручную через `exec("BEGIN")`/`COMMIT`; привязки к фибере нет.
- Файловые пути — UTF-8; winsqlite3 использует UTF-8 API.
- Системный SQLite может быть старой версии; используется стабильный
  API-подмножество.
