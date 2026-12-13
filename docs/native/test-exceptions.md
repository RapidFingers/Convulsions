# Тесты компилятора в native: состояние и исключения

Снимок: 2026-12-13T14:52:36+03:00. Вариант пачки: `fiber`.

Команда:

```console
powershell -NoProfile -File tools/native/test-native.ps1
```

Итог: 291 проверок провалено (всего 1548), xfail 0, xpass 0

| Причина | Падений | Что это значит |
|---|---:|---|
| `E-NATIVE-OP` | 153 | опкод HIR не реализован нативным бэкендом |
| `без кода` | 93 | проверить вручную |
| `E-NATIVE-TYPE` | 23 | нет раскладки импортированного типа в KnownObjectLayout |
| `E-NATIVE-ABI` | 17 | расхождение ABI нативного кода с рантаймом |
| `E-LINK-SYMBOL` | 3 | символ не разрешён: dynlib-фикстуры вне объёма |
| `E-NATIVE-UNSUPPORTED` | 2 | режим вне объёма нативного бэкенда (--lib, DLL) |

## Список по причинам

### `E-NATIVE-OP` — 153

- print: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\fmt_print.conv — hiPrint не поддержан нативным бэкендом
- file async granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\file_async.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_file_async_main)
- fs granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\fs_basic.conv — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto)
- time granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\time_basic.conv — унарная операция '' не поддержана
- random granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\random_basic.conv — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8)
- crypto granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\crypto_basic.conv — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8)
- base64 granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\base64_basic.conv — унарная операция '' не поддержана
- lane granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\fiber_shared.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_shared_main)
- atomic granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\atomic_basic.conv — унарная операция '' не поддержана
- sqlite granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\sqlite_basic.conv — унарная операция '' не поддержана
- log granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\log_levels.conv — унарная операция '' не поддержана
- regex granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\regex_match.conv — унарная операция '' не поддержана
- signal granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\shutdown_flag.conv — унарная операция '' не поддержана
- file async: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_file_async_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_file_async_main
- file helpers: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_removeTree) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_removeTree
- fs basic: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto
- fs find: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto
- fs errors: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_removeTree) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_removeTree
- time basic: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- time format: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- time span: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- types_int.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_u16) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_u16
- types_float.conv: собирается (error[E-NATIVE-OP]: опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_float_main) — опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_float_main
- types_float32.conv: собирается (error[E-NATIVE-OP]: опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_float32_retLit) — опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_float32_retLit
- types_wide.conv: собирается (error[E-NATIVE-OP]: опкод hiConstWide не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_wide_main) — опкод hiConstWide не поддержан нативным бэкендом (cvn_m_tests_fixtures_types_wide_main
- distinct_basic.conv: собирается (error[E-NATIVE-OP]: преобразование в UserId не поддержано — преобразование в UserId не поддержано
- array_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_basic_sumArr) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_basic_sumArr
- array_enum.conv: собирается (error[E-NATIVE-OP]: опкод hiArrayLit не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_enum_main) — опкод hiArrayLit не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_enum_main
- array_edge.conv: собирается (error[E-NATIVE-OP]: опкод hiElemAddr не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_edge_main) — опкод hiElemAddr не поддержан нативным бэкендом (cvn_m_tests_fixtures_array_edge_main
- proc_values.conv: собирается (error[E-NATIVE-OP]: hiCallPtr не поддержан нативным бэкендом — hiCallPtr не поддержан нативным бэкендом
- cast_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiReinterpret не поддержан нативным бэкендом (cvn_m_tests_fixtures_cast_basic_main) — опкод hiReinterpret не поддержан нативным бэкендом (cvn_m_tests_fixtures_cast_basic_main
- addr_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- ffi_procptr: собирается (error[E-NATIVE-OP]: опкод hiReinterpret не поддержан нативным бэкендом (cvn_m_tests_fixtures_ffi_procptr_main) — опкод hiReinterpret не поддержан нативным бэкендом (cvn_m_tests_fixtures_ffi_procptr_main
- random basic: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8
- html_escape.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_u8) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_u8
- html_template.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- string_helpers.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- query_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- when os windows: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- when os other: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- const_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_const_basic_main) — опкод hiConstFloat не поддержан нативным бэкендом (cvn_m_tests_fixtures_const_basic_main
- case_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_case_basic_main) — опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_case_basic_main
- crypto_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8
- base64_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- fiber_shared.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_shared_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_shared_main
- fiber_parallel.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main
- pure_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pure_basic_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pure_basic_main
- lockfree_trusted.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_lockfree_trusted_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_lockfree_trusted_main
- parallel_buffer_split.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_buffer_split_sumRange) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_buffer_split_sumRange
- parallel_overlap.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_overlap_checkPair) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_overlap_checkPair
- parallel_parent_touch.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_parent_touch_touchInWindow) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_parent_touch_touchInWindow
- parallel_io_task.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_io_task_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_io_task_main
- parallel_alloc_task.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_alloc_task_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_alloc_task_main
- task_detached.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_task_detached_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_task_detached_main
- channel_stress.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_channel_stress_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_channel_stress_main
- atomic_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- os_common_imports.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- channel_stress(stats): собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_channel_stress_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_channel_stress_main
- parallel_buffer_split.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_buffer_split_sumRange) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_buffer_split_sumRange
- parallel_overlap.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_overlap_checkPair) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_overlap_checkPair
- parallel_parent_touch.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_parent_touch_touchInWindow) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_parent_touch_touchInWindow
- parallel_alloc_task.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_alloc_task_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_parallel_alloc_task_main
- fiber workers: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main
- workers alias: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main
- spawn flags: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main
- panic recovery: собирается (warning[W-CATCH-NO-ELSE]: catch без else: непокрытые коды уйдут вызывающему — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_panic_recovery_main)
- fmt basic: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_u8
- sqlite basic: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- sqlite example: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- log levels: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- regex match: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- shutdown flag: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- shutdown await: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_shutdown_await_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_shutdown_await_main
- wstring: собирается (error[E-NATIVE-OP]: hiConstWStr не поддержан нативным бэкендом — hiConstWStr не поддержан нативным бэкендом
- utf-validate: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- string ==: собирается (error[E-NATIVE-OP]: опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_string_equal_main) — опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_string_equal_main
- hash: собирается (error[E-NATIVE-OP]: опкод hiHash не поддержан нативным бэкендом (cvn_m_tests_fixtures_hash_basic_main) — опкод hiHash не поддержан нативным бэкендом (cvn_m_tests_fixtures_hash_basic_main
- alloc: пример собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\allocators.conv — унарная операция '' не поддержана
- alloc_debug_check_false.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- lib_qualified_ops.conv: собирается (error[E-NATIVE-OP]: опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_lib_qualified_ops_main) — опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_lib_qualified_ops_main
- fiber: пример собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\fibers.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main)
- fiber workers=1: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\fibers.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_examples_fibers_main)
- fiber_void.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_void_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_void_main
- fiber_many.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_many_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_many_main
- fiber_generic.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_generic_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_generic_main
- fiber_external.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_external_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_external_main
- fiber_object.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_object_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_object_main
- fiber_panic: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_panic_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_panic_main
- fiber_await_order: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_await_order_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_await_order_main
- fiber_await_parallel: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_await_parallel_sumTree) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_await_parallel_sumTree
- auto workers: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_lane_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_lane_main
- fiber_lane: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_lane_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_lane_main
- pool_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_basic_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_basic_main
- pool_await.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_await_dbSide) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_await_dbSide
- pool_channel.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_channel_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_channel_main
- pool_xfer.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_xfer_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_xfer_main
- pool_isolation: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_isolation_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_isolation_main
- pool_watchdog: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_watchdog_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_watchdog_main
- pools emit: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_basic_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_basic_main
- pools plain: сборка (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_parallel_main
- dump-pools: сборка (pools: count=2, cross-sites=1 — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_pool_basic_main)
- fiber_error: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_error_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_fiber_error_main
- err_propagate_spawn.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_propagate_spawn_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_propagate_spawn_main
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
- err_origin_task.conv: собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_task_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_origin_task_main
- producer-consumer: сборка workers=0 (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\producer_consumer.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_producer_consumer_main)
- producer-consumer: сборка workers=1 (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\producer_consumer.conv — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_fixtures_producer_consumer_main)
- err_cleanup_order.conv: собирается (warning[W-CATCH-NO-ELSE]: catch без else: непокрытые коды уйдут вызывающему — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_fixtures_err_cleanup_order_succeed)
- seq_basic.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int
- seq_initial.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int
- seq_grow.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int
- seq_slice.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int
- seq_ptr_destroy.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_seq_ptr_destroy_build) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_seq_ptr_destroy_build
- seq_bounds.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_seq_get_g_int
- seq_set_bounds.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int
- collections example: запуск (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_collections_seqDemo) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_collections_seqDemo
- collections example: stdout (got error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_collections_seqDemo) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_collections_seqDemo
- table_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- table_string_key.conv: собирается (error[E-NATIVE-OP]: опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_table_string_key_build) — опкод hiStrEqual не поддержан нативным бэкендом (cvn_m_tests_fixtures_table_string_key_build
- table null alloc: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_set_g_int
- option_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- iterators example: запуск (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_iterators_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_iterators_main
- iterators example: stdout (got error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_iterators_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_examples_iterators_main
- for_seq.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_seq_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_seq_main
- for_slice.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_slice_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_slice_main
- for_string.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_string_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_string_main
- for_buffer.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_buffer_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_buffer_main
- for_seq_control.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_seq_control_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_seq_control_main
- for_empty.conv: собирается (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_empty_main) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_tests_fixtures_for_empty_main
- file_io example: запуск (error[E-NATIVE-OP]: опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto) — опкод hiPtrLoad не поддержан нативным бэкендом (cvn_m_core_fs_walkInto
- time demo example: запуск (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- dynlib_basic.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- dynlib_core.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- dynlib_stdcall.conv: собирается (error[E-NATIVE-OP]: hiCallPtr не поддержан нативным бэкендом — hiCallPtr не поддержан нативным бэкендом
- ffi_outparam.conv: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- json basic: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int
- json nested: собирается (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int
- json option: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- json errors: собирается (error[E-NATIVE-OP]: опкод hiJsonDecode не поддержан нативным бэкендом (cvn_m_core_json_fromJson_g_cvn_m_tests_fixtures_json_errors_Point) — опкод hiJsonDecode не поддержан нативным бэкендом (cvn_m_core_json_fromJson_g_cvn_m_tests_fixtures_json_errors_Point
- json example: запуск (error[E-NATIVE-OP]: опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int) — опкод hiPtrStore не поддержан нативным бэкендом (cvn_m_core_seq_add_g_int
- http parser: собирается (error[E-NATIVE-OP]: унарная операция '' не поддержана — унарная операция '' не поддержана
- docs: пример 7 собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_7_work) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_7_work
- docs: пример 9 собирается (error[E-NATIVE-OP]: опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_9_main) — опкод hiSpawn не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_9_main
- docs: пример 14 собирается (error[E-NATIVE-OP]: опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_14_start) — опкод hiCleanupFail не поддержан нативным бэкендом (cvn_m_tests_tmp_doc_err_14_start

### `без кода` — 93

- progress: стадия 6
- progress verbose: команда cc
- progress verbose: temp
- runtime: alloc выбран
- runtime: file выбран для sync
- runtime: file выбран для async
- runtime: file_async выбран
- runtime: fiber выбран для async
- runtime: fs выбран
- runtime: fs тянет file для тестового файла
- runtime: time выбран
- runtime: random выбран
- runtime: crypto выбран
- runtime: base64 выбран
- runtime: ws выбран
- runtime: ws тянет crypto
- runtime: ws тянет base64
- runtime: ws тянет net
- runtime: lane тянет fiber
- runtime: atomic выбран
- runtime: sqlite выбран
- runtime: log выбран
- runtime: regex выбран
- runtime: signal выбран
- runtime: сигналы требуют executor (awaitShutdown)
- runtime: args выбран
- runtime: tls выбран
- runtime: tls требует net
- emit-c: main.c создан
- emit-c: заголовок создан
- emit-c: модульный C создан
- file sync: exit code () (got -1073741819, want 0)
- file sync: stdout (got , want file-sync-ok
- file async solo: exit code (error[Io]: i/o error
- file async solo: stdout (got error[Io]: i/o error
- mime_basic.conv: exit code () (got -1073741819, want 0)
- mime_basic.conv: stdout (got , want mime-basic-ok
- enum_basic.conv: exit code () (got -1073741819, want 0)
- enum_basic.conv: stdout (got , want enum-basic-ok
- enum_module.conv: exit code () (got -1073741819, want 0)
- enum_module.conv: stdout (got , want enum-module-ok
- case_control.conv: exit code () (got -1073741819, want 0)
- case_control.conv: stdout (got , want control-default
- case control test: exit code () (got -1073741819, want 0)
- case control test: stdout (got , want control-test
- threads units: cvnrt_thread.c выбран
- threads units: cvnrt_thread_sync.c выбран
- lib extra-c: код ошибки
- lib extra-c: сообщение о файле
- log file: exit code () (got -1073741819, want 0)
- log file: stdout (got , want log-file-ok
- log access guaranteed: exit code () (got -1073741819, want 0)
- log access guaranteed: all 2000 lines (got 0, want 2000)
- log access guaranteed: marker
- args utf8: exit code (panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\args_utf8.conv:14
- args utf8: stdout (got panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\args_utf8.conv:14
- gui: --gui — windows subsystem (got 3, want 2)
- obj_basic.conv: exit code (got 2, want 0)
- obj_basic.conv: stdout (got panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\obj_basic.conv:27
- lib_two_same.conv: exit code (panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_two_same.conv:9
- lib_facade_ns.conv: exit code (panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_facade_ns.conv:6
- lib_from_alias.conv: exit code (panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_from_alias.conv:9
- lib_facades_alias.conv: exit code (panic: assertion failed: D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_facades_alias.conv:9
- flow: exit code (got -1073741819, want 0)
- err_catch_continue.conv: exit code (got -1073741819, want 0)
- err_catch_continue.conv: stdout (got , want catch-continue-ok
- error_levels: запуск () (got -1073741819, want 0)
- error_levels: stdout (got , want error-levels-ok
- region_control.conv: exit code () (got -1073741819, want 0)
- region_control.conv: stdout (got , want continue-arm
- seq_slice_empty.conv: exit code (got -1073741819, want 0)
- seq_slice_empty.conv: stdout (got , want seq-slice-empty-ok
- seq_negative.conv: assert (got -1073741819, want 2)
- seq_slice_bounds.conv: assert (got -1073741819, want 2)
- seq_slice_start_negative.conv: assert (got -1073741819, want 2)
- seq null alloc: exit code (got -1073741819, want 1)
- seq null alloc: ошибка
- iterator_break_continue.conv: exit code (got -1073741819, want 0)
- iterator_break_continue.conv: stdout (got , want iterator-control-ok
- iterator_nested.conv: exit code (got -1073741819, want 0)
- iterator_nested.conv: stdout (got , want iterator-nested-ok
- file_io example: stdout
- file_io example: обход каталога
- time demo example: stdout
- slice: exit code (got -1073741819, want 0)
- slice: stdout (got , want slice-ok
- slice_bounds.conv: assert вне границ (got -1073741819, want 2)
- slice_buffer_bounds.conv: assert вне границ (got -1073741819, want 2)
- json example: stdout
- docs: пример 1 запускается ()
- docs: пример 4 запускается ()
- docs: пример 11 запускается ()
- docs: пример 12 запускается ()

### `E-NATIVE-TYPE` — 23

- ws granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\websocket_e2e.conv — неизвестна раскладка импортированного типа cvn_socket
- tls granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\tls_echo.conv — неизвестна раскладка импортированного типа cvn_socket
- static basic: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- websocket_e2e.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- ws echo example: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- shutdown_basic.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- http_timeout.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- graceful_shutdown.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- router context: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- shutdown accept: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- tls echo: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- https get: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- tls verify: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- sockets_echo.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- sockets_multi.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- sockets_eof.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- sockets_listen.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- sockets_bad_host.conv: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- echo example: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\echo.conv — неизвестна раскладка импортированного типа cvn_socket
- router basic: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- router e2e: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- http e2e: собирается (error[E-NATIVE-TYPE]: неизвестна раскладка импортированного типа cvn_socket — неизвестна раскладка импортированного типа cvn_socket
- http_server example: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\http_server.conv — неизвестна раскладка импортированного типа cvn_socket

### `E-NATIVE-ABI` — 17

- args granularity: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\args_parse.conv — больше четырёх параметров в cvn_m_core_args_copyPart
- static_security.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_string_substring — больше четырёх параметров в cvn_m_core_string_substring
- os_threads.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- os_panic.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- os_detach.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- os_cond.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- os_sem.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- os_once.conv: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_threads_thread_start — больше четырёх параметров в cvn_m_core_threads_thread_start
- example threads.conv: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\threads.conv — больше четырёх параметров в cvn_m_core_threads_thread_start
- example threads_sync.conv: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\threads_sync.conv — больше четырёх параметров в cvn_m_core_threads_thread_start
- example threads_panic.conv: собирается (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\examples\threads_panic.conv — больше четырёх параметров в cvn_m_core_threads_thread_start
- threads units: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\os_threads.conv — больше четырёх параметров в cvn_m_core_threads_thread_start
- http owned response: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_string_substring — больше четырёх параметров в cvn_m_core_string_substring
- regex groups: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_regex_regexGroupText — больше четырёх параметров в cvn_m_core_regex_regexGroupText
- args parse: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_args_copyPart — больше четырёх параметров в cvn_m_core_args_copyPart
- args errors: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_args_copyPart — больше четырёх параметров в cvn_m_core_args_copyPart
- args help: собирается (error[E-NATIVE-ABI]: больше четырёх параметров в cvn_m_core_args_copyPart — больше четырёх параметров в cvn_m_core_args_copyPart

### `E-LINK-SYMBOL` — 3

- dynlib_threads.conv: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_threads.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_threads_dynlib_add — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_threads_dynlib_add
- dynlib_missing: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_missing.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_missing — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_missing
- dynlib_missing_symbol: собирается (D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\dynlib_missing_symbol.conv:0:0: error[E-LINK-SYMBOL]: символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_symbol_missing — символ рантайма не найден в манифесте пачки: cvn_m_tests_fixtures_dynlib_missing_symbol_missing

### `E-NATIVE-UNSUPPORTED` — 2

- lib: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_export.conv — нативный бэкенд пока не собирает DLL
- lib export from: сборка (cvn: сборка D:\Workspace\NewStartups\Langs\Convulsions\tests\fixtures\lib_abi_facade.conv — нативный бэкенд пока не собирает DLL

## Как читать

Падение с `E-NATIVE-OP`, `E-NATIVE-TYPE` или `E-NATIVE-ABI` — это не дефект линкера:
линкер уже собрал и запустил то, что бэкенд сгенерировал. Такие фикстуры закрываются
этапами 5–6 плана кодогенерации. Появление `E-LINK-*` или падения без кода —
регрессия линкера, её разбирают до расширения списка.

Файл перезаписывается прогоном; дата выше — 2026-12-13.

