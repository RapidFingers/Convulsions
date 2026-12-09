# План: raw-режим потоков и переименование профиля `kernel`  `system`

## 0. Цель и критерии успеха

**Цель.** Реализовать в Convulsions режим `{.threads: raw.}` — ручные ОС-потоки без fiber-исполнителя, с минимальным рантайм-слоем и двумя модулями стдлиба, чтобы raw-программы и raw-динамические библиотеки собирались без планировщика. Одновременно переименовать профиль `kernel` в `system` во всём репозитории.

**Критерии успеха.**
1. `bin/cvn run examples/raw_threads.conv` собирается и печатает `raw-threads-ok`; счётчик, изменяемый двумя потоками под мьютексом, равен ожидаемому.
2. В raw-программе `spawn`, `await`, `{.pool.}`, `{.poolsize.}` дают соответственно `E-SPAWN-RAW`, `E-AWAIT-RAW`, `E-POOL-RAW`; импорт fiber-модуля — `E-THREADS-CONFLICT`.
3. Raw-сборка не линкует `cvnrt_fiber.c` и `cvn_task_*` (проверяется по `--verbose` и по символам).
4. Паника в теле потока возвращается из `join` как `error.Panic`; `panicMessage()` в потоке-джойнере даёт текст; паника в отсоединённом потоке печатается и не убивает процесс.
5. `nimble test` проходит; C-юниты `test_thread.c`/`test_rawsync.c` проходят на Windows и POSIX.
6. Во всём репозитории нет `{.profile: kernel.}`; `--profile=system` работает, `--profile=kernel` отклоняется с подсказкой о переименовании; `kernel32` не затронут.
7. `examples/raw_dll/build.ps1` (и `build.sh`) собирает raw-DLL и C-хост, хост вызывает экспорт из нескольких потоков.

---

## 1. Принятые решения и допущения

| Вопрос | Решение |
|---|---|
| Переименование профиля | Жёсткое: `kernel` больше не принимается. Ошибка `E-PROFILE-CONFLICT` с подсказкой «профиль kernel переименован в system». Обратного alias нет. |
| Режим программы | Определяет **входной модуль**: его явная `{.threads.}`; если её нет — `fiber`. Модуль без прагмы — «общий» и совместим с любым режимом. Явная прагма должна совпадать с режимом программы. |
| Generic `startFn` из docx | Не делаем в MVP: `thunkRun[T]` как значение функции невозможен (`E-GENERIC-VALUE`), а дефолтных параметров в языке нет. API — только `start(a, body, ctx, stackBytes)`. |
| Тело потока | Только `proc(ctx: pointer): !void` (function values в языке поддержаны только для `!void`). Результаты — через разделяемую память. |
| DLL | Новый флаг `--shared` в компилятор **не** добавляем. Делаем документированный рецепт + пример `examples/raw_dll/` со скриптами сборки. |
| Версия | Не бампаем (остаётся 0.30.0); меняются только тексты «kernel MVP»  «system». |
| Коммиты | Не делаем; изменения остаются в рабочем дереве. |
| docx | Не редактируем (входной артефакт). Временный `.tmp_docx_dump.txt` удаляем в конце. |

---

## 2. Этап 0 — переименование профиля `kernel`  `system`

### 2.1. Механика
Одной операцией заменить во всех `*.conv` (examples, bench, projects, stdlib, tests/fixtures, включая вложенные `imod/gmod/cmod/emod/objmod/poolmod`):

```
{.profile: kernel.}    {.profile: system.}
```

