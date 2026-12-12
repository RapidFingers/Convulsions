# Этап 1: базовый замер цикла и профиль линковки

Цель этапа — знать, сколько стоит текущая сборка, и доказать, что объекты, сделанные
не gcc-драйвером, линкуются в рабочий exe. Ниже — фактические числа прогонов, а не оценка.

## Условия прогона

| Что | Значение |
|---|---|
| Дата прогона | 2026-12-12, 23:40:27–23:41:47 (+03:00) |
| Компилятор | `bin\cvn.exe`, cvn 0.31.0, `--backend=c` |
| C-компилятор | `C:\Users\VEgorov\.nimble\bin\gcc.exe` — gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| Машина | Intel64 Family 6 Model 158 Stepping 10, Windows 10.0.19041 |
| PowerShell | 5.1.19041.1645 |
| Кэш cc | **включён** (не отключался), прогрет перед измерениями: `кэш: 12 hit / 0 miss` |
| Набор | `examples/hello.conv`, `objects.conv`, `error_levels.conv`, `fibers.conv`, `threads.conv` |

Протокол харнесса `tools/native/cycle-bench.ps1`:

- примеры копируются в `build/native-bench/work/`, сам `examples/` не меняется;
- между итерациями в копию дописывается строка `# bench-edit iter=N at=HH:mm:ss.fff`;
- сборка: `bin\cvn.exe build <copy> -o build\native-bench\<name>.exe --backend=c --quiet`;
- прогон каждого exe с проверкой кода возврата 0 и непустого stdout;
- секунды итерации = сборка + прогон всех пяти примеров;
- перед измерениями — прогрев (по одному build+run на пример), затем замер кэша
  отдельной сборкой с `--verbose`.

## Таблица по итерациям

| # | Секунды цикла | Результат |
|---:|---:|---|
| 1 | 3,632 | ok |
| 2 | 3,521 | ok |
| 3 | 3,586 | ok |
| 4 | 3,691 | ok |
| 5 | 3,681 | ok |
| 6 | 4,717 | ok |
| 7 | 4,752 | ok |
| 8 | 3,574 | ok |
| 9 | 3,553 | ok |
| 10 | 3,587 | ok |
| 11 | 3,586 | ok |
| 12 | 3,527 | ok |
| 13 | 3,571 | ok |
| 14 | 3,597 | ok |
| 15 | 3,551 | ok |
| 16 | 3,448 | ok |
| 17 | 3,755 | ok |
| 18 | 3,461 | ok |
| 19 | 3,478 | ok |
| 20 | 3,991 | ok |

Провалов сборки и прогонов нет: 20 из 20 итераций — код возврата 0 и непустой stdout
у всех пяти примеров.

## Итог цикла

| Метрика | Значение |
|---|---:|
| Всего на 20 пересборок | **74,26 с** |
| Среднее на цикл | **3,71 с** |
| Медиана на цикл | **3,59 с** |
| Минимум / максимум | 3,45 с / 4,75 с |

Медиана ниже среднего: два выброса (4,72 и 4,75 с, итерации 6–7) тянут среднее вверх —
это машина, а не сборка: остальные 18 итераций лежат в узком коридоре 3,45–4,00 с.

## Сборка по примерам (внутри цикла, 20 замеров на пример)

| Пример | Среднее строительства | Медиана | Мин / макс |
|---|---:|---:|---|
| `hello` | 0,584 с | 0,573 с | 0,556 / 0,699 |
| `objects` | 0,608 с | 0,599 с | 0,578 / 0,736 |
| `error_levels` | 0,632 с | 0,612 с | 0,580 / 0,836 |
| `fibers` | 0,626 с | 0,587 с | 0,564 / 0,861 |
| `threads` | 0,555 с | 0,522 с | 0,504 / 0,892 |

## Отдельно одна сборка `hello.conv`

| Метрика | Значение |
|---|---:|
| Одна сборка в цикле (итерация 1) | **0,561 с** |
| Прогон того же exe | 0,119 с |
| Среднее по 20 сборкам | 0,584 с |
| Медиана по 20 сборкам | 0,573 с |
| Та же сборка с холодным кэшем (`--no-cache`) | 14,68 с |

Разница в 25 раз между прогретым кэшем и `--no-cache` — целиком компиляция 12 C-объектов
рантайма и модулей. Это и есть та статья, которую этап 2 (предкомпилированный рантайм)
убирает из цикла; собственно кодоген cvn в этих 0,56 с занимает доли секунды (см. шаги
`[1/6]`–`[5/6]` в `--verbose`: 0,003 + 0,002 + 0,001 + 0,000 + 0,004 с).

## Граничный тест без cc: линковка `ld` по профилю

`tools/native/ld-link-test.ps1`, пример `examples/hello.conv`:

| Шаг | Результат |
|---|---|
| `cvn build --backend=c --no-cache --keep-temp --verbose` | exit 0, 14,58 с |
| Временный каталог | `C:\Users\VEgorov\AppData\Local\Temp\cvn-eEUdmCSn` |
| Объектов передано в `ld` | 12 |
| `ld` по профилю | `c:\users\vegorov\.choosenim\toolchains\mingw64\x86_64-w64-mingw32\bin\ld.exe`, exit 0, 0,28 с |
| Прогон cc-сборки | exit 0, 0,14 с, stdout `hello, convulsions` |
| Прогон ld-сборки | exit 0, 0,12 с, stdout `hello, convulsions` |
| **Вердикт** | **PASS** — stdout и код возврата совпали |

Отчёт прогона: `build/native-ld-test/ld-link-test-result.json`.
Вывод `ld` при провале печатается скриптом; здесь провала нет.

## Профиль линковки

`tools/native/link-profile.json` снят с `gcc -###` на реальной команде линковки
(`gcc -o <exe> <12 .o> -Wl,--gc-sections -lws2_32`), разобран в шаблон аргументов `ld`:

| Что | Значение |
|---|---|
| `ld` | `<sysroot>\x86_64-w64-mingw32\bin\ld.exe` (`COMPILER_PATH` collect2) |
| Флаги | `-m i386pep -Bdynamic` |
| CRT | `crt2.o` → `crtbegin.o` → (программные `.o`) → `crtend.o` |
| Каталоги `-L` | 6 записей, 4 уникальных: `lib\gcc\x86_64-w64-mingw32\11.1.0`, `lib\gcc`, `x86_64-w64-mingw32\lib`, `lib` (повторы — из-за `../..` в путях gcc) |
| Библиотеки (порядок) | 20 записей: `-lws2_32` (добавляет cvn) `-lmingw32 -lgcc -lgcc_eh -lmoldname -lmingwex -lmsvcrt -lkernel32 -lpthread -ladvapi32 -lshell32 -luser32 -lkernel32`, затем весь набор gcc повторён без `-lpthread -ladvapi32 -lshell32 -luser32` перед `crtend.o` |
| Точка входа | `mainCRTStartup`, RVA подтверждён: `objdump -f` (start address `0x140001125`) совпал с символом `T mainCRTStartup` в `nm` |

Точный порядок библиотек — в `libraries` профиля; шаблон аргументов — в `ldArgsTemplate`
(плейсхолдеры `{output}`, `{crt2}`, `{crtbegin}`, `{objects}`, `{crtend}`).

## Найденные факты и расхождения

1. **`gcc` в PATH — шим nimble.** `Get-Command gcc` даёт
   `C:\Users\VEgorov\.nimble\bin\gcc.exe`, тогда как настоящий компилятор —
   `C:\Users\VEgorov\.choosenim\toolchains\mingw64\bin\gcc.exe`. Профиль и тест на это
   не опираются: `ld` берётся из sysroot по пути `crt2.o`, а не из PATH
   (`ld` в PATH — тоже шим, `C:\Users\VEgorov\.nimble\bin\ld.exe`).
2. **`preprocess failed: cvnrt_tls.c`** — `--verbose` печатает эту строку на каждой
   сборке `hello.conv`, после чего объект `cvnrt_tls.c` в списке `compile:` не появляется
   и в линковку не попадает. Сборка при этом успешна и падения нет, но строка выглядит
   как проглоченная ошибка препроцессинга — стоит проверить отдельно.
3. **`--no-cache` не ускоряет, а замедляет**: это полный пересбор рантайма (14,68 с),
   поэтому граничный тест `ld` сознательно идёт через `--no-cache --keep-temp`, а
   харнесс цикла — с прогретым кэшем.
4. **Одна итерация — это пять сборок**, а не одна: 3,71 с среднего при 0,58 с на
   сборку `hello`. Для сравнения с нативным путём на этапе 5 цифра на цикл
   (3,71 с медиана 3,59 с) и есть эталон.
5. **Покрытие HIR — 40 из 64 опкодов** на наборе (`docs/native/coverage.md`), то есть
   24 опкода нативному кодогену в минимальном наборе не нужны; их надо закрыть
   ошибкой `E-NATIVE-OP`, а не реализовывать вслепую.

## Воспроизведение

```powershell
# из корня репозитория
powershell -NoProfile -ExecutionPolicy Bypass -File tools\native\cycle-bench.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools\native\ld-link-test.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools\native\hir-coverage.ps1
```

Артефакты: `build\native-bench\results.json`, `build\native-ld-test\ld-link-test-result.json`,
`build\native-coverage\*.hir.txt` и `coverage.json`, `tools\native\link-profile.json`.
