# Нативный бэкенд cvn: статус, числа и границы

Свой кодоген без C-компилятора в цикле сборки программы: HIR → x64 в COFF,
линковка `ld` по зафиксированному профилю, рантайм — предкомпилированная
пачка. C-бэкенд остаётся рабочим путём и единственным для релиза.

## Что уже работает

```
bin/cvn.exe build examples/hello.conv --backend=native -o build/hello.exe
build/hello.exe            # hello, convulsions, код возврата 0
```

Проверено: `hello.conv` собирается нативно (0,30 с) и печатает тот же текст
с тем же кодом возврата, что `--backend=c`. Мини-программа без вызовов
рантайма и печать литерала тоже проходят.

## Этапы плана

| Этап | Состояние | Что есть |
|---|---|---|
| 1. Замер и профиль линковки | готов | `docs/native/measurement.md`, `tools/native/cycle-bench.ps1`, `tools/native/ld-link-test.ps1`, `tools/native/link-profile.json` |
| 2. Пачка рантайма и ABI | готов | `tools/native/runtime-batch.ps1` (38 объектов на вариант), манифест «символ → объект», канарейка раскладки (54 записи, PASS), `docs/native/abi.md` |
| 3. COFF-эмиттер и ABI | частично | `src/cvnc/coff.nim` (секции, символы, REL32/ADDR64/SECREL), соглашение MS x64, кадр, слоты без регистрового аллокатора |
| 4. Данные и точки входа | частично | литералы `cvn_slit_*`, таблица диагов, `main` с `cvn_rt_init`/`cvn_rt_set_diag_table`/`cvn_rt_report_error`; `cvn_lib_init`, spawn-обвязка и JSON — нет |
| 5. Опкоды батчами | частично | вызовы, mov, константы, литералы, Result (`hiCheckResult`/`ExtractOk`/`ExtractErr`/`RetErrFrom`), `hiRet`/`hiRetVal`, `hiPathDestroy`/`hiDestroy`, простые `hiBinary`/`hiUnary`, `sizeof`/`alignof`/`offsetof`, указатели; остальное — `E-NATIVE-OP` |
| 6. Оба режима; DLL | не начат | fiber-примеры, spawn, threads-exe и DLL нативно не собираются |
| 7. Замер и регрессия | частично | `tools/native/native-smoke.ps1` (native против C на одном примере); `tester` не изменён |

## Числа (этап 1, фактические)

| Метрика | Значение |
|---|---:|
| Цикл из 20 пересборок пяти примеров (`--backend=c`, прогретый кэш) | **74,26 с** (3,71 с в среднем) |
| Одна сборка `hello.conv` на C | 0,584 с |
| Та же сборка с холодным кэшем | 14,68 с |
| `hello.conv` нативно (эмиттер + `ld` + пачка) | **0,30 с** |

Выигрыш даёт отсутствие компиляции C-объектов: в 0,56 с C-сборки сам cvn
занимает доли секунды, остальное — gcc и линковка. Натив убирает gcc из
цикла программы.

## Как запускать

```powershell
# один раз: пачка рантайма (gcc разрешён только здесь, при выпуске) и профиль
pwsh tools/native/runtime-batch.ps1

# сборка программы без C-компилятора
bin/cvn.exe build examples/hello.conv --backend=native -o build/hello.exe

# регрессия: native против C по stdout и коду возврата
pwsh tools/native/native-smoke.ps1

# канарейка раскладки и граничный тест линковки
pwsh tools/native/layout-canary.ps1
pwsh tools/native/ld-link-test.ps1
```

Пачка ищется в `build/native-rt/<fiber|threads>` (или `CVN_NATIVE_RT`),
профиль — `tools/native/link-profile.json` (или `CVN_LINK_PROFILE`).
Линкуются только те юниты пачки, чьи символы нужны программе: замыкание
считается по манифесту и таблицам символов объектов.

## Границы и известные ограничения

- **Нет оптимизаций**: качество кода хуже gcc, это осознанно.
- **Нет регистрового аллокатора**: каждый слот HIR — фиксированное смещение
  на стеке; кадр ограничен, глубокая рекурсия в fiber-стек может не влезть.
- **`cvn_task_mark` не эмитится**: точки в коде для watchdog в нативной
  сборке отсутствуют (диагностика fiber-задач беднее).
- **Больше четырёх аргументов** в вызове — `E-NATIVE-ABI`: передача через
  стек не реализована.
- **`hiCallPtr`, `hiPrint`, `hiConstWStr`, JSON, spawn/await** — `E-NATIVE-OP`.
- **`--lib` (DLL)** нативно не поддерживается: отказ `E-NATIVE-UNSUPPORTED`.
- **Релиз** остаётся на C-бэкенде и gcc.
- Раскладка импортированных типов (`cvn_allocator` и др.) — таблица в
  `src/cvnc/native.nim`; расхождение с `cvnrt.h` ловит канарейка при выпуске.

## Файлы

- `src/cvnc/coff.nim` — писатель и читатель COFF-объектов.
- `src/cvnc/native.nim` — HIR → x64: раскладка, кадр, инструкции, данные.
- `src/cvnc/backend.nim` — диспетчер бэкендов и нативная линковка `ld`.
- `src/cvnc/driver.nim` — ветка `--backend=native` (C-путь не менялся).
- `docs/native/measurement.md`, `docs/native/coverage.md`, `docs/native/abi.md`.
