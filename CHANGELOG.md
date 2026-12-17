# История изменений

## Не выпущено

### core/zlib и core/zip: deflate, контрольные суммы и ZIP-архивы

- Новый `core/zlib`: распаковка deflate по RFC 1951 (stored, fixed и dynamic
  Huffman), `inflateRaw`/`zlibDecompress` (RFC 1950 с проверкой Adler-32),
  запись `deflateRaw`/`zlibCompress` только stored-блоками (валидно, без сжатия;
  LZ77 — отдельная задача), а также `crc32Update`/`crc32`/`crc32String` и
  `adler32`/`adler32String`. Табличные вызовы `cassets/base/bits` заменены
  операторами `& | ^ ~ << >>`.
- Новый `core/zip`: чтение и запись ZIP (store и deflate, UTF-8 имена, CRC-32),
  безопасная распаковка `extractZip`, `ZipLimits` с прежними лимитами
  (`4096` записей / `64 МиБ` на запись / `256 МиБ` всего), явный отказ ZIP64,
  шифрования, multi-disk и неподдерживаемых методов. Импорты Cassets заменены
  на `core/io`, `core/file`, `core/fs` и `core/zlib`; добавлены приватные
  offset-хелперы поверх `ByteReader`.
- Cassets: `base/zlib.conv`, `base/checksums.conv` и `zip.conv` оставлены
  совместимыми обёртками (`import` + `export from`) над `core/zlib` и `core/zip`.
- Тесты: `tests/fixtures/core_zlib.conv` и `tests/fixtures/core_zip.conv` в
  `group("e2e-lang")` — контрольные суммы, внешние потоки fixed/dynamic,
  отказы inflate, roundtrip ZIP, внешний deflate-архив, безопасность имён,
  дубликаты, лимиты, CRC mismatch и отклонение неподдерживаемых заголовков.

### core/math: скаляры, векторы, матрицы и кватернионы

- Новый `core/math`: float32-обёртки `<math.h>` (`sqrtf`, `fabsf`, `floorf`,
  `ceilf`, `roundf`, `sinf`, `cosf`, `tanf`, `acosf`), `minF/maxF/clampF/`
  `clamp01/minI/maxI/clampI`, константа `Pi32`.
- Типы и операции: `Vec2` (`vec2`, `zeros`, `addV2/subV2/mulV2/negV2`,
  `dotV2`, `lengthV2`, `normalizeV2`, `perpendicular`), `Vec3`, `Vec4`
  (`vec3/vec4`, `addV3/subV3/mulV3/negV3`, `dotV3`, `crossV3`, `lengthV3`,
  `normalizeV3`, `addV4/subV4/mulV4`), `Mat4` (column-major, `identity`,
  `matMul`, `matMulVec4`, `transpose`, `translation`, `scaling`, `rotation`,
  `rotationX/Y/Z`), `Quat` (`quatFromAxisAngle`, `normalizeQuat`, `quatMul`,
  `quatToMat4`), `radians`/`degrees`.
- Проекции `lookAt`, `perspective`, `orthographic` остались в `Comedia/math`
  (depth range `[0, 1]`, один потребитель); `Rect`/`Affine2` остаются в
  Cotext до `core/geom`.
- Cotext `base/math`, `base/geometry` и Cassets `svg/geometry` переведены на
  `core/math` через адаптеры старых имён; `Comedia/math` реэкспортирует
  `core/math` и оставляет проекции.
- Тесты: `tests/fixtures/core_math_scalars.conv`, `core_math_vec2.conv`,
  `core_math_mat.conv`, `core_math_quat.conv` в `group("e2e-lang")`.

### core/console и core/io: потоки и бинарные данные

- Печать в консоль вынесена из `core/io` в `core/console` (`println`,
  `eprintln`, те же C-символы `cvn_io_println`/`cvn_io_eprintln`);
  импорты в `stdlib`, `examples`, `tests` и `projects` переключены.
- Новый `core/io` — IO в духе Crystal: `ByteReader`/`ByteWriter` с примитивами
  `…Le/Be`, строками с префиксом длины и C-строками; `IO` (vtable-объект,
  `makeIO`), `ioReadSome`/`ioWrite`/`ioReadExact`/`ioReadAll`/`ioReadLine`;
  адаптеры памяти (`newMemIO`/`memIO`) и файла (`fileIO`); на один минор
  `core/io` реэкспортирует `println`/`eprintln` из `core/console`.