Затем точечно:
- `src/cvnc/options.nim`: `targetDefines` добавляет `"system"` вместо `"kernel"`.
- `src/cvn.nim`: default `profile = "system"`; usage `--profile=system`; текст «Only the system profile…»; проверка `opts.profile != "system"`.
- `src/cvnc/modules.nim`: default `profile: "system"`; валидация прагмы: `system` — ок, `user` — прежнее сообщение (v0.8), `kernel` — `E-PROFILE-CONFLICT` + hint «профиль kernel переименован в system», прочее — «неизвестный профиль».
- `src/cvnc/cgen.nim`: 9 комментариев `(kernel MVP)`  `(system profile)`.
- `src/cvn.nim` шапка/usage, `cvn.nimble` description, `runtime/cvnrt.h` шапка.
- `README.md` (3), `docs/ERRORS.md` (12), `docs/LANGUAGE.md` (7), `projects/linkbox/README.md` (1) — включая список встроенных define (`system` вместо `kernel`) и ограничения v0.30.
- `tests/tester.nim`: 8 литералов `profile: "kernel"`  `"system"`; строка фикстуры в `writeFile` и `"{.profile: kernel.}"`  `system`.

**Не трогать:** `kernel32` в `src/cvnc/style.nim`, путь `bin/cvnc`/`bin/cvn.exe` (бинарники пересобираются), `Convulsions_threads_raw_design.docx`.

### 2.2. Диагностика и тесты профиля
- `--profile=kernel`  exit 1, `E-PROFILE-CONFLICT`, hint «профиль kernel переименован в system».
- `--profile=user` — прежнее поведение.
- Новый негатив `tests/fixtures/bad_profile_kernel.conv`: `{.profile: kernel.}`  `E-PROFILE-CONFLICT`.
- Новый позитив `tests/fixtures/when_profile_system.conv`:
  ```
  {.profile: system.}
  import core/io
  proc main(): !void =
    when defined(system):
      try println("system-define-ok")
    else:
      try println("wrong-define")
  ```
  ожидаемый вывод `system-define-ok`.
- Проверка «хвостов»: `Select-String 'kernel'` по репозиторию (исключая `.git`, `build`, `tests/tmp`, docx, dump) должен давать только `kernel32` в `style.nim`.

---

## 3. Этап 1 — компилятор: режим raw

### 3.1. `src/cvnc/threads.nim`
- `threadsImplemented`: `m in {tmFiber, tmRaw}`; комментарий «tasks/off — будущее».
- Остальные функции не меняются.

### 3.2. `src/cvnc/symbols.nim`
`ModuleInfo` получает:
- `threadsExplicit*: bool` — прагма `{.threads.}` реально объявлена в модуле;
- `threadsLine*: int` — строка прагмы для диагностик.

### 3.3. `src/cvnc/modules.nim`
- При разборе `of "threads"`: `m.threads = ...`, `m.threadsExplicit = true`, `m.threadsLine = stmt.line`.
- Default `threadsExplicit = false`, `threads = tmFiber` (значение не используется как «режим общего модуля», только как заглушка).
- Default `profile = "system"`; правила профиля из этапа 0.

### 3.4. `src/cvnc/driver.nim` — правило режима программы
Заменить блок «строгое равенство по всем модулям» (строки ~474–492) на:

```nim
var programThreads = tmFiber
if mods.len > 0:
  var entry: ModuleInfo = nil
  for m in mods:
    if m.isEntry: entry = m
  if entry != nil and entry.threadsExplicit:
    programThreads = entry.threads

  # Нереализованные режимы — до конфликтов, чтобы tasks/off давали свой код.
  for m in mods:
    if m.threadsExplicit and not threadsImplemented(m.threads):
      fail("E-THREADS-UNSUPPORTED", m.file, m.threadsLine, 0,
           "режим потоков '" & threadsModeName(m.threads) & "' ещё не реализован",
           "сейчас поддержаны fiber и raw")

  for m in mods:
    if not m.threadsExplicit: continue
    if m.threads != programThreads:
      fail("E-THREADS-CONFLICT", m.file, m.threadsLine, 0,
           "модуль объявляет режим '" & threadsModeName(m.threads) &
             "', а режим программы — '" & threadsModeName(programThreads) & "'",
           "режим задаёт входной модуль; модули без {.threads.} считаются общими")
```

