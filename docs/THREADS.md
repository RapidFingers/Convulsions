# Режим threads: ручные ОС-потоки

`{.threads: threads.}` — режим без fiber-исполнителя. Программу и библиотеку
можно собрать без планировщика: потоки создаёт ОС, синхронизация — только
примитивами ОС из `core/threads/sync`, а разделяемая память защищается вручную.
Нужен там, где планировщик мешает или нежелателен: маленькие утилиты,
плагины/`DLL`, обёртки вокруг блокирующего C-API.

Модули: `core/threads/thread` (потоки) и `core/threads/sync` (Mutex, CondVar, Once,
Semaphore) — они лежат в `stdlib/core/threads/`. Остальные модули, доступные
threads-программе, — общие (`stdlib/core/*.conv`), включая синхронный `core/file`;
fiber-модули (`stdlib/core/fiber/*.conv`) в threads недоступны. Руководство по
fiber-модели и доменам — `docs/LANGUAGE.md` §9.

---

## 1. Режим программы и «общие» модули

Режим задаёт **входной модуль** своей прагмой:

```conv
{.profile: system.}
{.threads: threads.}
```

- Модуль **без** `{.threads.}` — общий: его можно импортировать и из
  `fiber`, и из `threads`. Общие модули не используют `spawn`/`await`/
  каналы/парковку.
- Модуль с **явной** прагмой обязан совпадать с режимом программы, иначе
  `E-THREADS-CONFLICT`. Так fiber-модули закрыты для threads-программы, а
  `core/threads/*` — для fiber-программы.
- `tasks` и `off` не реализованы: `E-THREADS-UNSUPPORTED`.

| Что делаете | Код ошибки |
|---|---|
| `spawn` в threads-программе | `E-SPAWN-THREADS` |
| `await` в threads-программе | `E-AWAIT-THREADS` |
| `discard spawn …` (тоже `spawn`) | `E-SPAWN-THREADS` |
| `{.pool.}` / `{.poolsize.}` на модуле или процедуре | `E-POOL-THREADS` |
| импорт `core/fiber/concurrency`, `core/fiber/sync`, `core/fiber/net`, `core/fiber/http`, `core/fiber/router`, `core/fiber/signals`, `core/fiber/tls`, `core/fiber/asyncfile` | `E-THREADS-CONFLICT` |
| импорт `core/threads/thread` или `core/threads/sync` из fiber-программы | `E-THREADS-CONFLICT` |
| `{.threads: tasks.}` / `{.threads: off.}` | `E-THREADS-UNSUPPORTED` |

Разрешено: все общие модули — `core/mem`, `core/string`, `core/seq`,
`core/slice`, `core/table`, `core/option`, `core/iter`, `core/fmt`,
`core/json`, `core/base64`, `core/crypto`, `core/regex`, `core/random`,
`core/atomic`, `core/time`, `core/log`, `core/fs`, `core/console`, `core/io`, `core/args`,
`core/panic`, `core/html`, `core/mime`, `core/query`, `core/file`,
`core/sqlite`. Асинхронный файл (`openFileAsync`) живёт в fiber-модуле
`core/fiber/asyncfile`, поэтому в threads-программе его нет — используйте
синхронные `openFile`/`readIntoFile`/`writeFile`.

## 2. Модель

- Поток создаёт ОС (`pthread_create` / `CreateThread`). Планировщика,
  парковки, event loop, каналов и пулов нет: блокирующий вызов блокирует
  только свой поток.
- Serial lane, который в `fiber` делает общий изменяемый state
  безопасным без `Mutex`, здесь **не работает**: любой разделяемый счётчик
  защищайте мьютексом или атомиком (`core/atomic`).
- Аллокаторы: `cAllocator()` потокобезопасен — им можно пользоваться из
  любого потока. `arena`/`fixed`/`stack` — **не** потокобезопасны: создавайте
  и используйте их в одном потоке. В debug-сборке их pool-проверки в threads
  скомпилированы out (`CVN_THREADS_RUNTIME`), поэтому нарушение — контракт, а не
  диагностика.
- Аллокатор хендла потока обязан пережить поток: запись освобождает тот, кто
  отпустил последнюю ссылку (хендл или рабочий поток).
- `cvn_rt_init()` вызывает сгенерированный `main`; в библиотеке его вызывает
  `cvn_plugin_init` (см. §6). `defer` и деструкторы работают как обычно, пока
  нет паники.

## 3. API

### `core/threads/thread`

```conv
type
  ThreadBody* = proc (ctx: pointer): !void

  Thread* = object
    state: pointer            # приватное

proc start*(a: Allocator, body: ThreadBody, ctx: pointer,
            stackBytes: int): !Thread
proc join*(t: Thread): !void
proc detach*(t: Thread): void
proc sleepMs*(ms: int): void
proc selfId*(): int64
```