- Адаптер сокета — `core/fiber/netio` (`netIO`), только fiber-режим.
- Тесты: `tests/fixtures/io_binary.conv`, `io_stream.conv`, `io_net.conv`.

### Битовые операторы `& | ^ ~ << >>`

- В язык добавлены побитовые операторы `& | ^ ~ << >>` (C-синтаксис):
  приоритеты `* / %` → `+ -` → `<< >>` → `&` → `^` → `|` → сравнения →
  `and` → `or`, левоассоциативно; `~` — на уровне унарных (`lower` imm=4).
- Допустимы `int` и `intN`/`uintN` до 64 бит, оба операнда одного типа
  (литерал приводится ко второму операнду); `float`, `bool`, `distinct`,
  `enum`, `char`, `Rune` → `E-TYPE`; `int128`/`uint128` → `E-UNSUPPORTED`.
- Контракт сдвига: count маскируется `count & (bits-1)`; `<<` через
  беззнаковый тип, `>>` знакового — арифметический (`sar` в native,
  переносимый шаблон в C), беззнакового — логический; C и native дают
  одинаковый результат. В const-вычислении отрицательный count — ошибка.
- `sema` (типы и `evalConstExpr`), `cgen` и `native` поддерживают операторы;
  `and/or/not` остаются bool-only, `xor` зарезервирован и не является алиасом.
- Тесты: позитивная фикстура `tests/fixtures/bits_ops.conv` (все ширины,
  границы, const) и негативы `bits_bad_*.conv` в `tests/tester.nim`.
- Табличная эмуляция `core/bits` (`band/bor/bxor/shl/shr`) в stdlib не
  переносится.

### Режим `cvn check` и машинные диагностики для ИИ-агента

- Новая подкоманда `cvn check <entry.conv>`: стадии `build` до кодогенерации
  (модули → sema → HIR → эффекты → изоляция → пулы), без C-компилятора,
  рантайма и линковки; флаги разрешения модулей те же, что у `build`.
- Front-end вынесен из `driver.build()` в общую процедуру `runFrontEnd` —
  `build` и `check` идут одним конвейером и не расходятся.
- Флаг `--diagnostics=json` печатает в stdout документ схемы `cvn-diag-1`
  (`schema`, `errors[]`, `warnings[]`; поля `code/file/line/col/endLine/endCol`,
  `msg`, `hint`, зарезервированный `fixits: []`); человекочитаемое и прогресс —
  в stderr. Образец схемы — `tests/cvn-diag-1.sample.json`.
- Спаны ошибок парсера: `endCol` берётся из конца токена; у ошибок sema без
  спана `endLine=line`, `endCol=col`.
- Контракт кодов выхода: 0 — успех, 1 — диагностика компилятора, 2 — внутренняя
  ошибка компилятора, 64 — ошибка командной строки (`E-CLI`, неизвестная
  команда; раньше неизвестная команда отдавала 2, E-CLI — 1).
- Реестр `docs/error-codes.json` (схема `cvn-error-codes-1`), генератор
  `tools/gen_error_codes.py` с режимом `--check` для CI и подкоманда
  `cvn explain <E-...|W-...>` (описание из `docs/ERRORS.md` §11, сайты в
  компиляторе).
- Линт лишних `try` под флагом `--lint` (по умолчанию выключен):
  `W-TRY-REDUNDANT` — явный `try` в `{.propagate.}`-функции, `W-TRY-NESTED` —
  явный `try` внутри `try:`-региона; `try await` в них — такой же лишний `try`,
  как обычный. Добавлены `W-TRY-SEQUENCE` (две и более подряд инструкции с явным
  `try` в обычной `!T`-функции — сгруппировать в `try:`-регион и убрать `try`
  внутри) и `W-TRY-PROPAGATE` (в процедуре есть `try`, но нет реальной
  обработки ошибок — пометить `{.propagate.}` и убрать `try`/`try:`; для `main`
  не выдаётся). Явный `try` внутри `return` авто-разворачиванием не считается
  лишним. Новые виды
  сайтов не поднимаются в `E-PROPAGATE-IMPLICIT` при `--strict-propagate`.
- `docs/AGENT_GUIDE.md`: контракт команд, коды выхода, схема `cvn-diag-1`,
  цикл «check → правка → check», правила `{.propagate.}` и `try`.
