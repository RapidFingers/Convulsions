# Сборка: единицы, кэш, runtime, очистка

`cvn build` выпускает плоский набор C-единиц и компилирует только то, что
реально нужно программе. Инкрементальность — **backend**: C-единицы, объектные
файлы и линковка. `sema`/`lower`/кодогенерация остаются whole-program и
перезапускаются на каждой сборке; кэш AST/HIR/symbol id по модулям — отдельный
проект.

## Единицы кодогенерации

| Файл | Назначение |
|---|---|
| `cvn_types.h` | include-ы, typedef/struct object-типов, proc/result-типы, extern литералов/JSON/type-helper-ов, кастомные деструкторы |
| `cvn_mod_<path>_<hash>.h` | прототипы процедур одного модуля |
| `cvn_program.h` | агрегатор (`cvn_types.h` + все модульные заголовки) для `--emit-c`/ручной сборки |
| `cvn_program.c` | определения строковых литералов |
| `cvn_types.c` | `cvn_zero_*`, `cvn_new_*`, `cvn_destroy_*` |
| `cvn_json.c` | JSON-дескрипторы |
| `cvn_mod_<path>_<hash>.c` | один модуль: spawn-env/entry и определения процедур |
| `main.c` | обёртка `int main(void)` |

Модульный C включает `cvn_types.h`, свой заголовок и заголовки модулей, на
процедуры которых есть `hiCall`/`hiSpawn`/`hiFuncRef`. Поэтому изменение
сигнатуры функции перекомпилирует только её модуль и вызывающих, а не все
generated-единицы. Изменение типа в `cvn_types.h` по-прежнему перекомпилирует
всё — это общий ABI типов.

Строковые литералы отсекаются по reachable HIR: неиспользуемые строки не
попадают в `cvn_program.c`.

## Отсечение неиспользуемого кода

Перед кодогенерацией `usage.pruneProgram`:

- строит граф вызовов от `main` по `hiCall`, `hiSpawn`, `hiFuncRef`;
- добавляет деструкторы (`{.destructor.}`) для достижимых типов;
- оставляет только достижимые HIR-процедуры;
- фильтрует object/proc/JSON-типы и строковые литералы.

Для выбранных C-файлов дополнительно включаются `-ffunction-sections`,
`-fdata-sections` и линковка с `--gc-sections` (`-dead_strip` на macOS):
неиспользуемые функции/данные выбранных файлов не попадают в бинарник.

## Runtime-единицы

Runtime разбит на мелкие единицы; выбор — по фактически вызванным `cvn_*`
символам, без перечисления в компиляторе.

| Файл | Содержимое |
|---|---|
| `cvnrt_core.c` | ошибки, `cvn_rt_init`/report, assert/panic |
| `cvnrt_string.c` | `cvn_str_*` |
| `cvnrt_utf8.c` | UTF-8/Rune |
| `cvnrt_io.c` | `cvn_io_println` |
| `cvnrt_http.c` | `cvn_http_date` |
| `cvnrt_alloc_base.c` | null/c/page, byte-API, память, `cvn_allocator_destroy` |
| `cvnrt_fixed.c` | fixedAllocator |
| `cvnrt_arena.c` | arenaAllocator |
| `cvnrt_stack.c` | stackAllocator |
| `cvnrt_debug.c` | debugAllocator |
| `cvnrt_fiber.c` | задачи/executor |
| `cvnrt_net.c` | сокеты |
| `cvnrt_channel.c` | Channel |
| `cvnrt_seq.c` | seq alloc/free |
| `cvnrt_json.c` | JSON |

`cvnrt_alloc_internal.h` содержит общие magic/`is_pow2`/`align_up`/fatal
helper-ы и не является публичным ABI.

### ABI аллокаторов

`cvn_allocator_vtable` (ABI 2) содержит дополнительные callbacks:

- `destroy(state)` — освобождение состояния аллокатора; вызывается из
  `cvn_allocator_destroy`, поэтому базовый файл не тянет fixed/arena/stack/debug;
