# История изменений

## Не выпущено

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
  как обычный. Новые виды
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

## 0.31.0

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