- Фикстуры `lint_try.conv`, `lint_try_await.conv`; тесты тестера на `check`,
  JSON-документ, коды выхода, `explain`, линт и реестр.

### Нативный бэкенд: float через SSE и честные границы

- Float-арифметика больше не идёт целочисленными инструкциями: `float32`/
  `float64` в `+ - * /` считаются через `addss/addsd` и родню, унарный минус
  меняет знаковый бит (`xorps`/`xorpd`), а не дополняет до двух.
- Сравнения float — `ucomisd`/`comiss` с явной обработкой NaN: `<`, `<=`, `==`
  требуют PF=0, `!=` истинно на неупорядоченных значениях, `>`, `>=` уже
  отсекаются флагом CF.
- Конверсии: `float→int` через `cvttsd2si`/`cvttss2si`, `int→float` через
  `cvtsi2sd`/`cvtsi2ss`, `float32↔float64` через `cvtss2sd`/`cvtsd2ss`.
- Введена `classify(t)` — единая категория операнда; `hiBinary`, `hiUnary`,
  `hiConv` спрашивают её, а не текст операции.
- Float в параметрах и возврате процедур пока не поддержан: сборка
  останавливается `E-NATIVE-FLOAT` с именем процедуры, а не портит значения
  в целочисленных регистрах.
- `SHADOW_SPACE` назван константой, инвариант кадра проверяется в
  `ensureScratch`: раскладка не может съесть shadow space молча.
- Проба стека добавлена в `emitSpawnThunk`: кадр задачи ≥ 4096 больше не
  уходит в guard page.
- `emitEntry` больше не опирается на регистры загрузчика: `rcx`/`rdx`
  обнуляются, аргументы читает рантайм (`GetCommandLineW`); ложный комментарий
  «CRT зовёт main(argc, argv)» удалён.
- Новые фикстуры: `float_scalar.conv` (арифметика, сравнения, NaN, конверсии)
  и `args_count.conv` (счёт аргументов без регистров). Обе проходят на C и
  native.
- README и справка `cvn` описывают фактический статус `--backend=native`.
- Исправлены три класса дефектов нативного кодогена: `sizeof(enum)` теперь 8 как у C (`int64_t`), знаковые узкие `int8/16/32` загружаются `movsx/movsxd` (раньше `movzx` превращал `-5` в `4294967291`), wide-константы (`hiConstWide`) больше не падают `RangeDefect` в компиляторе (`cast[int64]` при упаковке константы).
- Нативный бэкенд генерирует деструкторы элементов `Seq` (`cvn_ed_*`) для object-элементов и передаёт их в `cvn_seq_destroy_ptr`; раньше ветка знала только string/wstring и передавала NULL. Утечки `table_string_key`/`collections` ушли: «без кода» 32 из 1804.
- В native добавлены отладочные хуки destroy (`cvn_dbg_destroy_begin/end`, только вне `--release`) и метки задач `cvn_task_mark` для `hiCall` и обратных переходов: `destroy_twice`, `alloc_destroy_after_free` и `pool_watchdog` проходят.
- В native-прогоне ограждены C-специфичные проверки тестера: стадии прогресса, выбор `.c`-юнитов рантайма и гранулярность рантайма — нативный путь не компилирует C.
- Нативный entry регистрирует домены-пулы: таблица `cvn_pool_spec` в `.rdata` и `cvn_exec_run_pools` вместо `cvn_exec_run_mode`, как в C-пути.
- `--gui` учитывается нативным путём: подсистема PE берётся из опций (2 — windows, 3 — console), а не жёстко пишется консольной.
- Регресс-инструменты: `tools/native/pe-validate.ps1` (заголовки PE, `.pdata`, `UNWIND_INFO`) и `tools/native/native-diff.ps1` (матрица C↔native: сборка, запуск, сравнение вывода с нормализацией адресов и времени, проверка образа).
- Полный нативный прогон: 30 падений из 1799 (было 291 из 1548 на снимке 13.12.2026). Разбивка: `без кода` 0, `E-NATIVE-OP` 17 (было 153), `E-LINK-SYMBOL` 5, `E-LINK-IMPORT` 4, `E-NATIVE-FLOAT` 2, `E-NATIVE-UNSUPPORTED` 2. Категория «без кода» обнулена: пустые destroy в `cvnrt_string.c`/`cvnrt_utf8.c` больше не отравляют поля (json double-destroy), `Seq[ptr object]` освобождается через `cvn_seq_destroy_ptr_objs`, fiber-рантайм поднимается для `core/fiber/signals` и `cvn_file_open_async`. `docs/native/test-exceptions.md` регенерирован 14.12.2026 по этому прогону.