- `tag(state, tag, where)` — отладочные теги; используется `cvn_alloc_tagged`.

## Выбор runtime-файлов

1. Для каждого `runtime/*.c` выполняется `cc -E` с флагами сборки; из
   препроцессированного текста берутся только строки исходного `.c` (без
   заголовков).
2. Собираются `cvn_*`-идентификаторы из generated C.
3. По определениям в runtime-файлах добавляются провайдеры и транзитивные
   зависимости.
4. Если линковка сообщает `undefined reference to 'cvn_*'`, провайдер
   добирается и линковка повторяется.

Поэтому `#ifdef CVN_DEBUG_ALLOC` и платформенные ветки не приводят к выбору
неактивных файлов.

Ожидаемо:

- `hello` (debug): core, string, io, alloc base, debug;
- `hello --release`: без debug;
- `fibers`: + fiber;
- `json`: + seq/json;
- `echo_server`: + net/fiber.

## Кэш объектов

Ключ:

```text
namespace = SHA1(version | OS | CPU | cc | ccVersion |
                 release/debug | cflags | runtime path | runtime headers |
                 sections-gc flag set)
key       = SHA1(namespace | unit name | deps hash | content)
object    = cacheDir/<namespace>/<key>.o
```

- deps generated-единицы — только реально включённые generated-заголовки;
- deps runtime-единицы — все `runtime/*.h`;
- препроцессированные файлы — `cache/pre/<key>.i`;
- generated-исходники — `cache/src/<buildHash>/`;
- запись атомарная, объекты переиспользуются между сборками.

Каталог по умолчанию:

- `CVN_CACHE_DIR`;
- Windows: `%LOCALAPPDATA%\cvn\cache`, fallback `%TEMP%\cvn-cache`;
- Unix: `$XDG_CACHE_HOME/cvn` или `~/.cache/cvn`.

Флаги:

- `--cache-dir=DIR`, `--no-cache`;
- `--cache-max-age=DAYS`, `--cache-max-size=MB` — авто-prune после сборки.

## Очистка кэша

```text
cvn clean [--cache-dir=DIR] [--all] [--older-than=DAYS]
          [--max-size=MB] [--dry-run] [--force]
```

- без селекторов — удалить весь кэш;
- `--older-than` — удалить namespace/src/pre старше;
- `--max-size` — удалить самые старые записи до лимита;
- `--dry-run` — показать, что будет удалено;
- `--force` — игнорировать active markers/lock.

Во время сборки создаётся `cache/.active.<pid>`; `cvn clean` отказывается
работать при свежих active markers. Очистка берёт `.clean.lock`, сборка его
проверяет. Маркеры старше 2 часов считаются устаревшими.

## `--emit-c`

- `--emit-c=DIR` — плоский набор generated-файлов (types/module headers,
  `cvn_types.c`, `cvn_json.c`, модульные C, `main.c`, агрегатор).
- `--emit-c-single=FILE` — один самодостаточный C-файл: generated include-ы
  разворачиваются, заголовки инлайнятся. Runtime-файлы не копируются.

## Примеры

```console
$ bin/cvn build examples/hello.conv --verbose
# runtime: cvnrt_core.c, cvnrt_string.c, cvnrt_io.c, cvnrt_alloc_base.c,
#          cvnrt_debug.c (debug only)

$ bin/cvn build examples/fibers.conv --verbose
# + cvnrt_fiber.c

$ bin/cvn build examples/json.conv --verbose
# + cvnrt_seq.c, cvnrt_json.c

$ bin/cvn build examples/hello.conv --cache-dir=.cvn-cache --verbose
$ bin/cvn build examples/hello.conv --cache-dir=.cvn-cache --verbose
# вторая: cache hit для объектов, только link

$ bin/cvn clean --cache-dir=.cvn-cache --older-than=7
$ bin/cvn build examples/hello.conv --emit-c-single=build/hello.c
```
