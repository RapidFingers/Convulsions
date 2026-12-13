# Нативный бэкенд cvn: статус, числа и границы

Свой кодоген без C-компилятора в цикле сборки программы: HIR → x64 в COFF,
линковка `ld` по зафиксированному профилю, рантайм — предкомпилированная
пачка. C-бэкенд остаётся рабочим путём и единственным для релиза.

## Что работает

| Пример | Нативно | Сверка с C |
|---|---|---|
| `examples/hello.conv` | собирается, 0,30 с | stdout и код возврата совпали |
| `examples/objects.conv` | собирается | `objects-ok`, код возврата 0 |
| `tests/native/obj_min.conv` | собирается | значения, `shift` и `assert` совпали |

```
bin/cvn.exe build examples/objects.conv --backend=native -o build/objects.exe
build/objects.exe          # objects-ok
```

`error_levels.conv` собирается, но падает на запуске (access violation) —
этот пример ещё не закрыт; `fibers.conv`, `threads.conv` и DLL требуют
spawn-обвязки и этапа 6.

## Этапы плана

| Этап | Состояние | Что есть |
|---|---|---|
| 1. Замер и профиль линковки | готов | `docs/native/measurement.md`, `tools/native/cycle-bench.ps1`, `tools/native/ld-link-test.ps1`, `tools/native/link-profile.json` |
| 2. Пачка рантайма и ABI | готов | по 38 объектов на вариант, манифест «символ → объект», канарейка раскладки (54 записи, PASS), `docs/native/abi.md` |
| 3. COFF-эмиттер и ABI | готов (кроме probe кадра) | `src/cvnc/coff.nim` (писатель и читатель), MS x64, скрытый указатель возврата, аргументы через стек, кадр и слоты |
| 4. Данные и точки входа | частично | литералы, таблица диагов, `main`, инициализация и уничтожение объектов без C-функций; `cvn_lib_init`, spawn-обвязка и JSON — нет |
| 5. Опкоды батчами | частично | пути к полям, объекты (`hiObjInit`/`hiObjCreate`/`hiObjFree`), `hiAssert`, `hiFail`, `hiConv`, Result-опкоды, сравнения/деление/сдвиги, указатели; `hiCallPtr`, `hiPrint`, `hiConstWStr`, JSON, spawn — `E-NATIVE-OP` |
| 6. fiber, threads; DLL | не начат | — |
| 7. Замер и регрессия | частично | `tools/native/native-smoke.ps1` (native против C, hello и objects — PASS); полный `tester` — 1962 проверки, 0 xfail |

## Числа (этап 1, фактические)

| Метрика | Значение |
|---|---:|
| Цикл из 20 пересборок пяти примеров (`--backend=c`, прогретый кэш) | **74,26 с** (3,71 с в среднем) |
| Одна сборка `hello.conv` на C | 0,584 с |
| Та же сборка с холодным кэшем | 14,68 с |
| `hello.conv` нативно (эмиттер + `ld` + пачка) | **0,30 с** |

## Как запускать

```powershell
# один раз: пачка рантайма (gcc разрешён только здесь, при выпуске)
pwsh tools/native/runtime-batch.ps1

# сборка программы без C-компилятора
bin/cvn.exe build examples/objects.conv --backend=native -o build/objects.exe

# регрессия: native против C по stdout и коду возврата
pwsh tools/native/native-smoke.ps1
pwsh tools/native/native-smoke.ps1 -Example examples/objects.conv

# канарейка раскладки и граничный тест линковки
pwsh tools/native/layout-canary.ps1
pwsh tools/native/ld-link-test.ps1
```

Пачка ищется в `build/native-rt/<fiber|threads>` (или `CVN_NATIVE_RT`),
профиль — `tools/native/link-profile.json` (или `CVN_LINK_PROFILE`).
Поиск не зависит от текущего каталога: проверяются `runtime/native-rt`,
`runtime/../build/native-rt`, `bin/../build/native-rt`, текущий и родительский
каталоги. Поэтому `cvn build --backend=native examples/objects.conv` работает
и из корня репозитория, и из `examples/`; если пачки нет, `E-NATIVE-BATCH`
перечисляет проверенные пути.
Из пачки линкуются только нужные юниты: замыкание считается по манифесту
и таблицам символов COFF-объектов.

## Раскладка и объекты

`src/cvnc/native.nim` считает размеры и смещения сам: `cvn_string` — 40 Б,
`cvn_allocator` — 16 Б, Result — 8 + значение. Импортированные типы без полей
берутся из `KnownObjectLayout`; расхождение с `cvnrt.h` ловит канарейка.
Инициализация (`hiObjInit`) и уничтожение (`hiPathDestroy`/`hiDestroy`)
эмитятся кодом: строки — `cvn_str_empty`/`cvn_str_destroy`, объекты —
рекурсивно по полям, пользовательский деструктор вызывается по `cname`.

## Границы и известные ограничения

- **`error_levels.conv` падает** нативно (access violation): Result-опкоды и
  `try`/`catch`/`panic` ещё не доведены; C-бэкенд для него зелёный.
- **Нет оптимизаций** и регистрового аллокатора: качество кода хуже gcc.
- **`cvn_task_mark` не эмитится**: диагностика fiber-задач беднее.
- **`hiCallPtr`, `hiPrint`, `hiConstWStr`, JSON, spawn/await** — `E-NATIVE-OP`.
- **`--lib` (DLL)** — `E-NATIVE-UNSUPPORTED`; релиз остаётся на C-бэкенде.
- Кадр содержит 4 КиБ временной области; probe страниц не эмитится.

## Файлы

- `src/cvnc/coff.nim` — писатель и читатель COFF-объектов.
- `src/cvnc/native.nim` — HIR → x64: раскладка, пути к полям, объекты, данные.
- `src/cvnc/backend.nim` — диспетчер бэкендов и нативная линковка `ld`.
- `src/cvnc/driver.nim` — ветка `--backend=native`.
- `docs/native/measurement.md`, `docs/native/coverage.md`, `docs/native/abi.md`.