- Тело — top-level процедура ровно типа `proc (ctx: pointer): !void`
  (function values в языке только для `!void`, замыканий нет).
- Контекст: `ptr T` приводится к `pointer` неявно **только в аргументах
  вызова**; внутри тела — `ptrCast[T](ctx)`. Без контекста передавайте
  `nullPointer()`.
- `stackBytes <= 0` — стек ОС по умолчанию; слишком маленькое значение
  клампится к минимуму платформы.
- Хендл **линеен**: ровно один `join` либо `detach`. Деструктора у `Thread`
  нет, копирование хендла и повторный/перекрёстный вызов — UB. `join` после
  `detach` даёт `error.Invalid`, пока запись жива.
- `join` возвращает ошибку тела (включая `error.Panic`) и освобождает хендл.
  `detach` освобождает хендл сразу: результат некому вернуть.

### `core/threads/sync`

```conv
type
  Mutex* = object
    state: pointer
  CondVar* = object
    state: pointer
  Once* = object
    state: pointer
  Semaphore* = object
    state: pointer

  OnceBody* = proc (ctx: pointer): !void

proc mutexNew*(a: Allocator): !Mutex
proc mutexLock*(m: Mutex): !void
proc mutexUnlock*(m: Mutex): !void
proc mutexTryLock*(m: Mutex): bool

proc condNew*(a: Allocator): !CondVar
proc condWait*(c: CondVar, m: Mutex): !void
proc condTimedWait*(c: CondVar, m: Mutex, ms: int): !void
proc condSignal*(c: CondVar): void
proc condBroadcast*(c: CondVar): void

proc onceNew*(a: Allocator): !Once
proc onceCall*(o: Once, body: OnceBody, ctx: pointer): !void

proc semNew*(a: Allocator, initial: int): !Semaphore
proc semWait*(s: Semaphore): !void
proc semTimedWait*(s: Semaphore, ms: int): !void
proc semTryWait*(s: Semaphore): bool
proc semPost*(s: Semaphore): void
proc semCount*(s: Semaphore): int
```

- Деструкторы (`{.destructor.}`) освобождают состояние ровно один раз:
  повторный `destroy()` — ошибка (в отладочной сборке процесс завершается
  кодом 3), освобождать объект раньше потоков, которые им пользуются, — нет.
- `mutexTryLock` — `false`, если замок занят (`true` — замок ваш, его нужно
  отпустить). `Mutex` поверх `SRWLOCK` **не рекурсивен**: повторный `lock`
  из того же потока на Windows зависнет, POSIX-ветка вернёт ошибку.
- `condWait`/`condTimedWait` вызываются только под удерживаемым `Mutex`.
  `condTimedWait(…, ms)` истекает в `error.Timeout` (`ms < 0` — ждать
  бесконечно).
- `onceCall` исполняет тело ровно один раз на все вызовы; остальные ждут его
  результата и получают тот же код ошибки (включая `error.Panic`).
- `semTryWait` — `false`, если счётчик нулевой. `semCount` — текущее
  значение.
- Ошибки, требующие `try`/`catch:`: `lock`/`unlock` (редкие платформенные),
  `condWait`/`condTimedWait`, `onceCall`, `semWait`/`semTimedWait`.

## 4. Паника

- **`join`**: паника тела возвращается как `error.Panic`; текст паники
  переносится в поток-джойнер, поэтому `panicMessage(a)` даёт его там.
  Прежний текст в TLS джойнера перезаписывается.
- **`detach`**: паника печатается в stderr строкой
  `panic in detached thread: <текст>` и не убивает процесс. Результат
  такого потока никому не возвращается.
- Паника в `main` — как и раньше: сообщение и код 2 (без `recover`).
- `defer` и деструкторы внутри тела при панике **не выполняются** (longjmp):
  держите очистку снаружи, в вызывающем коде.
- `onceCall`: паника внутри once-тела возвращается всем вызывающим, а текст
  доступен каждому в его `panicMessage`.

```conv
proc boom(ctx: pointer): !void =
  discard ctx
  panic("os-boom")

proc main(): !void =
  let a = cAllocator()
  let t = try start(a, boom, nullPointer(), 0)
  join(t) catch:
    error.Panic =>
      let msg = try panicMessage(a)
      defer: msg.destroy()
      assert(equal(msg, "os-boom"))
    else => propagate
  try println("os-panic-ok")
```

## 5. Примеры

