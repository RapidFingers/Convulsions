# ABI рантайма Convulsions: раскладка структур и манифест символов

Документ этапа 2 плана «свой кодоген» (`convulsions-native-selfhosted-codegen-plan.html`):
предкомпилированный debug-рантайм двумя вариантами, контракт «символ → юнит» и
таблица раскладки, которую обязан соблюдать будущий COFF-эмиттер.

Версия компилятора: cvn 0.31.0. Платформа измерений: Windows x86-64, gcc 11.1.0
(MinGW-W64 x86_64-posix-seh), `-std=c11 -O0 -g3` (debug C-бэкенда).

Все числа ниже получены из фактического вывода инструментов, а не из комментариев
в заголовке и не из ожиданий плана. Источники:

| Что | Чем измерено | Артефакт |
| --- | --- | --- |
| Раскладка структур | `tools/native/layout-canary.c` (включает `runtime/cvnrt.h`) | `build/native-rt/layout-canary.exe` |
| Символы по юнитам | `nm -g --defined-only` по объектам | `build/native-rt/<variant>/manifest.json` |
| Объекты | gcc, флаги C-бэкенда в debug | `build/native-rt/fiber/*.o`, `build/native-rt/threads/*.o` |

## Сборка пачки

Из корня репозитория:

```powershell
powershell -NoProfile -File tools\native\runtime-batch.ps1
powershell -NoProfile -File tools\native\runtime-batch.ps1 -Variant threads -Jobs 4
```

Что делает скрипт:

1. Собирает **все** `runtime/*.c` (38 юнитов) в объекты отдельно для варианта
   `fiber` и варианта `threads` — `build/native-rt/<variant>/<unit>.o`.
   Флаги повторяют `compileArgs` C-бэкенда (`src/cvnc/toolchain.nim`) в debug:
   `-std=c11 -Wall -Wextra -Werror -Wno-discarded-qualifiers
   -Wno-incompatible-pointer-types -ffunction-sections -fdata-sections
   -I runtime -O0 -g3 -fno-omit-frame-pointer -DCVN_DEBUG_ALLOC=1`,
   для `threads` дополнительно `-DCVN_THREADS_RUNTIME=1`.
   Дополнительно подмешивается `-I <mbedtls>/include`, если mbedtls найден так же,
   как его ищет `src/cvnc/driver.nim` (env `CVN_MBEDTLS_DIR`, затем `C:/msys64/*`,
   затем `VCPKG_ROOT`): без него не собирается `cvnrt_tls.c`.
2. Падает с кодом 1, если хотя бы один юнит не собрался (печатает имя юнита и
   хвост stderr, логи — в `build/native-rt/<variant>/logs/`).
3. Строит `manifest.json` на каждый вариант по `nm -g --defined-only` и падает,
   если нарушен инвариант варианта.

`nm` берётся рядом с gcc; если в PATH его нет (типичный случай: gcc из
`~/.nimble/bin`, binutils — в дереве choosenim), путь находится через
`gcc -print-prog-name=nm`, и скрипт печатает, откуда он его взял.

Вес пачки: 38 объектов, ~20.9 МБ на вариант (debug `-g3`: самые крупные юниты —
`cvnrt_fiber.o` 1399 КБ, `cvnrt_net.o` 1317 КБ, `cvnrt_log.o` 1291 КБ). Для
release-пачки числа будут другими — release пока остаётся за C-бэкендом.

## Раскладка структур

`sizeof` и `offsetof` для типов, которые видит кодогенератор через
`runtime/cvnrt.h`. Проверка: `powershell -NoProfile -File tools\native\layout-canary.ps1`
(собирает канарейку, запускает, сверяет с блоком `CVN_LAYOUT` ниже; расхождение,
лишняя или недостающая строка — FAIL).