### Домены-пулы, `spawn in` и `domain(...)`

- Декларации `domain` и `spawn in`: привязка задач к домену-пулу; workflow
  релиза и тесты доменов.
- Спецификации доменов `N` и `N%`, `cpu`, флаг `--cvn-nproc` для числа
  логических ядер.
- Динамические `domain(expr)`, `const`-спецификации и счётчики глубины пулов
  (`cvn_pool_depth`, `cvn_pool_depth_total`).

### HTTP: `freezeResponse`, аксепторы по доменам, ускорение

- `freezeResponse` в HTTP, аксепторы по доменам и правка индексов типов.
- Ускорение HTTP-пути и роутера, стенд `web_service`.
- Замеры на 512 соединениях и обновление бенчмарков.

### Фибер-рантайм: контекст, локи, таймеры, stealing lanes

- Ассемблерный переключатель контекста фибер и замеры парковки.
- Канал получил собственный лок; CI-гейты рантайма.
- Блокировки фибер-рантайма разведены на задачу, деку и пул.
- Воркеры переведены на event/семафор; воры обходят пачку задач.
- Отмена таймеров при раннем пробуждении; один fd делится между ждущими.
- Флаг `--fiber-stealing-lanes`, тесты лейнов и замеры фазы 4.
- Убран `g_lock` из фибер-рантайма; скрипты перенесены в `tools`.
- Флаг `--fiber-loop-workers`.

## 0.31.0

### Ошибки и отчётность

- Фикстуры, runtime и правки компилятора для `err_origin`/`err_fail`.
- Модуль `propreport` и фикстуры `err_propagate`.
- Бенчмарк `error_path`; обновлены документация и планы.

### FFI, динамические библиотеки и адреса

- Runtime, компилятор, stdlib и тесты динамических библиотек (`dynlib`);
  фикстура `dynlib_threads` и документация `TESTING.md`.
- Фикстуры `addr` и правки компилятора/тестера.
- Фикстуры ABI библиотек, алиасов, экспорта, фасадов и путей.

### Строки, формат и примеры

- Пример `fmt_print`, модуль `fmtparse` и план; правки runtime, `cgen`, `hir`,
  `lower`, `sema` и тестера.
- `wstring`: UTF-16-строка в компиляторе, runtime и stdlib.
- Рефакторинг примеров, примеры коллекций, echo, итераторов и потоков.
- Удалён устаревший план `convulsions-fmt-print-plan.html`.

### C-тулчейн и выбор бэкенда

- Флаг `--gui` для Windows GUI-подсистемы; общая холодная сборка кэша в e2e.
- Прагма `{.stdcall.}` для 32-битного Win32 API.
- Контракт C-тулчейна и выбор компилятора.
- Диалекты `clang` и `msvc`; проверка сборки `hello` вторым компилятором и под
  MSVC.
- Диспетчер бэкендов и заглушка `native`.
- Приёмка: справка, шесть команд, отметки.

### Нативный бэкенд x64

- COFF-эмиттер, пачка рантайма и линковка `ld`.
- Доведение до `objects.conv`: поля, объекты, `assert` и аргументы через стек.
- Поиск пачки рантайма независимо от текущего каталога.
- Собственный линкер COFF → PE32+ и режим `native` для тестера.
- Сравнение набора `tester` в двух бэкендах и исправление threads-проверки под
  native.
- `spawn`, JSON и аргументы на стеке в нативном бэкенде.

### Память и рантайм

- Освобождение `Seq` по указателю; закрыты ресурсы `linkbox`.
- Убрано двойное освобождение при остановке `linkbox`.

### Отладочная диагностика памяти

- Повторное освобождение в debug-сборке завершает процесс кодом 3 и печатает
  место выделения, первого и второго `free` (`runtime/cvnrt_debug.c`).
- Сайт вызова `free` передаётся из компилятора (`cvn_free_tagged`), старый
  `cvn_free_bytes` сохранён для C-рантайма.
- `destroy()` по уже освобождённому адресу ловится отдельно: `destroy of T
  after free` с местами `free` и `destroy`.
