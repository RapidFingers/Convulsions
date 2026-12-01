# Сборка: единицы, кэш, runtime

`cvn build` не генерирует один общий `main.c`. Бэкенд выпускает плоский набор
C-единиц, по одной на модуль Convulsions, и компилирует их в объектные файлы
с content-addressed кэшем.

## Единицы кодогенерации

| Файл | Назначение |
|---|---|
| `cvn_program.h` | include-ы, typedef/struct object-типов, proc-типы, result-типы, `extern` литералов/JSON-дескрипторов/хелперов, прототипы процедур |
| `cvn_program.c` | определения строковых литералов `cvn_slit_N` |
| `cvn_types.c` | `cvn_zero_<T>`, `cvn_new_<T>`, `cvn_destroy_<T>` |
| `cvn_json.c` | JSON-дескрипторы (если используется JSON) |
| `cvn_mod_<path>_<hash>.c` | один модуль `conv`: spawn-env/entry и определения его процедур |
| `main.c` | обёртка `int main(void)` |

Границы модулей берутся из `prog.modules` и `Symbol.modulePath`; список
модулей в компиляторе не перечисляется. Generic-инстанцирования попадают в
C-файл модуля-шаблона (например, `core/seq`).

Заголовок меняется при изменении типа/сигнатуры; это консервативно
перекомпилирует все generated-объекты. Изменение только тела функции меняет
один модульный C-файл.

## Отсечение неиспользуемого кода

Перед кодогенерацией `usage.pruneProgram`:

- строит граф вызовов от `main` по `hiCall`, `hiSpawn`, `hiFuncRef`;
- добавляет деструкторы (`{.destructor.}`) для всех достижимых типов;
- оставляет только достижимые HIR-процедуры;
- фильтрует object/proc/JSON-типы по типам, достижимым из слотов и сигнатур.

Поэтому импортированный модуль не тянет в сборку все свои процедуры:
например, `import core/concurrency` ради `sleep` не включает `Channel`, а
`examples/fibers.conv` не компилирует `cvnrt_channel.c`.

## Выбор runtime-файлов

Runtime-файлы не перечислены в компиляторе. Драйвер:

1. собирает все `cvn_*`-идентификаторы из сгенерированных C-файлов;
2. сканирует `runtime/*.c`, определяя, какие `cvn_*`-функции/переменные файл
   предоставляет (определения на верхнем уровне, не `static`);
3. добавляет файлы-провайдеры и транзитивно — провайдеров для идентификаторов,
   встречающихся в уже выбранных runtime-файлах;
4. если линковка всё же сообщает `undefined reference to 'cvn_*'`, находит
   провайдера по символу и повторяет линковку.

Это не `enum` и не список имён: новый `runtime/*.c` с `cvn_*`-функциями
подхватывается автоматически. `cvnrt.c` выбирается потому, что `main.c`
вызывает `cvn_rt_init`/`cvn_rt_report_error`.

Платформенные библиотеки добавляются всегда (`-lws2_32` на Windows,
`-pthread` на Unix); они не влияют на выбор C-кода.

## Кэш объектов

Ключ:

```text
namespace = SHA1(version | OS | CPU | cc | ccVersion |
                 release/debug | cflags | absolute runtime path)
key       = SHA1(namespace | unit name | depsHash | content)
object    = cacheDir/<namespace>/<key>.o
```

- generated-единицы: `depsHash` — хэш `cvn_program.h`;
- runtime-единицы: `depsHash` — хэш всех `runtime/*.h`;
- исходники generated-единиц хранятся в `<cache>/src/<buildHash>/`, чтобы
  debug info ссылалась на существующие файлы;
- запись объекта атомарная: компиляция в `<obj>.tmp.<pid>` и затем rename;
- при параллельной сборке используется уже появившийся объект.

Каталог по умолчанию:

- `CVN_CACHE_DIR`, если задан;
- Windows: `%LOCALAPPDATA%\cvn\cache`, fallback `%TEMP%\cvn-cache`;
- Unix: `$XDG_CACHE_HOME/cvn` или `~/.cache/cvn`.

Флаги:

- `--cache-dir=DIR` — перекрыть каталог;
- `--no-cache` — не читать и не писать кэш (единицы всё равно компилируются
  только выбранные).

Кэш не чистится автоматически: каталог можно удалить вручную.

## Что инкрементально, а что нет

Инкрементальны:

- объектные файлы всех generated C-единиц;
- объектные файлы runtime;
- линковка (выполняется всегда, но объекты переиспользуются).

Не инкрементальны:

- парсинг, sema, lower и кодогенерация: они перезапускаются целиком. Для этого
  проекта фронтенд занимает доли секунды; кэш AST/HIR/symbol id — отдельная
  задача.
- заголовок `cvn_program.h` общий: изменение типа/сигнатуры перекомпилирует все
  generated-единицы (консервативно).
- гранулярность внутри C-файла: выбранный runtime-файл компилируется целиком.

## `--emit-c`

`--emit-c=DIR` пишет все generated-файлы (`cvn_program.h`, `cvn_program.c`,
`cvn_types.c`, `cvn_json.c`, модульные C, `main.c`). Runtime-файлы не
копируются; для ручной сборки нужны `runtime/*.c`, `-I runtime` и
платформенные библиотеки.

## Примеры

```console
$ bin/cvn build examples/hello.conv --verbose
# runtime: cvnrt.c, cvnrt_alloc.c

$ bin/cvn build examples/fibers.conv --verbose
# runtime: cvnrt.c, cvnrt_alloc.c, cvnrt_fiber.c

$ bin/cvn build examples/json.conv --verbose
# runtime: cvnrt.c, cvnrt_alloc.c, cvnrt_seq.c, cvnrt_json.c

$ bin/cvn build examples/hello.conv --cache-dir=.cvn-cache --verbose
# повторная сборка: cache hit для всех объектов, только link
```
