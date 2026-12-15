# Фаза 0: базис регрессий (снят до правок Фазы 1)

Дата съёма: 2026-12-15. Все замеры выполнены на одном хосте до изменения
`runtime/cvnrt_fiber.c` и `runtime/cvnrt_tls.c`.

## Окружение

- Windows 10 Pro 19042, Intel Core i7-8700, 6 физических ядер / 12 логических,
  MinGW-w64 gcc 11.1.0, Nim 2.2.12 (Windows-компилятор `bin/cvn.exe`).
- WSL2 Ubuntu 22.04, 12 vCPU, gcc 11.4.0, Nim 2.4.2 (Linux-компилятор
  `bin/cvn_fp0` собран из текущего `src/cvn.nim`).

## Базовые замеры

### Переключение контекста (`scripts/bench_context_switch.c`, 200000 кругов = 400000 переключений)

| Платформа | Механизм | ns/переключение (3 прогона) |
|---|---|---:|
| WSL2 Linux x86-64 | `swapcontext` (glibc 2.35) | 373.69 / 371.84 / 373.36 |
| Windows x86-64 | `SwitchToFiber` | 29.81 / 27.83 / 27.26 |

Примечание: заявленные в ревью 188 нс получены на glibc 2.41; здесь WSL
даёт 373 нс. Целевой гейт Фазы 1 — < 100 нс/переключение — от этого не
зависит.

### `bench/fiber_spawn` (stackless, 20000 пар, медиана 3 повторов)

| Воркеров | k=1 (пинг-понг), µs | k=8 (пачка), µs |
|---:|---:|---:|
| 1 | 1.000 | 0.750 |
| 2 | 1.000 | 0.750 |
| 4 | 0.750 | 0.800 |
| 12 | 1.000 | 3.100 |

### `bench/fiber_park` (настоящая фибра + парковка на `await`, env=17×int, result=17×int > 128 Б)

`BENCH_N=20000`, 3 повтора:

| Воркеров | us_per_op_milli (3 повтора) | медиана, µs |
|---:|---|---:|
| 1 | 1550 / 1600 / 800 | 1550 |
| 2 | 1550 / 1550 / 750 | 1550 |
| 4 | 1550 / 1550 / 1550 | 1550 |
| 12 | 1550 / 1600 / 1550 | 1550 |

### `bench/echo_server`, 512 соединений, 50 сообщений, 64 Б

| Платформа | Воркеров | qps | p50, µs | p99, µs |
|---|---:|---:|---:|---:|
| WSL2 POSIX | 1 | 25888.365 | 18764 | 49553 |
| WSL2 POSIX | 12 | 21162.856 | 21385 | 100005 |
| Windows | 1 | 49027.7 | 10217 | 12867 |
| Windows | 12 | 41520.2 | 11738 | 15807 |

Сырые результаты: `bench/echo_server/results_{posix,windows}_fp0_w{1,12}.*`.

### Гейты тестов до правок

`sh tests/rt/run_posix.sh` в WSL2 — все 15 C-юнитов зелёные (`test_fiber`,
`test_lane`, `test_park`, `test_channel`, `test_sync`, `test_thread`,
`test_thread_sync`, `test_net`, `test_idle`, `test_steal`, `test_fdwait`,
`test_timer_batch`, `test_pool`, `test_dynlib`, `test_error_abi`), strace
`epoll_ctl: 19 на 18 взведений` — в пределах wake-fd. `test_tls` в этот
скрипт не входит и требует mbedtls.

## Целевые числа фаз

- Фаза 1: переключение контекста < 100 нс; RSS возвращается; нет mmap-churn.
- Фаза 2/4: 12-воркерный `fiber_park` и `fiber_spawn` ≤ 1.3× от 1 воркера.
- Фаза 3/4: POSIX echo 512 соединений на N воркерах — p50 < 18.9 мс,
  qps растёт относительно `fp0_w1`/`fp0_w12`.

## Продолжение 2026-12-15: Фаза 1 (закрытие) и Фаза 2 (p2-3, p2-4)

- `scripts/check_asm_context.sh`: в `cvn_asm_switch` нет `syscall` и `swapcontext`.
- asm-переключатель x86-64: 7.4 нс/переключение; `fiber_park` 3.6 µs (ucontext) → 0.9–0.95 µs (asm).
- `p0-3`: добавлен `.github/workflows/runtime-gates.yml` (POSIX-гейт + echo; Windows `nimble test` + channel_pingpong + echo). Локально POSIX-гейт зелёный, Windows-сборка и `test_fiber`/`test_park` пройдены; GitHub Actions не запускался.
- `p2-3`: удалён `g_all_tasks` из spawn/release; записи задач — из per-worker freelist (256 блоков, 64-байт aligned); shutdown дренит freelist воркеров. `fiber_park` asm 900–950 нс/оп.
- `p2-4`: блоки задач и `g_workers` выделяются 64-байт aligned; `state/refs`, `next/prev`, `waiters`, `fiber`, `busy_*` разнесены по кэш-линиям.
- POSIX-гейт (`tests/rt/run_posix.sh`): все 15 C-юнитов зелёные; asm-подмножество (park, idle, fiber, channel, steal, lane, fdwait, timer_batch) зелёное.
- `scripts/check_stack_rss.c`: RSS после 64 глубоких задач 3180 → 4500 КБ (Δ 1.32 МБ).
- Не сделано: p2-1 (per-worker деки и разбиение `g_lock`), фазы 3–4. Поддерживается только x86-64 (по требованию текущего этапа).

## Продолжение 2026-12-15: Фаза 2 (p2-2)

- `runtime/cvnrt_channel.c`: у канала собственный `atomic_flag`-лок; быстрые `send`/`recv`/`close` без ждущих не берут `g_lock`; `g_lock` используется только на путях парковки/пробуждения.
- `runtime/cvnrt_fiber.c`: у `cvn_event` собственный лок; `cvn_event_wait_timeout` снимает ожидающую задачу за O(1) через `wait_prev/wait_next`; `WaitGroup` использует событие и атомарный счётчик без `g_lock` на неблокирующих проверках.
- Проверки: `sh tests/rt/run_posix.sh` (15/15 зелёные); asm-вариант `test_channel` и `test_sync` зелёный; Windows MinGW `test_channel` и `test_sync` собраны и пройдены (`c-channel-ok`, `c-sync-ok`).
- Не сделано: p2-1 (per-worker деки, Chase-Lev, разбиение `g_lock`), гейт фазы 2 не закрыт.