Дополнительно:
- `opts.threads = programThreads`.
- Если `programThreads == tmRaw` и заданы `fiberWorkers > 0` или `stackKb > 0` — `progress.info("в raw-режиме --fiber-workers/--stack-size не используются")`.
- В `compileArgs`: при `opts.threads == tmRaw` добавить `-DCVN_RAW_RUNTIME=1` (имя **не** `CVN_THREADS_RAW`, чтобы не столкнуться с enum в `cvnrt.h`).
- В `openCache` в namespace-строку добавить `"\0threads=" & (if opts.threads == tmRaw: "raw" else: "fiber")`, иначе raw/fiber объекты рантайма переиспользуют кэш с разными флагами.

### 3.5. `src/cvnc/cgen.nim`
- В `emitMain` после вычисления `usesFiber`: `if prog.opts.threads == tmRaw: usesFiber = false` (защита; spawn/await в raw уже отсечены sema). `multiPool` и так false без пулов.
- Комментарии `(kernel MVP)`  `(system profile)`.

### 3.6. `src/cvnc/sema.nim`
Импортировать `threads`; проверки:
- `of nkSpawn` в начале ветки: если `s.prog.opts.threads == tmRaw` 
  `E-SPAWN-RAW`, «spawn недоступен в {.threads: raw.}», hint «используйте core/raw/thread: start/join».
- `of nkAwait` в начале ветки: `E-AWAIT-RAW`, hint «join у core/raw/thread».
- `declareProc`: если raw и есть `pool`/`poolsize` на процедуре  `E-POOL-RAW` (до остальных проверок пула), «{.pool.} — механизм fiber-исполнителя».
- В `analyze*` до анализа тел: если raw, пройти `modules`; у модуля с `m.poolName.len > 0` 
  `E-POOL-RAW` на `m.file:m.poolLine`, hint «в raw-режиме домены не поддерживаются; синхронизация — core/raw/sync».

### 3.7. Итог по коду компилятора
Ни `lower.nim`, ни `effects/isolation/pools`, ни ABI, ни кодогенерация структур не меняются. `hiSpawn`/`hiAwait` в raw недостижимы.

---

## 4. Этап 2 — рантайм: `cvnrt_thread.c`, `cvnrt_rawsync.c`

### 4.1. Публичный C-API в `runtime/cvnrt.h` (новый блок после fiber)

```c
/* --- Raw threads: без исполнителя, только ОС-примитивы --- */
typedef cvn_error (*cvn_thread_fn)(void *ctx);

cvn_result_ptr cvn_thread_start(cvn_allocator a, cvn_thread_fn fn,
                                void *ctx, int64_t stack_bytes);
cvn_error      cvn_thread_join(void *t);      /* освобождает запись */
void           cvn_thread_detach(void *t);    /* освободит сама */
int64_t        cvn_thread_self_id(void);
void           cvn_thread_sleep_ms(int64_t ms);

cvn_result_ptr cvn_mutex_new(cvn_allocator a);
void           cvn_mutex_free(void *m);
cvn_error      cvn_mutex_lock(void *m);
cvn_error      cvn_mutex_unlock(void *m);
bool           cvn_mutex_trylock(void *m);

cvn_result_ptr cvn_cond_new(cvn_allocator a);
void           cvn_cond_free(void *c);
cvn_error      cvn_cond_wait(void *c, void *m);
cvn_error      cvn_cond_timedwait(void *c, void *m, int64_t ms); /* Timeout */
void           cvn_cond_signal(void *c);
void           cvn_cond_broadcast(void *c);

cvn_result_ptr cvn_once_new(cvn_allocator a);
void           cvn_once_free(void *o);
cvn_error      cvn_once_call(void *o, cvn_thread_fn fn, void *ctx);

cvn_result_ptr cvn_sem_new(cvn_allocator a, int64_t initial);
void           cvn_sem_free(void *s);
cvn_error      cvn_sem_wait(void *s);
cvn_error      cvn_sem_timedwait(void *s, int64_t ms); /* Timeout */
bool           cvn_sem_trywait(void *s);
void           cvn_sem_post(void *s);
int64_t        cvn_sem_count(void *s);
```

