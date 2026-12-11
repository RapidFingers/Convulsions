# Результаты: стоимость пути ошибки (Convulsions)

Сгенерировано: 2026-12-10 16:54:32 +03:00

## Окружение

| Параметр | Значение |
|---|---|
| os | Майкрософт Windows 10 Pro |
| cpu | Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz |
| physicalCores | 6 |
| logicalCores | 12 |
| ramGb | 31.9 |
| convVersion | cvn 0.31.0 |
| gccVersion | gcc.exe (MinGW-W64 x86_64-posix-seh, built by Brecht Sanders) 11.1.0 |
| commit | 1ca59cd |
| date | 2026-12-10 16:54:32 +03:00 |

## Сборка

- `bin/cvn build bench/error_path/error_path.conv --release -o build/error_path`
- ядра (`step`/`failWith`/`maybe`/`cleanN`) — в отдельном модуле `kernels.conv`:
  без LTO gcc не инлайнит их в циклы, замер отражает реальный вызов.

## ABI ошибки

| Величина | Байт |
|---|---:|
| `cvn_error` | 8 |
| `!int` | 16 |
| `!ptr` | 16 |
| `!string` | 48 |

## Медианы (повторов на точку: 5)

| Вариант | метрика | медиана, нс | min | max | повторов |
|---|---|---:|---:|---:|---:|
| call | ps_per_op | 1.24 | 0.94 | 1.26 | 5 |
| catch1-first | ps_per_error | 2.35 | 2.35 | 2.35 | 5 |
| catch1-last | ps_per_error | 2.35 | 2.35 | 2.35 | 5 |
| catch4-first | ps_per_error | 2.35 | 2.35 | 3.10 | 5 |
| catch4-last | ps_per_error | 2.35 | 2.35 | 3.15 | 5 |
| catch13-first | ps_per_error | 3.15 | 2.35 | 3.15 | 5 |
| catch13-last | ps_per_error | 3.90 | 3.10 | 3.90 | 5 |
| mix0 | ps_per_op | 2.35 | 2.35 | 3.15 | 5 |
| mix1 | ps_per_op | 2.35 | 2.35 | 3.15 | 5 |
| mix100 | ps_per_op | 3.10 | 3.10 | 3.90 | 5 |
| cleanup1-ok | ps_per_op | 15.60 | 15.60 | 17.20 | 5 |
| cleanup1-err | ps_per_op | 17.20 | 17.20 | 18.80 | 5 |
| cleanup3-ok | ps_per_op | 45.30 | 43.70 | 48.50 | 5 |
| cleanup3-err | ps_per_op | 45.30 | 45.30 | 46.90 | 5 |
| cleanup7-ok | ps_per_op | 109.40 | 104.70 | 112.50 | 5 |
| cleanup7-err | ps_per_op | 104.70 | 100.00 | 107.80 | 5 |
| task | ps_per_error | 550.00 | 545.00 | 550.00 | 5 |

## Размер сгенерированного C (очистки)

| defer-ов | байт C |
|---:|---:|
| 1 | 4602 |
| 3 | 6170 |
| 7 | 9329 |

## Проверки

- [x] все прогоны завершились и выдали метрики — 85 прогонов
- [x] ни один прогон не упирается в разрешение таймера (elapsed_ms > 0) — все прогоны >= 1 мс
- [x] ok=1 во всех прогонах — программа подтвердила выполнение
- [x] контрольные суммы совпадают с расчётными — суммы совпали с расчётными
- [x] ABI ошибки: cvn_error=8, !int/!ptr=16, !string=48 — error=8, int=16, ptr=16, string=48
- [x] стоимость ошибки измерима: ns/error > ns/op(call) — ns/op=0.940, ns/error(catch13-first)=2.350
- [x] happy path не зависит от доли ошибок (mix 1% в модели) — mix0=2.350, mix1=2.350, порог 2.497 (0.02 x ns/error)
- [x] 100% ошибок не дешевле 1% — mix1=2.350, mix100=3.100
- [x] диспетчеризация catch 13 ветвей <= 3x одной ветви — catch1=2.350, catch13-first=2.350, порог 3x
- [x] регресс happy path относительно baseline (допуск 5%/10%) — happy path в пределах допуска (5% call/mix0, 10% cleanup)

## Итог

Все проверки пройдены.

`ns/op` и `ns/error` считаются как `elapsed_ms * 1_000_000 / n`:
разрешение `monotonicMillis` — 1 мс, поэтому N выбраны так, чтобы прогон
занимал десятки-сотни миллисекунд (при 50 млн вызовов шаг — 0.02 нс).