Фрагменты ниже опускают прагмы и импорты (`core/mem`, `core/threads/thread`,
`core/threads/sync`); полные запускаемые программы — `examples/threads.conv`
(счётчик), `examples/threads_sync.conv` (`Mutex`/`CondVar`/`Once`) и
`examples/threads_panic.conv` (атомики, паника из `join`, `detach`+семафор).

### Счётчик под мьютексом

```conv
type
  Shared = object
    m: Mutex
    n: int64

proc worker(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  var i = 0
  while i < 1000:
    try mutexLock(env.m)
    env.n = env.n + 1
    try mutexUnlock(env.m)
    i = i + 1

proc main(): !void =
  let a = cAllocator()
  let env = try a.create(Shared)
  defer: a.free(env)
  env.m = try mutexNew(a)
  env.n = 0
  let t1 = try start(a, worker, env, 0)
  let t2 = try start(a, worker, env, 0)
  try join(t1)
  try join(t2)
  assert(env.n == 2000)
  env.m.destroy()
  try println("os-threads-ok")
```

Полный запускаемый вариант — `examples/threads.conv`.

### `detach` + семафор

```conv
type
  Shared = object
    s: Semaphore

proc worker(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  semPost(env.s)

proc main(): !void =
  let a = cAllocator()
  let env = try a.create(Shared)
  defer: a.free(env)
  env.s = try semNew(a, 0)
  detach(try start(a, worker, env, 0))
  try semTimedWait(env.s, 2000)     # error.Timeout, если поток не ответил
  env.s.destroy()
  try println("os-detach-ok")
```

Полный вариант с атомарным счётчиком — `examples/threads_panic.conv`.

### `once`: тело ровно один раз

```conv
type
  Shared = object
    o: Once
    runs: int

proc onceBody(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  env.runs = env.runs + 1

proc worker(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  try onceCall(env.o, onceBody, env)

proc main(): !void =
  let a = cAllocator()
  let env = try a.create(Shared)
  defer: a.free(env)
  env.o = try onceNew(a)
  env.runs = 0
  let t1 = try start(a, worker, env, 0)
  let t2 = try start(a, worker, env, 0)
  try join(t1)
  try join(t2)
  assert(env.runs == 1)
  env.o.destroy()
  try println("os-once-ok")
```

Полный вариант (очередь на `Mutex`+`CondVar` и `Once`) —
`examples/threads_sync.conv`.

### CondVar: ожидание флага

```conv
type
  Shared = object
    m: Mutex
    c: CondVar
    ready: bool

proc worker(ctx: pointer): !void =
  let env = ptrCast[Shared](ctx)
  try mutexLock(env.m)
  while not env.ready:
    try condWait(env.c, env.m)
  try mutexUnlock(env.m)

proc main(): !void =
  let a = cAllocator()
  let env = try a.create(Shared)
  defer: a.free(env)
  env.m = try mutexNew(a)
  env.c = try condNew(a)
  env.ready = false
  let t = try start(a, worker, env, 0)
  try mutexLock(env.m)
  env.ready = true
  condSignal(env.c)
  try mutexUnlock(env.m)
  try join(t)
  env.c.destroy()
  env.m.destroy()
  try println("os-cond-ok")
```

Полный вариант — `examples/threads_sync.conv`.

## 6. Плагин в DLL/.so

Пример целиком — `examples/threads_dll/`: `plugin.conv` (threads-библиотека),
`bridge.c` (граница ABI), `host.c` (C-хост), `build.ps1`/`build.sh`.

`main` библиотеке не нужен: `cvn build --lib` собирает разделяемую библиотеку
без точки входа, а точками входа ABI становятся экспортируемые (`*`)
процедуры входного модуля. Их C-имена — `cvn_m_<module>_<proc>`; модуль
считается от текущего каталога, поэтому собирайте из каталога примера
(`examples/threads_dll` → `cvn_m_plugin_pluginRun`).

Одна команда делает всё: `--extra-c` подмешивает C-код моста в ту же линковку,
а runtime-юниты, `-DCVN_THREADS_RUNTIME`, `-shared` (и `-fPIC`,
`-fvisibility=hidden` на POSIX) компилятор выбирает и добавляет сам.

```console
$ cd examples/threads_dll
$ ../../bin/cvn build plugin.conv --lib --extra-c=bridge.c -o build/plugin.dll --release
$ gcc -std=c11 -O2 -o build/host.exe host.c
$ build/host.exe build/plugin.dll
plugin-dll-ok
```

На POSIX — то же с `-o build/plugin.so`; если `-o` не задан, результат
собирается в `build/<имя>` с суффиксом по хосту (`.dll`/`.so`/`.dylib`).
`--emit-c=DIR` дополнительно сохраняет сгенерированный C — `main.c` в нём уже
не появляется.

Граница ABI — только два экспорта:

