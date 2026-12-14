# Тесты компилятора в native: состояние и исключения

Снимок: 2026-12-14T16:43:13+03:00. Вариант пачки: `fiber`.

Команда:

```console
powershell -NoProfile -File tools/native/test-native.ps1
```

Итог: 51 проверок провалено (всего 1799), xfail 0, xpass 0

| Причина | Падений | Что это значит |
|---|---:|---|
| `без кода` | 21 | проверить вручную |
| `E-NATIVE-OP` | 17 | опкод HIR не реализован нативным бэкендом |
| `E-LINK-SYMBOL` | 5 | символ не разрешён: dynlib-фикстуры вне объёма |
| `E-LINK-IMPORT` | 4 | импорт не найден в карте |
| `E-NATIVE-FLOAT` | 2 | проверить вручную |
| `E-NATIVE-UNSUPPORTED` | 2 | режим вне объёма нативного бэкенда (--lib, DLL) |

## Список по причинам

### `без кода` — 21

- file async solo: exit code (error[Io]: i/o error
- file async solo: stdout (got error[Io]: i/o error
- shutdown flag: exit code () (got -1073741819, want 0)
- shutdown flag: stdout (got , want shutdown-flag-ok
- alloc-destroy-after-free: код 3 () (got 0, want 3)
- alloc-destroy-after-free: тип
- alloc-destroy-after-free: сайт free
- alloc-destroy-after-free: сайт destroy
- destroy-twice: код 3 () (got 0, want 3)
- destroy-twice: тип
- destroy-twice: место первого destroy
- destroy-twice: место второго destroy
- pool_watchdog: напечатана точка в коде
- seq_ptr_destroy.conv: exit code (got 2, want 0)
- seq_ptr_destroy.conv: stdout (got [debug allocator] leaked 6 block(s), 159 byte(s)
- json nested: exit code (got 3, want 0)
- json nested: stdout (got {"name":"Bob","address":{"city":"Moscow","zip":101},"nick":"bobby","scores":[10,20]}
- json errors: exit code (got 3, want 0)
- json errors: stdout (got allocator error: destroy of string twice
- json example: запуск ({"name":"Bob","address":{"city":"Moscow","zip":101},"nick":"bobby","scores":[10,20]}
- json example: stdout

### `E-NATIVE-OP` — 17

- print: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\fmt_print.conv — hiPrint не поддержан нативным бэкендом
- distinct_basic.conv: собирается (error[E-NATIVE-OP]: преобразование в UserId не поддержано — преобразование в UserId не поддержано
- wstring: собирается (error[E-NATIVE-OP]: hiConstWStr не поддержан нативным бэкендом — hiConstWStr не поддержан нативным бэкендом
- err_cleanup_overwrite: собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_overwrite_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_overwrite_work
- err_cleanup_overwrite emit-c: сборка (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_overwrite_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_overwrite_work
- err_cleanup_all_run: собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_all_run_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_all_run_work
- err_cleanup_success_path: собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_success_path_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_success_path_work
- err_cleanup_two_failures: собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_two_failures_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_two_failures_work
- err_cleanup_local_catch: собирается (warning[W-CATCH-NO-ELSE]: catch без else: непокрытые коды уйдут вызывающему — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_local_catch_work)
- err_origin_message.conv: собирается (error[E-NATIVE-OP]: опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_message_main) — опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_message_main
- err_origin_default.conv: собирается (error[E-NATIVE-OP]: опкод hiErrMessage не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_default_main) — опкод hiErrMessage не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_default_main
- err_origin_runtime.conv: собирается (error[E-NATIVE-OP]: опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_runtime_main) — опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_runtime_main
- err_origin_wrapped.conv: собирается (error[E-NATIVE-OP]: опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_wrapped_main) — опкод hiErrDetail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_wrapped_main
- err_origin_task.conv: собирается (error[E-NATIVE-OP]: опкод hiErrMessage не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_task_main) — опкод hiErrMessage не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_task_main
- err_cleanup_order.conv: собирается (warning[W-CATCH-NO-ELSE]: catch без else: непокрытые коды уйдут вызывающему — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_order_succeed)
- docs: пример 7 собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_7_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_7_work
- docs: пример 14 собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_14_start) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_14_start

### `E-LINK-SYMBOL` — 5

- dynlib_basic.conv: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_basic.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_basic_dynlib_name — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_basic_dynlib_name
- dynlib_stdcall.conv: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_stdcall.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_stdcall_addNumbers — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_stdcall_addNumbers
- dynlib_threads.conv: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_threads.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_threads_dynlib_add — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_threads_dynlib_add
- dynlib_missing: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_missing.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_missing — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_missing
- dynlib_missing_symbol: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_missing_symbol.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_symbol_missing — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_symbol_missing

### `E-LINK-IMPORT` — 4

- ffi_procptr: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\ffi_procptr.conv:0:0: error[E-LINK-IMPORT]: внешний символ не найден в карте импортов: probe_fn_addr — внешний символ не найден в карте импортов: probe_fn_addr
- tls echo: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\tls_echo.conv:0:0: error[E-LINK-IMPORT]: внешний символ не найден в карте импортов: mbedtls_strerror — внешний символ не найден в карте импортов: mbedtls_strerror
- https get: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\https_get.conv:0:0: error[E-LINK-IMPORT]: внешний символ не найден в карте импортов: mbedtls_strerror — внешний символ не найден в карте импортов: mbedtls_strerror
- tls verify: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\tls_verify_fail.conv:0:0: error[E-LINK-IMPORT]: внешний символ не найден в карте импортов: mbedtls_strerror — внешний символ не найден в карте импортов: mbedtls_strerror

### `E-NATIVE-FLOAT` — 2

- types_float.conv: собирается (error[E-NATIVE-FLOAT]: float-параметр #1 (cvn_m_tests_fixtures_types_float_retF) не поддержан — float-параметр #1 (cvn_m_tests_fixtures_types_float_retF
- types_float32.conv: собирается (error[E-NATIVE-FLOAT]: float-параметр #1 (cvn_m_tests_fixtures_types_float32_takeF32) не поддержан — float-параметр #1 (cvn_m_tests_fixtures_types_float32_takeF32

### `E-NATIVE-UNSUPPORTED` — 2

- lib: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_export.conv — нативный бэкенд пока не собирает DLL
- lib export from: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_abi_facade.conv — нативный бэкенд пока не собирает DLL

## Как читать

Падение с `E-NATIVE-OP`, `E-NATIVE-TYPE` или `E-NATIVE-ABI` — это не дефект линкера:
линкер уже собрал и запустил то, что бэкенд сгенерировал. Такие фикстуры закрываются
этапами 5–6 плана кодогенерации. Появление `E-LINK-*` или падения без кода —
регрессия линкера, её разбирают до расширения списка.

Файл перезаписывается прогоном; дата выше — 2026-12-14.

