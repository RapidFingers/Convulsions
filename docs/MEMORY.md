# Аллокаторы и время жизни

`cvn build`/`cvn run` по умолчанию собирают **debug**:
`-O0 -g3 -DCVN_DEBUG_ALLOC=1`, `cAllocator()` становится глобальным
debug-аллокатором, утечки печатаются на exit, код возврата 3.

`--release` — `-O2 -DNDEBUG`, без debug tracking и leak report.

Аллокатор выбирается по времени жизни данных, а не по месту вызова.
Неявного «аллокатора текущей задачи» нет.

| Данные | Аллокатор |
|---|---|
| глобальные, межзадачные, результат `spawn` | `cAllocator()` |
| соединение, запрос, пакет | `arenaAllocator(cAllocator(), chunk)` |
| временные LIFO | `stackAllocator` |
| ограниченный буфер | `fixedAllocator` |
| отладка утечек | `initDebug(backing)` |

## cAllocator

Обычный heap. Освобождение — `deinit`/`free`/`destroy`. Подходит для данных,
которые переживают fiber/task или передаются между ними.

## arenaAllocator

```conv
proc handleConn(c: Socket): !void =
  let a = arenaAllocator(cAllocator(), 16 * 1024)
  defer: a.deinit()

  var conn = try newHttpConn(a, c, defaultHttpConfig())
  defer: conn.deinit()
  ...
```

- `free` внутри arena игнорируется; память возвращается только
  `a.deinit()`/`arenaReset`.
- `conn.deinit()` освобождает логически (закрывает сокет, обнуляет поля),
  но физически память соединения вернёт `a.deinit()`.
- `defer` — LIFO: `conn.deinit()` выполнится раньше `a.deinit()`.
- Нельзя использовать `conn` после `a.deinit()`.
- Arena не потокобезопасна.

## fixedAllocator / stackAllocator

- `fixedAllocator` — один буфер, свободного места нет после исчерпания.
- `stackAllocator` — только LIFO; `free` не в порядке стека — fatal.
- Для `HttpConn`/`Seq` с ростом обычно не подходят.

## debugAllocator

```conv
let dbg = initDebug(cAllocator())
defer: dbg.deinit()
```

- redzone, double free, wrong size, утечки;
- теги type/file:line для объектов;
- `debugReport`, `debugFailOnLeak`;
- `dbg.deinit()` до освобождения backing-аллокатора.

Если debug обёрнут вокруг arena:

```conv
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: a.deinit()
let dbg = initDebug(a)
defer: dbg.deinit()
```

`dbg.deinit()` должен выполниться раньше `a.deinit()` (LIFO).

## Миграция

```conv
// было
let a = taskAllocator()

// глобально / межзадачно
let a = cAllocator()

// соединение / запрос
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: a.deinit()
```

`taskAllocator` удалён в 0.22.0: он возвращал `cAllocator`, но создавал
ложное впечатление task-local времени жизни.