### 4.2. `cvnrt_thread.c`
- Запись потока: `fn`, `ctx`, `cvn_allocator a`, `atomic_int refs` (старт 2: хендл + поток), `atomic_int detached`, `cvn_error result`, `char panic_msg[256]`, `int64_t panic_len`, платформенный хендл.
- Стартовый трамплин: `result = cvn_recover_call(fn, ctx)`; при `CVN_ERR_PANIC` скопировать `cvn_last_panic()/len` в запись; если поток отсоединён — напечатать `panic in detached thread: …` в stderr; `release_ref`.
- `join`: проверить null/detached  `CVN_ERR_INVALID`; платформенный join; скопировать `result`; при Panic вызвать **новую** `cvn_panic_set_last(msg, len)` (см. 4.4) в потоке-джойнере; `release_ref`; вернуть код.
- `detach`: атомарно выставить `detached`, платформенный detach, `release_ref`.
- Освобождение записи — по `refs == 0` через сохранённый аллокатор (`a.vtable->free(a.state, t, sizeof *t)`); у последнего освобождающего аллокатор читается до free.
- POSIX: `pthread_create` (+ `pthread_attr_setstacksize` при `stack_bytes > 0`, с клампом к `PTHREAD_STACK_MIN`), `pthread_join`, `pthread_detach`, `nanosleep` в цикле по EINTR, `pthread_self()`  `int64_t`.
- Windows: `CreateThread`/`WaitForSingleObject`/`CloseHandle`, `Sleep`, `GetCurrentThreadId`.
- Ошибки: null/invalid  `CVN_ERR_INVALID`; OOM записи  `CVN_ERR_OOM`; сбой создания потока  `CVN_ERR_TASK` с `payload = errno/GetLastError()`.
- Линейность: второй `join`/`detach` и `join` после `detach` — UB; документируется. Никакого destructor у `Thread`, чтобы не было двойного освобождения.

### 4.3. `cvnrt_rawsync.c`
- Мьютекс: POSIX `pthread_mutex_t`; Windows `SRWLOCK` (не рекурсивный — задокументировать). `trylock` — `pthread_mutex_trylock`/`TryAcquireSRWLockExclusive`; ошибки POSIX маппятся в `CVN_ERR_INVALID`/`CVN_ERR_TASK`.
- Cond: POSIX `pthread_cond_t` + `pthread_cond_timedwait` по `CLOCK_REALTIME` (наносекунды из `ms`), EINTR — пересчёт; Windows `CONDITION_VARIABLE` + `SleepConditionVariableSRW`, `ERROR_TIMEOUT`  `CVN_ERR_TIMEOUT`. `ms < 0` — бесконечно.
- Once: **не** `pthread_once`, а переносимая машина состояний на внутренних mutex+cond (`0/1/2`), тело вызывается через `cvn_recover_call`, результат сохраняется в объекте и возвращается всем вызывающим; паника  `CVN_ERR_PANIC`, состояние «выполнено» (повторного запуска нет). Так `longjmp` не проходит через `pthread_once`.
- Semaphore: счётчик на внутренних mutex+cond (без `sem_t`/`CreateSemaphore`) — переносимо и без отдельных линковок; `wait/timedwait/trywait/post/count`.
- Все объекты: аллокатор + `sizeof` в записи, free через сохранённый аллокатор; null  `CVN_ERR_INVALID`/`false`.

### 4.4. `cvnrt_panic.h/.c`
Добавить `void cvn_panic_set_last(const char *msg, int64_t len);` — записывает сообщение в TLS-слот текущего потока. Нужно, чтобы `panicMessage()` после `join` в потоке-джойнере возвращал текст паники (сейчас `cvn_last_panic` thread-local, и сообщение из рабочего потока иначе теряется).

### 4.5. Сборка/выбор юнитов
- Новые файлы — обычные runtime-юниты; драйвер подтянет их по `cvn_thread_*`/`cvn_mutex_*`/… из сгенерированного C.
- `runtime/cvnrt_alloc_internal.h`: проверки домена-пула заменить на
  `#if !defined(NDEBUG) && !defined(CVN_RAW_RUNTIME)` … `#else` пустышки.
  Без этого `arena/fixed/stack` в debug-сборке ссылаются на `cvn_pool_id()` из `cvnrt_fiber.c` и тянут исполнитель в raw-программу.