- Введён реестр уничтоженных адресов: повторный `destroy()` печатает
  `first destroy at` и `second destroy at`. Запись снимается при `free` и при
  новом выделении по тому же адресу, таблица фиксированного размера, при
  переполнении на выходе печатается счётчик `evictions`.
- `free` неотслеживаемого или чужого указателя различается с double free:
  `free of untracked pointer` и `free with wrong allocator`.
- Покрыт путь `cAllocator()` в debug-сборке и `initDebug(...)` в любом режиме.
  `page`/`arena`/`fixed`/`stack` индивидуальный `free` не отслеживают.
- В `--release` double free остаётся неопределённым поведением (на Windows —
  падение внутри кучи, `0xC0000374`); своего сообщения там нет по контракту.

### Тесты

- Новые фикстуры: `alloc_wrong_allocator.conv`, `alloc_untracked_free.conv`,
  `alloc_reuse.conv`; расширены проверки `destroy_twice.conv`.
- Полный прогон: 1983 проверки, провалов нет.

## 0.30.0

- Добавлен `Table[K, V]`; benchmark параллельной сортировки.
- Автоуничтожение (`autodestroy`), region-выражения; правки `sema`/`ast` и
  плана `io.md`.
- Файловый ввод-вывод: sync и async-путь (`file_async`), обновление `io.md`.
- Async I/O: заголовок `net/fiber/async`, переработка `file_async`, тесты.
- Модули `log` (включая `log_access` и `log_access_guaranteed`), `regex`,
  `panic`, `query`, `mime`, `html`, `fmt`, `random`, `time`, `base64`,
  `crypto`, `websocket`, `sqlite`, `sync`.
- TLS и пример HTTPS-сервера; signals, graceful shutdown и пример
  `graceful_server`.
- CLI-аргументы; очистка при ошибках (`error cleanup`) и тесты.
- Файловая система (`fs`) и пример `fs_walk`; distinct-типы и фикстуры типов.
- Роутер и контекст запроса (`router_context`), owned response, reason phrases,
  e2e-тесты HTTP.
- `when` (условная компиляция), `case`/`const`/`enum` и фикстуры.
- `atomic`, `threads`, `effects`, проверка чистоты; фикстуры fiber/thread.
- Модуль `isolation` и фикстуры параллелизма.
- Фибер-рантайм: парковка, idle/steal, каналы и stress-тесты, статистика,
  бенчмарки, AFD, echo/timer, fdwait/timer, TSan runner.
- Пулы фиберов (`fiber pools`) и C-тесты пулов.
- Профили потоков (`{.threads: threads.}`), raw-режим, `rawsync`/`thread`
  runtime, asyncfile/raw; переименование `raw` → `threads`/`os`, модули
  `fiber/*`, примеры threads/dll и документация THREADS-RAW.
- Массивы, `cast`/proc-values/FFI procptr, коды ошибок и error ABI, фикстуры
  `err_cleanup`.
- Каталог `projects/`, обновления документации, `WAY_TO_NIMEDIA.md`, tools и
  планы работ.

## Ранние версии (0.1.0–0.29.0)

- **0.29.0** — доработка инкрементальной компиляции; сокращена документация;
  стилизация вывода компилятора.
- **0.28.0** — инкрементальная компиляция.
- **0.27.0** — доработка деструкторов.
- **0.26.0** — унификация освобождения памяти.
- **0.24.0** — сборка с отладкой по умолчанию.
- **0.23.0** — доработан FFI.
- **0.22.0** — убран `taskAllocator`.
- **0.21.0** — макросы и работа с JSON.
- **0.20.0** — роутинг запросов.
- **0.19.0** — HTTP-сервер.
- **0.17.0** — концепт итератора.
- **0.16.0** — `Slice` для `Seq`.
- **0.15.0** — `seq`.
- **0.14.0** — прогресс компиляции; обновление документации.
- **0.13.0** — `Slice`.
- **0.12.0** — `channels`.
- **0.11.0** — улучшенная обработка ошибок.
- **0.10.0** — TCP-сокеты.
- **0.9.0** — Fibers.
- **0.8.0** — генерики.
- **0.7.0** — доработка `import`.
- **0.6.0** — отладка утечек.
- **0.5.0** — аллоцирование объектов.
- **0.4.0** — доработка аллокаторов.
- **0.3.0** — объекты.
- **0.1.0** — MVP (первый коммит).
