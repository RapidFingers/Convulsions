# SQLite binding

`core/sqlite` — тонкий binding над системной `sqlite3`.

## Требования

- `sqlite3.h`;
- `sqlite3` library/import lib;
- include/lib через `--cflags`/`--ldflags`.

```console
$ bin/cvn build examples/sqlite.conv \
    --cflags="-IC:/sqlite" \
    --ldflags="-LC:/sqlite -lsqlite3"
```

На Linux/macOS с системным SQLite достаточно `--ldflags="-lsqlite3"`.

## API

```conv
import core/sqlite
import core/mem
import core/string

proc main(): !void =
  let a = cAllocator()
  var db = try openDb(a, "app.db")
  defer: db.destroy()

  try exec(db, "CREATE TABLE users(id INTEGER, name TEXT)")

  var ins = try prepare(db, "INSERT INTO users VALUES(?, ?)")
  defer: ins.destroy()
  try ins.bindInt(1, 1)
  try ins.bindText(2, "Alice")
  let rc = try ins.step()
  assert(rc == sqliteDone())
  try ins.reset()

  var q = try prepare(db, "SELECT id, name FROM users")
  defer: q.destroy()
  while true:
    let rc = try q.step()
    if rc == sqliteDone():
      break
    if rc == sqliteRow():
      let name = try q.columnText(1)
      try println(name)
      name.destroy()
```

## Владение

- `openDb`/`prepare` возвращают владеющие `Db`/`Statement`.
- `db.destroy()` закрывает handle; при живых statement-ах SQLite может вернуть
  `BUSY`.
- `stmt.destroy()` вызывает `sqlite3_finalize` и освобождает owned-копии.
- `bindText` копирует строку в `Statement.owned`, поэтому SQLite
  (`SQLITE_STATIC`) не держит указатель на вызывающий объект.
- `reset`/`clearBindings` освобождают owned-копии.
- `columnText` копирует в переданный allocator; вызывающий делает `destroy`.
- `Statement` нельзя копировать.

## Ошибки

- `openDb`, `prepare`, `step`, `bind*` возвращают `!T`; при ошибке —
  `error.Invalid` (код 3).
- `errmsg(db, a)` возвращает текст последней ошибки.
- `openDb` при ошибке закрывает handle; `lastError` недоступен без handle.
- `step` возвращает `sqliteRow()`/`sqliteDone()`, иначе ошибка.

## Ограничения

- `exec` выполняет **один** SQL-запрос; multi-statement tail не поддержан.
- Нет `sqlite3_exec` callback.
- Нет custom functions/collations.
- Нет `SQLITE_TRANSIENT`; bindText использует owned static strings.
- Нет blob API и `column_blob`.
- Нет async, pool, ORM.
- `columnText` для NULL возвращает пустую строку; используйте
  `columnType`.
- Нет prepared statement cache/transactions wrapper.