- `compileArgs` и кэш — см. 3.4.

---

## 5. Этап 3 — стдлиб

### 5.1. Новые модули

**`stdlib/core/raw/thread.conv`**
```conv
{.profile: system.}
{.threads: raw.}
import core/mem

type
  ThreadBody* = proc (ctx: pointer): !void
  Thread* = object
    state: pointer

proc cvnThreadStart(a: Allocator, body: ThreadBody, ctx: pointer,
                    stackBytes: int): !pointer
  {.importc: "cvn_thread_start", cdecl.}
proc start*(a: Allocator, body: ThreadBody, ctx: pointer,
            stackBytes: int): !Thread
proc join*(t: Thread): !void {.propagate.}
proc detach*(t: Thread): void
proc sleepMs*(ms: int): void {.importc: "cvn_thread_sleep_ms", cdecl.}
proc selfId*(): int64 {.importc: "cvn_thread_self_id", cdecl.}
```
`start` — обёртка: `let st = try cvnThreadStart(...); return Thread(state: st)`. `join`/`detach` — обёртки над `state`.

**`stdlib/core/raw/sync.conv`** — `Mutex`, `CondVar`, `Once`, `Semaphore` (все `{ state: pointer }`), `*New(a): !T` через `cvn_*_new` + `try`, операции — тонкие обёртки, деструкторы `{.destructor.}` (`cvn_*_free` + обнуление). Имена: `mutexNew/mutexLock/mutexUnlock/mutexTryLock`, `condNew/condWait/condTimedWait/condSignal/condBroadcast`, `onceNew/onceCall`, `semNew/semWait/semTimedWait/semTryWait/semPost/semCount`.

Оба модуля помечены `{.threads: raw.}`: импорт в fiber-программу — `E-THREADS-CONFLICT`.

### 5.2. Разметка fiber-модулей
Добавить `{.threads: fiber.}` после `{.profile: system.}` в:
`core/fiber/concurrency`, `core/fiber/sync`, `core/fiber/net`, `core/fiber/http`, `core/fiber/router`, `core/fiber/signals`, `core/fiber/tls`.
(`core/ws` как модуля нет — WebSocket живёт в `core/fiber/http`.)

### 5.3. Разнос `core/file`
- `core/file.conv` остаётся общим: убрать `cvnFileOpenAsync` и `openFileAsync`.
- Добавить экспортируемый конструктор для обёрток: `proc fileFromState*(st: pointer): File` (внутри модуля, поле `state` приватное).
- Новый `stdlib/core/fiber/asyncfile.conv`:
  ```
  {.profile: system.}
  {.threads: fiber.}
  import core/file
  import core/mem
  proc cvnFileOpenAsync(...): !pointer {.importc: "cvn_file_open_async", cdecl.}
  proc openFileAsync*(a: Allocator, path, mode: string): !File =
    return fileFromState(try cvnFileOpenAsync(a, path, mode))
  ```
- Обновить импорты: `examples/file_io.conv`, `tests/fixtures/file_async.conv`, `file_async_solo.conv` (добавить `import core/fiber/asyncfile`), README/docs.
- `cgen.emitMain` продолжает поднимать fiber по cname `cvn_file_open_async`.

### 5.4. Конвенция «общий модуль»
Модуль без `{.threads.}` — общий; он не должен использовать `spawn/await/каналы/парковку`. Закрепить CI-фикстурой `raw_common_imports.conv`, импортирующей все общие модули (кроме `core/fiber/tls`: mbedtls): `mem,string,seq,slice,table,option,iter,fmt,json,base64,crypto,regex,random,atomic,time,log,fs,io,args,panic,html,mime,query,file,sqlite`. Если общий модуль станет fiber-зависимым, фикстура сломается.

---

## 6. Этап 4 — тесты

