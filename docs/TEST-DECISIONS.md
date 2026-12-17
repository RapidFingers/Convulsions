# Реестр решений по тестам (этап 4 аудита)

Начат 17.12.2026. Одна строка на каждое действие с тестом или фикстурой.
Действия: `delete` (удалить), `wire-in` (подключить), `merge` (слить),
`keep-regression` (оставить как регрессию), `keep-owner` (использует инструмент).
Изменения тестов коммитятся вместе с этим файлом.

## Решения

| Фикстура / тест | Группа | Действие | Основание | Дата |
|---|---|---|---|---|
| `alloc_reuse.conv` | e2e-runtime | wire-in | не была упомянута нигде; живое поведение (переиспользование аллокатора). Исправлено `println` → `try println` под новый `core/console`; подключена в `tester.nim` | 17.12.2026 |
| `io_binary.conv` | e2e-runtime | wire-in | не была упомянута нигде; собиралась и проходила (`io-binary-ok`). Покрытие нового `core/io`; подключена в `tester.nim` | 17.12.2026 |
| `io_stream.conv` | e2e-runtime | wire-in | не была упомянута нигде; собиралась и проходила (`io-stream-ok`). Покрытие `core/io`; подключена в `tester.nim` | 17.12.2026 |
| `io_net.conv` | e2e-net | wire-in | не была упомянута нигде; собиралась и проходила (`io-net-ok`). Покрытие `netIO`; подключена в `tester.nim` | 17.12.2026 |
| `sockets_refused.conv` | e2e-net | wire-in | не была упомянута нигде; подключена негативным случаем к `socketNegatives` (exit 1, `error[Io]`) | 17.12.2026 |
| `args_count.conv` | — | keep-owner | использует `tools/native/native-diff.ps1`; в CI не запускается | 17.12.2026 |
| `float_scalar.conv` | — | keep-owner | использует `tools/native/native-diff.ps1`; в CI не запускается | 17.12.2026 |
| `threads_old_name.conv` | negatives | keep-regression | в негативном наборе ждёт `E-THREADS-MODE`: старые имена должны отклоняться | 17.12.2026 |
| `threads_old_raw.conv` | negatives | keep-regression | то же | 17.12.2026 |

## Проверенное основание

- Индекс ссылок: `tests/tmp/fixture-index.txt` (скрипт `tools/test-audit-index.ps1`).
- Импорты `from cycle_b import bee` и `from priv_mod import hidden` — не сироты, а модули фикстур.
- Активных вызовов `xfail` в `tests/tester.nim` — 0 (проверено 17.12.2026).
- После подключения: полный `build/tester` — 2073 проверки, 0 провалов, 0 xfail/xpass.

## Поиск устаревшего по смыслу (17.12.2026)

Сверено с `CHANGELOG.md` и `docs/LANGUAGE.md`: упоминания удалённых и устаревших фич (`taskAllocator`, `main(argc, argv)`, `W-POOL-DEPRECATED`) в `tests/tester.nim` и `tests/fixtures/*.conv` не найдены; `poolsize` встречается только в `pool_reserved_main.conv` и `pool_size_on_proc.conv` (негативы на старую прагму); `raw` — в основном байтовые данные, а `threads_old_raw.conv` оставлен как keep-regression. Активных вызовов `xfail` — 0. Тесты живых фич без ссылок подключены выше.

Открытый хвост: `tools/native/native-diff.ps1` в CI не запускается — решить, нужен ли он в гейтах.