| Тип | sizeof | Поле | offset |
| --- | --- | --- | --- |
| `cvn_allocator` | 16 | `vtable` | 0 |
| `cvn_allocator` | 16 | `state` | 8 |
| `cvn_allocator_vtable` | 56 | `abi_version` | 0 |
| `cvn_allocator_vtable` | 56 | `flags` | 4 |
| `cvn_allocator_vtable` | 56 | `name` | 8 |
| `cvn_allocator_vtable` | 56 | `alloc` | 16 |
| `cvn_allocator_vtable` | 56 | `realloc` | 24 |
| `cvn_allocator_vtable` | 56 | `free` | 32 |
| `cvn_allocator_vtable` | 56 | `destroy` | 40 |
| `cvn_allocator_vtable` | 56 | `tag` | 48 |
| `cvn_string` | 40 | `ptr` | 0 |
| `cvn_string` | 40 | `len` | 8 |
| `cvn_string` | 40 | `cap` | 16 |
| `cvn_string` | 40 | `alloc` | 24 |
| `cvn_wstring` | 40 | `ptr` | 0 |
| `cvn_wstring` | 40 | `len` | 8 |
| `cvn_wstring` | 40 | `cap` | 16 |
| `cvn_wstring` | 40 | `alloc` | 24 |
| `cvn_error` | 8 | `code` | 0 |
| `cvn_error` | 8 | `origin` | 2 |
| `cvn_error` | 8 | `detail` | 4 |
| `cvn_errdiag` | 16 | `origin` | 0 |
| `cvn_errdiag` | 16 | `message` | 8 |
| `cvn_result_string` | 48 | `tag` | 0 |
| `cvn_result_string` | 48 | `_pad` | 4 |
| `cvn_result_string` | 48 | `u` | 8 |
| `cvn_result_string` | 48 | `u.ok` | 8 |
| `cvn_result_string` | 48 | `u.err` | 8 |
| `cvn_result_wstring` | 48 | `tag` | 0 |
| `cvn_result_wstring` | 48 | `u` | 8 |
| `cvn_result_wstring` | 48 | `u.ok` | 8 |
| `cvn_result_wstring` | 48 | `u.err` | 8 |
| `cvn_result_u32` | 16 | `tag` | 0 |
| `cvn_result_u32` | 16 | `u` | 8 |
| `cvn_result_u32` | 16 | `u.ok` | 8 |
| `cvn_result_u32` | 16 | `u.err` | 8 |
| `cvn_result_i64` | 16 | `tag` | 0 |
| `cvn_result_i64` | 16 | `u` | 8 |
| `cvn_result_i64` | 16 | `u.ok` | 8 |
| `cvn_result_i64` | 16 | `u.err` | 8 |
| `cvn_result_ptr` | 16 | `tag` | 0 |
| `cvn_result_ptr` | 16 | `u` | 8 |
| `cvn_result_ptr` | 16 | `u.ok` | 8 |
| `cvn_result_ptr` | 16 | `u.err` | 8 |
| `cvn_print_part` | 32 | `kind` | 0 |
| `cvn_print_part` | 32 | `i` | 8 |
| `cvn_print_part` | 32 | `ptr` | 16 |
| `cvn_print_part` | 32 | `len` | 24 |
| `cvn_pool_spec` | 16 | `name` | 0 |
| `cvn_pool_spec` | 16 | `size` | 8 |
| `cvn_threads_mode` | 4 | — (enum) | — |

Машинночитаемый блок — то, с чем сверяется канарейка. Обновлять только из вывода
`build/native-rt/layout-canary.exe --emit-abi-block`:

<!-- CVN_LAYOUT:BEGIN -->
CVN_LAYOUT sizeof cvn_allocator 16
CVN_LAYOUT offsetof cvn_allocator.vtable 0
CVN_LAYOUT offsetof cvn_allocator.state 8
CVN_LAYOUT sizeof cvn_allocator_vtable 56
CVN_LAYOUT offsetof cvn_allocator_vtable.abi_version 0
CVN_LAYOUT offsetof cvn_allocator_vtable.flags 4
CVN_LAYOUT offsetof cvn_allocator_vtable.name 8
CVN_LAYOUT offsetof cvn_allocator_vtable.alloc 16
CVN_LAYOUT offsetof cvn_allocator_vtable.realloc 24
CVN_LAYOUT offsetof cvn_allocator_vtable.free 32
CVN_LAYOUT offsetof cvn_allocator_vtable.destroy 40
CVN_LAYOUT offsetof cvn_allocator_vtable.tag 48
CVN_LAYOUT sizeof cvn_string 40
CVN_LAYOUT offsetof cvn_string.ptr 0
CVN_LAYOUT offsetof cvn_string.len 8
CVN_LAYOUT offsetof cvn_string.cap 16
CVN_LAYOUT offsetof cvn_string.alloc 24
CVN_LAYOUT sizeof cvn_wstring 40
CVN_LAYOUT offsetof cvn_wstring.ptr 0
CVN_LAYOUT offsetof cvn_wstring.len 8
CVN_LAYOUT offsetof cvn_wstring.cap 16
CVN_LAYOUT offsetof cvn_wstring.alloc 24
CVN_LAYOUT sizeof cvn_error 8
CVN_LAYOUT offsetof cvn_error.code 0
CVN_LAYOUT offsetof cvn_error.origin 2
CVN_LAYOUT offsetof cvn_error.detail 4
CVN_LAYOUT sizeof cvn_errdiag 16
CVN_LAYOUT offsetof cvn_errdiag.origin 0
CVN_LAYOUT offsetof cvn_errdiag.message 8
CVN_LAYOUT sizeof cvn_result_string 48
CVN_LAYOUT offsetof cvn_result_string.tag 0
CVN_LAYOUT offsetof cvn_result_string._pad 4
CVN_LAYOUT offsetof cvn_result_string.u 8
CVN_LAYOUT offsetof cvn_result_string.u.ok 8
CVN_LAYOUT offsetof cvn_result_string.u.err 8
CVN_LAYOUT sizeof cvn_result_wstring 48
CVN_LAYOUT offsetof cvn_result_wstring.tag 0
CVN_LAYOUT offsetof cvn_result_wstring.u 8
CVN_LAYOUT offsetof cvn_result_wstring.u.ok 8
CVN_LAYOUT offsetof cvn_result_wstring.u.err 8
CVN_LAYOUT sizeof cvn_result_u32 16
CVN_LAYOUT offsetof cvn_result_u32.tag 0
CVN_LAYOUT offsetof cvn_result_u32.u 8
CVN_LAYOUT offsetof cvn_result_u32.u.ok 8
CVN_LAYOUT offsetof cvn_result_u32.u.err 8
CVN_LAYOUT sizeof cvn_result_i64 16
CVN_LAYOUT offsetof cvn_result_i64.tag 0
CVN_LAYOUT offsetof cvn_result_i64.u 8
CVN_LAYOUT offsetof cvn_result_i64.u.ok 8
CVN_LAYOUT offsetof cvn_result_i64.u.err 8
CVN_LAYOUT sizeof cvn_result_ptr 16
CVN_LAYOUT offsetof cvn_result_ptr.tag 0
CVN_LAYOUT offsetof cvn_result_ptr.u 8
CVN_LAYOUT offsetof cvn_result_ptr.u.ok 8
CVN_LAYOUT offsetof cvn_result_ptr.u.err 8
CVN_LAYOUT sizeof cvn_print_part 32
CVN_LAYOUT offsetof cvn_print_part.kind 0
CVN_LAYOUT offsetof cvn_print_part.i 8
CVN_LAYOUT offsetof cvn_print_part.ptr 16
CVN_LAYOUT offsetof cvn_print_part.len 24
CVN_LAYOUT sizeof cvn_pool_spec 16
CVN_LAYOUT offsetof cvn_pool_spec.name 0
CVN_LAYOUT offsetof cvn_pool_spec.size 8
CVN_LAYOUT sizeof cvn_threads_mode 4
CVN_LAYOUT note opaque cvn_task incomplete-type-in-cvnrt-h
<!-- CVN_LAYOUT:END -->

### Что из этого следует для эмиттера

- `cvn_string` — **40 байт**, а не 32: `ptr` + `len` + `cap` + `alloc{vtable,state}`.
  Возврат `cvn_string` из функции идёт скрытым указателем (MS x64: структура > 8
  байт), поэтому «перепутать» порядок полей без последствий нельзя — канарейка
  ловит это до прогона.
- `cvn_error` — 8 байт, `code` и `origin` — по 2 байта: запись `int32` в `code`
  испортит `origin`. Доступ — через `cvn_error_make`/`cvn_error_make_at`.
- `cvn_result_*` — 16 или 48 байт, всегда `tag` по смещению 0 и `u` по 8;
  `u.err` по смещению 8 совпадает с `CVN_RESULT_ERR_OFFSET` из `cvnrt.h`
  (канарейка проверяет это отдельно и возвращает 2 при расхождении).
- `cvn_result_u32`/`i64`/`ptr` — канонические типы: `!int`, `!Rune` и `!ptr T`
  эмиттер не дублирует своими структурами, а использует эти.

## Символы рантайма по вариантам

| Вариант | Объектов в манифесте | Символов | Вспомогательных (не C-имена) | Только в fiber |
| --- | --- | --- | --- | --- |
| fiber | 38 | 378 | 8 | 44 |
| threads | 37 | 334 | 7 | 0 |