### 6.1. Фикстуры компилятора (`tests/fixtures/`)
**Позитивные** (добавить в e2e-список tester):
- `threads_raw.conv` — переписать: raw + `println("threads-raw-ok")`.
- `raw_threads.conv` — два потока, мьютекс, `int64`-счётчик, `while`, `assert(counter == 2000)`, `raw-threads-ok`.
- `raw_panic.conv` — `panic("raw-boom")` в теле; `join` ловится как `error.Panic`; `panicMessage` равен тексту; `raw-panic-ok`.
- `raw_detach.conv` — detached-поток пишет `AtomicInt`, main ждёт с `sleepMs(1)`, `raw-detach-ok`.
- `raw_cond.conv` — cond/mutex: worker ждёт флаг, main сигналит, join; `raw-cond-ok`.
- `raw_sem.conv` — sem: worker `semPost`, main `semWait`; `raw-sem-ok`.
- `raw_once.conv` — 4 потока, `onceCall`, счётчик ровно 1; `raw-once-ok`.
- `raw_common_imports.conv` — импорт всех общих модулей; `raw-common-ok`.
- `raw_arena_debug.conv` — `arenaAllocator`/`fixedAllocator` в debug; сборка с `--debug --verbose`; отдельная проверка, что в выводе нет `runtime: cvnrt_fiber.c`.
- `when_profile_system.conv` — см. 2.2.

**Негативные** (ожидаемый код в выводе):
- `bad_spawn_raw.conv`  `E-SPAWN-RAW`
- `bad_await_raw.conv`  `E-AWAIT-RAW`
- `bad_pool_raw.conv`, `bad_pool_proc_raw.conv`  `E-POOL-RAW`
- `bad_fiber_import_raw.conv` (raw + `import core/fiber/concurrency`)  `E-THREADS-CONFLICT`
- `bad_raw_import_fiber.conv` (обычная программа + `import core/raw/thread`)  `E-THREADS-CONFLICT`
- `bad_profile_kernel.conv`  `E-PROFILE-CONFLICT`
- `threads_tasks.conv`, `threads_off.conv` — остаются `E-THREADS-UNSUPPORTED`.

### 6.2. `tests/tester.nim`
- Блок профиля: `--profile=kernel`  `E-PROFILE-CONFLICT`; `--profile=system` собирает `hello.conv`.
- Unit-блок режимов: `threadsImplemented(tmRaw) == true`; `threadsImplemented(tmTasks/tmOff) == false`; `threadsConflict` — без изменений.
- Позитивные/негативные списки из 6.1.
- Проверка `main.c` raw-сборки через `--emit-c`: есть прямой вызов `prog.entryMain`, нет `cvn_exec_run_mode`.
- Проверка выбора юнитов: `--debug --verbose` для `raw_arena_debug.conv`  `cvnrt_fiber.c` отсутствует.
- C-блоки `test_thread.c`, `test_rawsync.c` по образцу `test_fiber.c` (флаги `-std=c11 -Wall -Wextra -Werror -I runtime`, на Windows `-lws2_32`, иначе `-pthread`).
- Обновить литералы `profile: "kernel"`, `{.profile: kernel.}` в служебных строках.

### 6.3. C-юниты
- **`tests/rt/test_thread.c`**: старт/join N потоков с мьютекс-счётчиком; join возвращает ошибку тела; паника  `CVN_ERR_PANIC` + `cvn_last_panic` в джойнере; detached-поток сигналит sem-ом; `sleep_ms`/`self_id`; неверные аргументы.
- **`tests/rt/test_rawsync.c`**: mutex lock/trylock из второго потока; cond wait/signal и timedwait`CVN_ERR_TIMEOUT`; once ровно один запуск и паника внутри once; sem `wait/timedwait/trywait/post/count`.
- `tests/rt/run_posix.sh`: добавить `run_unit test_thread`, `run_unit test_rawsync`.
- `tests/rt/run_tsan.sh`: добавить оба юнита в список.
- Все C-файлы — предупреждения-чистые (`-Werror`), атомарности на `stdatomic.h`, без зависимостей от fiber-юнитов.

---

## 7. Этап 5 — документация, примеры, DLL

