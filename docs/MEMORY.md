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
  defer: arenaDeinit(a)

  var conn = try newHttpConn(a, c, defaultHttpConfig())
  defer: deinitHttpConn(conn)
  ...
```

- `free` внутри arena игнорируется; память возвращается только
  `arenaDeinit`/`arenaReset`.
- `deinitHttpConn` освобождает логически (закрывает сокет, обнуляет поля),
  но физически память соединения вернёт `arenaDeinit`.
- `defer` — LIFO: `deinitHttpConn` выполнится раньше `arenaDeinit`.
- Нельзя использовать `conn` после `arenaDeinit`.
- Arena не потокобезопасна.

## fixedAllocator / stackAllocator

- `fixedAllocator` — один буфер, свободного места нет после исчерпания.
- `stackAllocator` — только LIFO; `free` не в порядке стека — fatal.
- Для `HttpConn`/`Seq` с ростом обычно не подходят.

## debugAllocator

```conv
let dbg = initDebug(cAllocator())
defer: debugDeinit(dbg)
```

- redzone, double free, wrong size, утечки;
- теги type/file:line для объектов;
- `debugReport`, `debugFailOnLeak`;
- `debugDeinit` до освобождения backing-аллокатора.

Если debug обёрнут вокруг arena:

```conv
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: arenaDeinit(a)
let dbg = initDebug(a)
defer: debugDeinit(dbg)
```

`debugDeinit` должен выполниться раньше `arenaDeinit` (LIFO).

## Миграция

```conv
// было
let a = taskAllocator()

// глобально / межзадачно
let a = cAllocator()

// соединение / запрос
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: arenaDeinit(a)
```

`taskAllocator` удалён в 0.22.0: он возвращал `cAllocator`, но создавал
ложное впечатление task-local времени жизни.