Все 38 юнитов собираются в оба варианта (файлов столько в `runtime/*.c`), но в
`threads`-манифесте на один объект меньше: `cvnrt_fiber.o` — fiber-исполнитель.
См. «Обнаруженные проблемы» — `-DCVN_THREADS_RUNTIME=1` сам по себе этот юнит не
выключает, поэтому исключение сделано явно и записано в
`manifest.json → excludedUnits`.

44 символа есть только в fiber-варианте (в `threads`-манифесте они перечислены
в `fiberSymbolsAbsent`):

```
cvn_async_op_begin          cvn_rt_in_task              cvn_task_panic_set_top
cvn_async_op_end            cvn_rt_lock                 cvn_task_panic_top
cvn_event_free              cvn_rt_park_locked          cvn_task_release
cvn_event_is_set            cvn_rt_switch               cvn_task_spawn
cvn_event_new               cvn_rt_unlock               cvn_task_spawn_ex
cvn_event_set               cvn_rt_wake_all_locked      cvn_task_spawn_typed
cvn_event_wait              cvn_rt_wake_one_locked      cvn_task_wait_fd
cvn_event_wait_timeout      cvn_sleep_ms                cvn_task_yield
cvn_exec_run                cvn_task_await              cvn_worker_id
cvn_exec_run_mode           cvn_task_current
cvn_exec_run_pools          cvn_task_finish_current
cvn_io_complete             cvn_task_live_count
cvn_io_set_shutdown_hook    cvn_task_mark
cvn_io_wait                 cvn_task_notify_fd_close
cvn_iocp_handle             cvn_pool_count
cvn_loop_set_poll_hook      cvn_loop_wake_async
cvn_pool_id                 cvn_pool_name               cvn_pool_size
```

Точный список — в `build/native-rt/fiber/manifest.json → fiberOnlySymbols`
(сортировка по байтам, не по алфавиту кириллицы).

Вспомогательные символы (8 в fiber, 7 в threads) — имена вида
`.refptr.cvn_str_empty`, `.refptr.cvn_stats_enabled`,
`.refptr.mbedtls_ctr_drbg_random`: артефакты COFF/MinGW для адресов данных.
Эмиттер на них не ссылается; в `units`/`symbols` они не попадают, только в
`auxiliarySymbols`.

### Формат `manifest.json`

```json
{
  "variant": "fiber",
  "generated": "2026-...",
  "runtimeDir": "runtime",
  "toolchain": { "cc": "...gcc.exe", "ccVersion": "...", "nm": "...nm.exe",
                 "nmVersion": "...", "flags": ["-std=c11", "..."],
                 "mbedtlsInclude": "C:/msys64/mingw64/include" },
  "counts": { "units": 38, "symbols": 378, "auxiliarySymbols": 8,
              "fiberOnlySymbols": 44 },
  "excludedUnits": [],
  "fiberSymbolsAbsent": [],
  "fiberOnlySymbols": ["cvn_async_op_begin", "..."],
  "units": { "cvnrt_core.o": ["cvn_allocator_destroy", "..."] },
  "symbols": { "cvn_allocator_destroy": { "unit": "cvnrt_core.c",
                                          "object": "cvnrt_core.o" } },
  "auxiliarySymbols": { "cvnrt_args.o": [".refptr.cvn_str_empty"] }
}
```

`units` — объект → его символы (как требует эмиттер: «какой объект везти»),
`symbols` — обратный индекс (символ → юнит и объект),
`excludedUnits` — юниты, которые собраны, но в пачку варианта не входят
(`[{ "unit","object","reason" }]`, у fiber пусто).

## Как это использует эмиттер

1. **Выбор варианта.** Режим программы (`{.threads: fiber.}` / `{.threads:
   threads.}`) даёт `fiber` или `threads` — ровно один каталог с объектами.
2. **Проверка символа до линковки.** Для каждого символа, который эмиттер
   собирается позвать (`cvn_str_from_cstr`, `cvn_task_spawn_typed`, …), он ищет
   запись в `symbols`. Нет в `threads` — ошибка сборки с именем символа и
   подсказкой («spawn/await требует fiber-вариант»), а не `undefined symbol` от
   `ld` и не падение при первом `spawn`. Именно так 44 fiber-only символа
   становятся видимым отказом, а не тихой поломкой.