### 7.1. `docs/THREADS-RAW.md` (новый)
1. Прагма, правило режима программы, «общий модуль», таблица «что запрещено / какой код».
2. Модель: ОС-потоки, отсутствие планировщика; владение и аллокаторы (`cAllocator` потокобезопасен; `arena/fixed/stack` — per-thread).
3. API `core/raw/thread` и `core/raw/sync` с сигнатурами и семантикой (линейность `Thread`, деструкторы-владельцы, `trylock`, `timedwait``error.Timeout`).
4. Паника: `join`  `error.Panic`, текст доступен в джойнере; `detach` печатает и не убивает процесс; `defer` не выполняется.
5. Примеры: счётчик под мьютексом, panic+join, detach+sem, once.
6. DLL-рецепт (см. 7.3) и правила границы: CRT, скрытые символы, `cvn_rt_init`, unload после join.
7. Ограничения: нет cancellation/пула/async I/O; `join`/`detach` — ровно один раз; `println` из потоков может перемежать строки; `SRWLOCK` не рекурсивен.
8. Миграция: `kernel`  `system`, `defined(kernel)`  `defined(system)`.

### 7.2. Правки существующих доков
- `docs/LANGUAGE.md`: §9.1 — новое правило режимов (entry + общие модули, raw реализован, tasks/off — нет); новый §9.4 «Raw-режим» со ссылкой на `THREADS-RAW.md`; §12 — добавить `cvnrt_thread.c`, `cvnrt_rawsync.c`; §13 — обновить ограничения (raw есть; `tasks/off` нет; `Mutex`/cond/once/sem — в raw; fiber-модули перечислены); define `system`.
- `docs/ERRORS.md`: таблица кодов — `E-THREADS-UNSUPPORTED` только tasks/off; `E-THREADS-CONFLICT` — новое правило; новые `E-SPAWN-RAW`, `E-AWAIT-RAW`, `E-POOL-RAW`; примеры с `{.profile: system.}`.
- `README.md`: таблица возможностей (raw-режим, ручные потоки, DLL), быстрый старт с `examples/raw_threads.conv`, профиль `system`.
- `projects/linkbox/README.md`: «system-профиль».
- `cvn.nim`/`cvn.nimble`/`cvnrt.h`/`cgen.nim` — тексты «system».

### 7.3. `examples/raw_dll/`
- `plugin.conv` — `{.profile: system.}`, `{.threads: raw.}`, `proc main()`-заглушка, экспортируемая по C-имени `cvn_m_plugin_<name>` функция, внутри — 2 raw-потока с мьютексом (демонстрация «в DLL нет исполнителя»).
- `bridge.c` — `#include "cvn_program.h"`, вызов сгенерированной функции через `cvn_recover_call`, экспорт `CVN_PLUGIN_EXPORT` (`dllexport`/`visibility default`), экспорт `cvn_plugin_init` (вызывает `cvn_rt_init`).
- `host.c` — `LoadLibrary`/`dlopen` + `GetProcAddress`/`dlsym`, вызов из двух host-потоков, проверка результата, печать `plugin-dll-ok`.
- `build.ps1` / `build.sh` — `bin/cvn build plugin.conv --emit-c=build/c --release`, затем `gcc -std=c11 -O2 -fPIC -shared` (Windows — `-shared`), `-I runtime -I build/c`, generated `*.c` **кроме `main.c`**, bridge, общие runtime-юниты (glob `runtime/*.c` минус `cvnrt_{fiber,channel,net,afd,ws,signal,file_async,sync,stats,tls}.c`), `-DCVN_RAW_RUNTIME=1`, `-pthread` на POSIX; затем сборка хоста.
- Запуск скрипта — ручная приёмка (не в `nimble test`), чтобы не зависеть от платформенных особенностей загрузки DLL в CI.

---

## 8. Краевые случаи и отказы

