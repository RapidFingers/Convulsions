# Карта секций tests/tester.nim по группам (этап 1)

Сгенерировано `tools/test-audit-index.ps1`, проверено 17.12.2026. Группы предварительные:
при разметке (этап 2) каждая секция получает имя группы в `group("…")`.

Всего заголовков `# --- …`: 120.

| Строка | Секция | Группа |
|---:|---|---|
| 18 | опциональные тайминги: CVN_TEST_TIMINGS=1 | служебное |
| 285 | числовые коды fail запрещены (Н1/Н2) | служебное |
| 381 | группы тестов | — разобрать вручную |
| 440 | e2e: --profile=user/kernel/system | e2e-lang |
| 616 | mbedtls (для core/fiber/tls) | служебное |
| 649 | объектный кэш C-рантайма для C-юнитов | служебное |
| 757 | unit: lexer | unit |
| 838 | unit: parser | unit |
| 1186 | integration: sema/lower | — разобрать вручную |
| 1252 | unit: --lib (библиотека без main) | unit |
| 1331 | e2e: hello | e2e-lang |
| 1380 | e2e: print/fmt | e2e-lang |
| 1432 | e2e: progress | e2e-lang |
| 1483 | гранулярность файлового I/O | e2e-runtime |
| 1506 | гранулярность файловой системы | e2e-runtime |
| 1518 | гранулярность времени | — разобрать вручную |
| 1530 | гранулярность случайности | e2e-runtime |
| 1541 | гранулярность crypto/base64 | e2e-runtime |
| 1573 | гранулярность serial lane | e2e-runtime |
| 1594 | гранулярность SQLite | e2e-runtime |
| 1604 | гранулярность логирования | e2e-runtime |
| 1617 | гранулярность регулярных выражений | e2e-runtime |
| 1630 | гранулярность сигналов и shutdown | e2e-runtime |
| 1643 | гранулярность аргументов CLI | cli-docs |
| 1656 | гранулярность TLS и mbedtls | e2e-net |
| 1704 | e2e: --emit-c | cache |
| 1727 | e2e: кэш (одна холодная сборка) | cache |
| 1856 | e2e: отрицательные | negatives |
| 1972 | e2e: два defer (LIFO) | e2e-lang |
| 1988 | C-юниты UTF-8 | c-units |
| 2006 | C-юнит динамических библиотек | c-units |
| 2027 | C-юниты аллокаторов | c-units |
| 2045 | C-юниты fiber | c-units |
| 2063 | C-юниты threads-потоков | c-units |
| 2081 | C-юниты thread-sync | c-units |
| 2099 | C-юниты sockets | c-units |
| 2117 | C-юнит channel | c-units |
| 2135 | C-юнит seq | c-units |
| 2153 | C-юнит файлы | c-units |
| 2171 | C-юнит файловая система | c-units |
| 2189 | C-юнит часы | c-units |
| 2207 | C-юнит sync | c-units |
| 2225 | C-юнит panic | c-units |
| 2243 | C-юнит случайность | c-units |
| 2261 | C-юнит логи | c-units |
| 2279 | C-юнит регулярные выражения | c-units |
| 2297 | C-юнит crypto (SHA-1) | c-units |
| 2315 | C-юнит base64 | c-units |
| 2333 | C-юнит WebSocket-кодека | c-units |
| 2351 | C-юнит serial-lane и задач | c-units |
| 2371 | C-юнит протокола парковки (этап 2) | c-units |
| 2394 | C-юнит этапа 5: простой и кража работы | c-units |
| 2452 | C-юнит этапа 7: домены-пулы | c-units |
| 2489 | C-юнит стоимости и жизненного цикла задачи | c-units |
| 2513 | C-юниты этапа 6: event loop (fd, таймеры) | c-units |
| 2603 | C-юнит атомиков | c-units |
| 2621 | C-юнит сигналов и shutdown | c-units |
| 2639 | C-юнит аргументов CLI | c-units |
| 2657 | C-юнит TLS | c-units |
| 2681 | e2e: файлы | e2e-runtime |
| 2727 | e2e: файловая система | e2e-runtime |
| 2755 | e2e: время | e2e-runtime |
| 2783 | e2e: типы и distinct | e2e-lang |
| 2798 | e2e: массивы | e2e-lang |
| 2810 | e2e: proc-values и cast | e2e-lang |
| 2882 | e2e: случайность | e2e-runtime |
| 2892 | e2e: HTML и строки | e2e-runtime |
| 2908 | e2e: static files | e2e-runtime |
| 2918 | e2e: when defined | e2e-lang |
| 3027 | e2e: const/enum/case | e2e-lang |
| 3056 | e2e: crypto, base64 и WebSocket | e2e-net |
| 3076 | e2e: serial lane, pure, lockfree, atomic | e2e-runtime |
| 3180 | e2e: примеры threads-режима | e2e-runtime |
| 3198 | e2e: негативы прагм/чистоты | negatives |
| 3250 | codegen/CLI: модель потоков и spawn | cli-docs |
| 3306 | codegen: threads без fiber-исполнителя | e2e-runtime |
| 3385 | e2e: --lib (разделяемая библиотека) | e2e-lang |
| 3475 | unit: модель потоков | unit |
| 3510 | e2e: owned response | e2e-lang |
| 3522 | e2e: recover panic | e2e-lang |
| 3534 | e2e: shutdown/timeout | e2e-runtime |
| 3547 | e2e: router context | e2e-net |
| 3557 | e2e: числа | e2e-lang |
| 3567 | e2e: SQLite | e2e-runtime |
| 3589 | e2e: логи | e2e-runtime |
| 3655 | e2e: регулярные выражения | e2e-runtime |
| 3683 | e2e: сигналы и shutdown | e2e-runtime |
| 3711 | e2e: аргументы командной строки | cli-docs |
| 3754 | e2e: TLS/HTTPS | e2e-net |
| 3773 | e2e: UTF-8 | e2e-lang |
| 3868 | e2e: сравнение строк и hash | e2e-lang |
| 3928 | e2e: объекты | e2e-lang |
| 3948 | e2e: аллокаторы | e2e-runtime |
| 3966 | e2e: аварии debug-аллокатора | e2e-runtime |
| 4042 | e2e: объекты и дженерики | e2e-lang |
| 4100 | e2e: import | e2e-lang |
| 4110 | e2e: библиотеки/export | e2e-lang |
| 4185 | e2e: generics | e2e-lang |
| 4223 | e2e: fiber | e2e-runtime |
| 4347 | e2e: детектор fiber-линии | e2e-runtime |
| 4391 | e2e: домены-пулы (этап 7) | e2e-runtime |
| 4545 | e2e: control flow | e2e-lang |
| 4562 | e2e: sockets | e2e-net |
| 4610 | e2e: ошибки | e2e-lang |
| 4685 | именованные коды (этап 1, Н1/Н2/Н3) | — разобрать вручную |
| 4704 | очистки (этап 2, Н15) | — разобрать вручную |
| 4797 | происхождение, сообщение и detail (этап 3, Н10) | — разобрать вручную |
| 4826 | C-юнит ABI ошибки | c-units |
| 5127 | e2e: producer/consumer | e2e-lang |
| 5145 | autodestroy | e2e-lang |
| 5180 | регионы | e2e-lang |
| 5215 | e2e: seq | e2e-lang |
| 5270 | e2e: Table | e2e-lang |
| 5294 | concepts/for | e2e-lang |
| 5329 | e2e: for по коллекциям | e2e-lang |
| 5408 | e2e: {.dynlib.} | e2e-lang |
| 5696 | e2e: version | cli-docs |
| 5703 | e2e: стиль ANSI | cli-docs |
| 5746 | примеры из документации про ошибки | cli-docs |
| 5810 | wire-in: core/io и фикстуры-сироты (этап 4 аудита, 17.12.2026) | — разобрать вручную |

## Индекс ссылок на фикстуры (referenced-by)

Полный индекс: `tests/tmp/fixture-index.txt`. Фикстур: 511; без единой ссылки: 0.

Сирот нет.

## Поля лога (зафиксировано этапом 1)

`ts, os, group, seconds, checks, failures, xfails, xpasses, mode (full/part), buildcache_hits, buildcache_misses, rtobj_built, rtobj_reused`; путь `tests/tmp/timings.jsonl`.

## Зависимости групп

- `e2e-net`: нужны gcc и mbedtls; без них — SKIP в лог, не зелёный.
- `c-units`: gcc + прогретый `tests/tmp/rtobj`.
- `cache`: не зависит от gcc, но намеренно холодная — локально редко, в CI всегда.
- `posix-rt`: WSL/Linux или CI job `posix`.
- `gates`: только CI job `windows`.
- `unit`, `negatives`, `e2e-lang`, `e2e-runtime`, `cli-docs`: gcc нужен для e2e-компиляции; unit — без gcc.

