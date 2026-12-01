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

Обычный heap. Освобождение значений — `destroy()`, выделений — `a.free(p)`,
сырых байтов — `freeBytes`. Подходит для данных,
которые переживают fiber/task или передаются между ними.

## seq[ptr T]

`ptr` сам по себе невладеющий. `Seq[ptr T]`, где `T` — object, владеет
элементами: `xs.destroy()` вызывает `p[].destroy()` для каждого элемента,
затем освобождает элементы и backing. Элементы должны быть созданы тем же
аллокатором, который хранится в seq; для заимствованных указателей
используйте `Slice[ptr T]` или обычное поле `ptr`.

```conv
var xs = try newSeq[ptr Node](a, 0)
defer: xs.destroy()
```

`a.free(p)` освобождает только выделение и не вызывает `p[].destroy()`.

## arenaAllocator

```conv
proc handleConn(c: Socket): !void =
  let a = arenaAllocator(cAllocator(), 16 * 1024)
  defer: a.destroy()

  var conn = try newHttpConn(a, c, defaultHttpConfig())
  defer: conn.destroy()
  ...
```

- `free` внутри arena игнорируется; память возвращается только
  `a.destroy()`/`arenaReset`.
- `conn.destroy()` освобождает логически (закрывает сокет, обнуляет поля),
  но физически память соединения вернёт `a.destroy()`.
- `defer` — LIFO: `conn.destroy()` выполнится раньше `a.destroy()`.
- Нельзя использовать `conn` после `a.destroy()`.
- Arena не потокобезопасна.

## fixedAllocator / stackAllocator

- `fixedAllocator` — один буфер, свободного места нет после исчерпания.
- `stackAllocator` — только LIFO; `free` не в порядке стека — fatal.
- Для `HttpConn`/`Seq` с ростом обычно не подходят.

## debugAllocator

```conv
let dbg = initDebug(cAllocator())
defer: dbg.destroy()
```

- redzone, double free, wrong size, утечки;
- теги type/file:line для объектов;
- `debugReport`, `debugFailOnLeak`;
- `dbg.destroy()` до освобождения backing-аллокатора.

Если debug обёрнут вокруг arena:

```conv
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: a.destroy()
let dbg = initDebug(a)
defer: dbg.destroy()
```

`dbg.destroy()` должен выполниться раньше `a.destroy()` (LIFO).

## Миграция

```conv
// было
let a = taskAllocator()

// глобально / межзадачно
let a = cAllocator()

// соединение / запрос
let a = arenaAllocator(cAllocator(), 16 * 1024)
defer: a.destroy()
```

`taskAllocator` удалён в 0.22.0: он возвращал `cAllocator`, но создавал
ложное впечатление task-local времени жизни.