| Ситуация | Поведение |
|---|---|
| `spawn/await` в raw (включая `discard spawn`) | `E-SPAWN-RAW`/`E-AWAIT-RAW` до проверок типов spawn. |
| `{.pool.}`/`{.poolsize.}` в raw на модуле/процедуре | `E-POOL-RAW`; `poolsize` без `pool` по-прежнему сначала даёт `E-POOL`. |
| Raw-входной модуль импортирует `core/fiber/net/http/router/sync/signals/tls/concurrency/asyncfile` | `E-THREADS-CONFLICT` с указанием модуля. |
| Обычная программа импортирует `core/raw/*` | `E-THREADS-CONFLICT`. |
| Вход без прагмы импортирует raw-модуль | Программа fiber  `E-THREADS-CONFLICT` + hint «пометьте входной модуль `{.threads: raw.}`». |
| Два разных явных режима | `E-THREADS-CONFLICT` на первом несовпавшем. |
| `tasks`/`off` где угодно | `E-THREADS-UNSUPPORTED`. |
| `join` после `detach`, повторный `join/detach` | UB; документировано; `join` отсоединённого возвращает `CVN_ERR_INVALID`, если запись ещё жива. |
| Паника в `main` raw-программы | как раньше: сообщение + exit 2. |
| Паника в detached-потоке | сообщение в stderr, поток завершается, процесс жив. |
| Ошибка/`Panic` тела joined-потока | код из `join`; текст паники — через `cvn_panic_set_last` в TLS джойнера. |
| Аллокатор отсоединённого потока уничтожен раньше потока | UB; правило в docs. |
| `arena/fixed/stack` в debug raw | pool-проверки скомпилированы out (`CVN_RAW_RUNTIME`), fiber не подтягивается. |
| Старый `{.profile: kernel.}` | `E-PROFILE-CONFLICT` + подсказка о переименовании. |
| `when defined(kernel)` | больше не срабатывает; миграционная заметка. |

---

## 9. Проверка и приёмка

1. `nimble build` — компилятор собирается без warning-регрессий.
2. `nimble test` — unit + C-юниты + e2e + новые фикстуры; отдельно убедиться, что старые fiber-тесты (serial lane, пулы, async file) не изменились.
3. `bin/cvn run examples/raw_threads.conv`  `raw-threads-ok`.
4. `bin/cvn build tests/fixtures/raw_arena_debug.conv --debug --verbose ...`  сборка ok, в выводе нет `cvnrt_fiber.c`; `--emit-c` raw-программы  `main.c` без `cvn_exec_run_mode`.
5. Негативы из 6.1 дают ровно ожидаемые коды.
6. `Select-String 'kernel'`  только `kernel32` в `src/cvnc/style.nim` (и не в docx).
7. POSIX-гейт: `sh tests/rt/run_posix.sh` (где доступен gcc/POSIX) — новый `test_thread`/`test_rawsync` зелёные; `run_tsan.sh` — без гонок.
8. `examples/raw_dll/build.ps1`  `plugin-dll-ok`.
9. Очистка: удалить `.tmp_docx_dump.txt`; временные сборки — в `build/`/`tests/tmp/` (gitignored).

---

## 10. Вне объёма

- Режимы `tasks` и `off`.
- `--shared`/`--lib` в драйвере; автоматическая сборка DLL компилятором.
- Generic-обёртка `startFn` (требует generic procedure values).
- `core/raw/net` (блокирующие сокеты), cancellation, пул потоков, thread-local storage API.
- Изменения fiber-планировщика, ABI `cvn_allocator/cvn_string/cvn_error`, кодогенерации структур.
- Бампа версии и коммитов.

---

**Основные файлы изменений:** `src/cvnc/{threads,symbols,modules,driver,sema,cgen,options}.nim`, `src/cvn.nim`, `runtime/{cvnrt.h,cvnrt_panic.h,cvnrt_panic.c,cvnrt_alloc_internal.h}` + новые `runtime/cvnrt_thread.c`, `runtime/cvnrt_rawsync.c`, `stdlib/core/raw/{thread,sync}.conv`, `stdlib/core/fiber/asyncfile.conv`, `stdlib/core/{concurrency,sync,net,http,router,signals,tls,file}.conv`, `tests/tester.nim`, `tests/rt/{test_thread,test_rawsync}.c`, `tests/rt/{run_posix,run_tsan}.sh`, фикстуры, `docs/{THREADS-RAW,LANGUAGE,ERRORS}.md`, `README.md`, `examples/raw_threads.conv`, `examples/raw_dll/*`.