```c
CVN_PLUGIN_EXPORT int cvn_plugin_init(void);  /* cvn_rt_init() один раз */
CVN_PLUGIN_EXPORT int cvn_plugin_run(void);   /* вызов плагина          */
```

Внутри `cvn_plugin_run` сгенерированная функция вызывается через
`cvn_recover_call`, чтобы паника плагина вернулась кодом, а не уронила хост.

Правила границы:

- **CRT и тулчейн.** Хост и библиотека собираются одним компилятором и одним
  CRT (mingw-w64; на Linux — та же glibc). Смешивать `msvcrt`/`ucrt` или
  разные `-m`-ABI нельзя: `FILE*`, `malloc` и `stdout` окажутся разными.
- **Символы.** На POSIX всё компилируется с `-fvisibility=hidden`, наружу
  торчат только помеченные `default`. На Windows экспортируются только
  `__declspec(dllexport)`. Не рассчитывайте на сгенерированные
  `cvn_m_plugin_*` извне библиотеки — это внутренние имена.
- **Инициализация.** `cvn_rt_init()` — в `cvn_plugin_init`, до первого
  вызова плагина. `cvn_exec_run` в плагине отсутствует: исполнителя нет.
- **Выгрузка.** `FreeLibrary`/`dlclose` — только после `join` всех потоков
  плагина; иначе код выгруженной библиотеки продолжит исполняться.
- **Память и паника.** Память, выделенная плагином, освобождается плагином
  тем же аллокатором. Паника ловится внутри библиотеки (`cvn_recover_call`).
- **`main` не нужен.** `--lib` не требует точки входа: `main.c` не
  генерируется, а корнями кодогенерации служат экспорты входного модуля.
  Если `main` в модуле всё же есть, он становится обычной процедурой.
- **Только threads.** Библиотека не поднимает исполнитель, поэтому `--lib` в
  fiber-режиме отклоняется (`E-LIB-THREADS`): `cvn_exec_run` некому вызвать.

## 7. Ограничения

- Нет cancellation, пула потоков, async I/O, thread-local storage API и
  TLS поверх raw-сокетов (`core/fiber/tls` — fiber-модуль).
- `join`/`detach` — ровно один раз на хендл; `Thread` нельзя копировать и
  хранить после `join`/`detach`.
- `println` из нескольких потоков может перемежать вывод: строка не
  гарантирована как единый `write`.
- `SRWLOCK` (Windows) не рекурсивен; на POSIX рекурсивность тоже не
  обещается.
- Освобождать синхронизационный объект или аллокатор раньше потоков,
  которые им пользуются, нельзя — это гонка/UB.
- Нет диагностики утечек хендлов: забытый `join`/`detach` оставляет запись
  потока и его ресурсы до конца процесса.
- `--fiber-workers`/`--fiber-loop-workers`/`--stack-size` в threads не используются (компилятор
  предупреждает).

## 8. Миграция с `kernel`

Профиль `kernel` переименован в `system` жёстко, без обратного alias:

- `{.profile: kernel.}` → `E-PROFILE-CONFLICT` с подсказкой «профиль kernel
  переименован в system»; на диске — `{.profile: system.}` (можно не писать:
  это значение по умолчанию).
- `--profile=kernel` отклоняется, `--profile=system` работает.
- `when defined(kernel)` больше не срабатывает: встроенный define называется
  `system` (см. `docs/LANGUAGE.md` §4.1).
- `kernel32` (WinAPI) в коде и импортах не затронут.

```console
$ grep -rn 'profile: kernel' .
$ bin/cvn build app.conv --profile=kernel
error: E-PROFILE-CONFLICT: профиль kernel переименован в system
```

## 9. Миграция с `raw`

Режим `raw` переименован в `threads` жёстко, без обратного alias:

- `{.threads: raw.}` → `E-THREADS-MODE` с подсказкой «режим raw переименован
  в threads»; на диске — `{.threads: threads.}`.
- Импорты `core/raw/thread` и `core/raw/sync` → `core/threads/thread` и
  `core/threads/sync`.
- Коды `E-SPAWN-RAW`/`E-AWAIT-RAW`/`E-POOL-RAW` →
  `E-SPAWN-THREADS`/`E-AWAIT-THREADS`/`E-POOL-THREADS`.
- `CVN_THREADS_RAW` → `CVN_THREADS_OS`, `CVN_RAW_RUNTIME` →
  `CVN_THREADS_RUNTIME`; C-юнит `cvnrt_rawsync.c` →
  `cvnrt_thread_sync.c`.

```console
$ grep -rn 'threads: raw' .
$ bin/cvn build app.conv
error: E-THREADS-MODE: режим raw переименован в threads
```