3. **Линковка.** Берутся объекты из `units`, порядок и профиль — по данным
   этапа 1 (`gcc -###`): объекты CRT, библиотеки, entry. Объекты не
   пересобираются: gcc на каждой сборке программы больше не нужен.
4. **Раскладка.** Смещения полей (`cvn_string.len` = 8, `cvn_result_*.u` = 8,
   `cvn_error.detail` = 4) и размеры берутся из таблицы выше; канарейка при
   выпуске cvn проверяет, что таблица совпадает с тем, что реально скомпилировано
   в пачке. Расхождение — FAIL выпуска, а не порча памяти в проде.
5. **Точек входа касается отдельно.** `cvn_exec_run_mode(CVN_THREADS_FIBER, …)`
   зовёт сгенерированный `main`; `cvn_lib_init` — библиотека. Оба символа есть в
   пачке своего варианта (`cvn_exec_run_mode` — только в fiber).

## Чего в пачке нет (честно)

- **env-структуры `spawn`** (`cvn_spawn_env_<site>` и точки входа
  `cvn_spawn_entry_<site>`) генерирует кодоген: `src/cvnc/cgen.nim:1305` и
  `:1314`. Это `static`-типы в сгенерированном `.c`, а не часть рантайма, поэтому
  в объектах пачки их нет и быть не может — их раскладку (`a0`, `a1`, … поля
  аргументов) целиком определяет эмиттер. Канарейка их не проверяет: единственная
  проверка — сравнительный прогон с C-сборкой.
- **`cvn_result_<T>` для объектных и пользовательских типов** — тоже кодоген:
  канонические `cvn_result_u32/i64/ptr/string/wstring` есть в заголовке, остальные
  собирает `cgen`. Для них действует то же правило: `tag` по 0, `u` по 8.
- **`cvn_task`** объявлен в `cvnrt.h` неполным типом; его раскладка приватна для
  `cvnrt_fiber.c:57`. Эмиттер работает с `cvn_task*` только через API.
- **release-пачка** не собирается: release остаётся за C-бэкендом.

## Обнаруженные проблемы

1. **`sizeof(cvn_string) == 40`, а не 32.** План этапа 2 и комментарий в
   `runtime/cvnrt.h:6` расходятся: в шапке заголовка написано «40 байт»
   (совпадает с фактом), в плане — «32 Б». В таблицу внесено фактическое 40
   (8 `ptr` + 8 `len` + 8 `cap` + 16 `alloc`). План в этой части нужно поправить;
   подгонять константу под ожидание нельзя — иначе первый же `cvn_string` в
   структуре разъедется на 8 байт.
2. **`-DCVN_THREADS_RUNTIME=1` не исключает fiber-исполнитель.** В
   `cvnrt_fiber.c` нет `#if`-защиты по этому макросу (он встречается только в
   `cvnrt_alloc_internal.h:42` и в комментарии `cvnrt.h:351`), поэтому юнит
   собирается в threads-варианте и всё равно определяет `cvn_exec_run`,
   `cvn_exec_run_mode`, `cvn_task_*`. Реальная threads-сборка эти объекты не
   линкует, поэтому в манифесте `threads` юнит `cvnrt_fiber.o` исключён явно
   (`excludedUnits`), и инвариант «fiber-символов в threads нет» проверяется уже
   на очищенном наборе. Пока в `cvnrt_fiber.c` не появится
   `#if !defined(CVN_THREADS_RUNTIME)`, полагаться на define нельзя.
3. **`cvnrt_tls.c` требует mbedtls 3.x в include-путях.** Юнит не собирается без
   mbedtls. На этой машине найден `C:/msys64/mingw64` (mbedtls 3.6.2), и скрипт
   подмешивает `-I`. Если mbedtls нет, пачка честно падает с именем юнита, а не
   молча собирается без TLS.
4. **`nm` не в PATH.** gcc стоит в `~/.nimble/bin`, а binutils — в
   `C:/Users/<user>/.choosenim/toolchains/mingw64/x86_64-w64-mingw32/bin`. Скрипт
   находит его через `gcc -print-prog-name=nm` и печатает источник; ручной запуск
   `nm` из консоли при этом не работает.
5. **`Start-Process -PassThru` в PowerShell 5.1 отдаёт пустой `ExitCode`** для
   части запусков: наивная проверка `$proc.ExitCode -ne 0` даёт ложное падение на
   каждом юните (впервые поймано здесь). Скрипт запускает gcc через
   `System.Diagnostics.Process` и дополнительно проверяет, что объект создан.
