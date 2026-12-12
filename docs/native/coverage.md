# Покрытие HIR минимальным набором примеров

Этап 1 плана «свой кодоген»: какие опкоды `HirOp` реально встречаются в наборе из пяти
примеров, используемом для замера цикла. Это определяет батчи этапа 5: объём кодогена
определяют тесты, а остальное закрывается ошибкой `E-NATIVE-OP`.

- Дата снятия: 2026-12-12 23:44
- Компилятор: `D:\Workspace\NewStartups\Langs\Convulsions\bin\cvn.exe` (cvn 0.31.0)
- Команда: `bin\cvn.exe build <copy> --backend=c --dump-hir --quiet`
- Источник полного списка опкодов: `src/cvnc/hir.nim (enum HirOp)` — объявлено 64 опкодов
- Сырые дампы: `build/native-coverage/<name>.hir.txt`
- Скрипт: `tools/native/hir-coverage.ps1`

## Итог

- В наборе встречается **40** из 64 опкодов (63%); отсутствует **24**.
- Всего HIR-инструкций в наборе: **1218**.

## Режимы и объём по примерам

| Пример | Режим | Процедур в дампе | Инструкций | Уникальных опкодов |
|---|---|---|---:|---:|
| hello | fiber / profile=system | 1 | 25 | 11 |
| objects | fiber / profile=system | 7 | 340 | 26 |
| error_levels | fiber / profile=system | 13 | 459 | 32 |
| fibers | fiber / profile=system | 9 | 207 | 24 |
| threads | threads / profile=system | 8 | 187 | 24 |

## Опкод → сколько раз в каком примере

| Опкод | hello | objects | error_levels | fibers | threads | Всего |
|---|---:|---:|---:|---:|---:|---:|
| `hiLabel` | 4 | 22 | 75 | 31 | 30 | 162 |
| `hiRetErrFrom` | 4 | 22 | 46 | 28 | 28 | 128 |
| `hiConstInt` | · | 40 | 46 | 13 | 8 | 107 |
| `hiJmp` | 2 | 11 | 38 | 16 | 15 | 82 |
| `hiCall` | 3 | 19 | 27 | 14 | 15 | 78 |
| `hiBinary` | · | 25 | 38 | 7 | 4 | 74 |
| `hiMov` | 2 | 20 | 27 | 14 | 9 | 72 |
| `hiExtractErr` | 2 | 11 | 25 | 15 | 14 | 67 |
| `hiCheckResult` | 2 | 11 | 22 | 14 | 14 | 63 |
| `hiRet` | 1 | 9 | 19 | 10 | 8 | 47 |
| `hiPathGet` | · | 24 | 5 | 4 | 9 | 42 |
| `hiAssert` | · | 24 | 8 | 4 | 1 | 37 |
| `hiExtractOk` | 1 | 10 | 11 | 7 | 6 | 35 |
| `hiPathDestroy` | 2 | 18 | 3 | 5 | 1 | 29 |
| `hiPathSet` | · | 20 | 2 | 1 | 6 | 29 |
| `hiObjFree` | · | 20 | · | · | 7 | 27 |
| `hiConstStr` | 2 | 6 | 10 | 4 | 1 | 23 |
| `hiJmpIfFalse` | · | · | 16 | 2 | 1 | 19 |
| `hiRetVal` | · | 3 | 9 | 3 | 2 | 17 |
| `hiObjInit` | · | 10 | 1 | 2 | 3 | 16 |
| `hiConv` | · | · | 11 | · | · | 11 |
| `hiFail` | · | · | 6 | · | · | 6 |
| `hiObjCreate` | · | 5 | · | · | 1 | 6 |
| `hiStorePtr` | · | 3 | 1 | 1 | 1 | 6 |
| `hiAwait` | · | · | · | 5 | · | 5 |
| `hiSpawn` | · | · | · | 5 | · | 5 |
| `hiResultErrCode` | · | · | 3 | 1 | · | 4 |
| `hiStrLen` | · | 2 | 1 | 1 | · | 4 |
| `hiFuncRef` | · | · | 1 | · | 2 | 3 |
| `hiLoadPtr` | · | 2 | 1 | · | · | 3 |
| `hiConstU64` | · | · | 2 | · | · | 2 |
| `hiAddrSlot` | · | · | 1 | · | · | 1 |
| `hiCheckResultRegion` | · | · | 1 | · | · | 1 |
| `hiIsNull` | · | · | 1 | · | · | 1 |
| `hiOffsetof` | · | 1 | · | · | · | 1 |
| `hiPathAddr` | · | 1 | · | · | · | 1 |
| `hiPtrCast` | · | · | · | · | 1 | 1 |
| `hiPtrOffset` | · | · | 1 | · | · | 1 |
| `hiSizeof` | · | 1 | · | · | · | 1 |
| `hiStrPtr` | · | · | 1 | · | · | 1 |

`·` — опкода в этом примере нет.

## Топ-10 по частоте

| # | Опкод | Всего | Доля |
|---:|---|---:|---:|
| 1 | `hiLabel` | 162 | 13,3% |
| 2 | `hiRetErrFrom` | 128 | 10,5% |
| 3 | `hiConstInt` | 107 | 8,8% |
| 4 | `hiJmp` | 82 | 6,7% |
| 5 | `hiCall` | 78 | 6,4% |
| 6 | `hiBinary` | 74 | 6,1% |
| 7 | `hiMov` | 72 | 5,9% |
| 8 | `hiExtractErr` | 67 | 5,5% |
| 9 | `hiCheckResult` | 63 | 5,2% |
| 10 | `hiRet` | 47 | 3,9% |

## Опкодов в наборе нет

Всего 24. Для них этап 5 обязан отдавать `E-NATIVE-OP`, а не тишину:

- `hiConstWide`
- `hiConstFloat`
- `hiConstWStr`
- `hiPrint`
- `hiCallPtr`
- `hiDestroy`
- `hiStrEqual`
- `hiWStrEqual`
- `hiHash`
- `hiUnary`
- `hiCleanupFail`
- `hiErrDetail`
- `hiErrMessage`
- `hiErrOrigin`
- `hiAlignof`
- `hiJsonEncode`
- `hiJsonDecode`
- `hiJsonFree`
- `hiPtrLoad`
- `hiPtrStore`
- `hiArrayLit`
- `hiElemAddr`
- `hiReinterpret`
- `hiNop`
