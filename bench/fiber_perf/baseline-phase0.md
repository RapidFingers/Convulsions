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

## Продолжение 2026-12-15: Фаза 2 (p2-1, частично)

- `cvn_worker` получил `atomic_flag deck_lock`; `enqueue_local_locked`, `pop_runnext_locked`, `pop_local_locked` и `steal_locked` работают с локальной декой под ним.
- Добавлены `try_enqueue_ready_fast` (постановка в `runnext`/свою деку без `g_lock` для быстрого случая) и быстрый `pop` в `worker_loop` до захвата `g_lock`; `g_stop` переведён на `_Atomic int`, `home` задачи назначается в `run_task` под `g_lock`.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; asm-подмножество `test_park`, `test_idle`, `test_fiber`, `test_steal`, `test_channel` зелёное; Windows MinGW `test_fiber`, `test_steal`, `test_park` собраны и пройдены.
- `fiber_spawn`: k=1 w=1/12 — 1 µs/оп; k=8 w=12 — 3 µs/оп (как до p2-1).
- `fiber_park` asm: 900–950 нс/оп (как после p2-3).
- Не сделано: lock-free Chase-Lev, перенос await/пробуждения и общей очереди пула с `g_lock`; полный гейт фазы 2 не закрыт.

## Продолжение 2026-12-15: Фаза 2 (p2-1, per-pool лок)

- `cvn_pool` получил `atomic_flag lock` и `_Atomic int sleeping`; `enqueue_pool_locked`/`pop_pool_locked` работают с очередью пула под собственным локом.
- Добавлены `try_enqueue_pool_fast` (постановка в общую очередь пула без `g_lock`, если не требуется адресный воркер) и быстрый `pop_pool_locked` в `worker_loop`; `worker_loop` перепроверяет очередь после установки `sleeping = 1`, чтобы не потерять пробуждение.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; asm-подмножество `test_park`, `test_idle`, `test_fiber`, `test_steal`, `test_channel` зелёное; Windows MinGW `test_fiber`, `test_steal`, `test_park` собраны и пройдены.
- `fiber_spawn`: k=1 w=1/12 — 0.8 µs/оп; k=8 w=12 — 3 µs/оп (гейт по k=8 не закрыт).
- Не сделано: lock-free Chase-Lev, перенос await/пробуждения и состояния задач с `g_lock`; пункт p2-1 остаётся частичным.

## Продолжение 2026-12-15: Фаза 2 (p2-1, per-task lock и stackless-путь)

- В `cvn_task` добавлен `atomic_flag lock`; `cvn_task_finish_current` пишет result/DONE и снимает список ждущих под ним, `cvn_task_await` проверяет DONE и регистрирует ждущего под ним; `g_lock` берётся в finish только при наличии ждущих, а в await — на время парковки текущей задачи.
- `run_task` получил отдельную ветку для `stackless`-задач: без `g_lock` и без фибрового хвоста, после `task_trampoline_body` сразу `task_release_ref`.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; asm-подмножество `test_park`, `test_idle`, `test_fiber`, `test_steal`, `test_channel`, `test_sync` зелёное; Windows MinGW `test_fiber`, `test_steal`, `test_park`, `test_channel` собраны и пройдены.
- Замеры: `fiber_spawn` k=1 w=1/12 — 1 µs/оп, k=8 w=12 — 3 µs/оп; `fiber_park` ucontext 3.55 µs/оп, asm 0.95 µs/оп.
- Не сделано: lock-free Chase-Lev, полный перенос протокола парковки/пробуждения с `g_lock`; пункт p2-1 остаётся частичным.

## Продолжение 2026-12-15: Фаза 2 (p2-1, per-worker sem/event)

- Ожидание воркеров переведено с condvar на `g_lock` на собственное событие/семафор: POSIX — `sem_t`, Windows — `HANDLE wake_event` (`CreateEventW`/`SetEvent`); функции `worker_wait_init`/`worker_wait_idle`/`worker_wakeup`/`worker_wait_destroy`.
- `cvn_worker.sleeping` и `cvn_pool.sleeping` стали атомарными; `worker_loop` выставляет сон, перепроверяет очереди без удержания `g_lock`, ждёт на своём sem/event и будится без `g_lock`.
- `wake_one_locked` больше не требует `g_lock`: выбор спящего воркера через атомарные `sleeping`/`wake_cursor`, пробуждение через `sem_post`/`SetEvent`; быстрые пути постановки задач будят воркеров без захвата `g_lock`.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; asm-подмножество `test_park`, `test_idle`, `test_fiber`, `test_steal`, `test_channel`, `test_sync` зелёное; Windows MinGW `test_fiber`, `test_steal`, `test_park`, `test_channel` собраны и пройдены.
- Замеры: `fiber_spawn` k=1 w=1/12 — 0.8–1 µs/оп, k=8 w=12 — 2 µs/оп (было 3); `fiber_park` ucontext 3.55–3.6 µs/оп, asm 0.9–0.95 µs/оп.
- Не сделано: lock-free Chase-Lev и снятие оставшихся `g_lock` с протокола парковки фибер (await/таймеры/события/IO); p2-1 остаётся частичным.

## Продолжение 2026-12-15: Фаза 3 (p3-2)

- `runtime/cvnrt_fiber.c`: удалён жёсткий лимит `CVN_STEAL_PROBE=8`; `steal_locked` просматривает локальный дек жертвы от хвоста до первой крадущейся задачи (или до головы), поэтому пачка impure/начатых задач у хвоста больше не блокирует кражу.
- `tests/rt/test_steal.c`: добавлен сценарий p3-2 — на воркере W паркуются 12 начатых фибер на событии, затем в дек W кладутся 8 крадущихся детей (1 в runnext и 7 в деке), после чего `cvn_event_set` ставит всех ждущих в хвост дека; соседние воркеры обязаны просмотреть пачку начатых задач и снять крадущихся детей.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; `test_steal 4` печатает `steal_workers_used=3`, `steal_pack_stolen=6`. Windows MinGW `test_steal.exe 4` — те же результаты, `c-steal-ok`.
- p3-2 отмечен выполненным в `fiber-perf-plan.html`; p2-1 остаётся частичным (Chase-Lev и протокол парковки фибер).

## Продолжение 2026-12-15: Фаза 3 (p3-3)

- `runtime/cvnrt_fiber.c`: в `worker_loop` перед сном добавлена короткая спин-фаза `CVN_SLEEP_SPIN=64` — опрос `runnext`/локального дека без `g_lock` и без установки `sleeping`, затем один `pop_locked` (общая очередь/кража) и сон на per-worker sem/event. Длинный спин и частая проверка пула давали регресс k=8, поэтому цикл ограничен своей декой.
- Проверки: `sh tests/rt/run_posix.sh` — 15/15 зелёные; `test_idle 4` печатает `idle_cpu_ms=0`; `test_steal 4` — `steal_pack_stolen=6`. Windows MinGW `test_idle 4` — `idle_cpu_ms=0`, `c-idle-ok`; `test_steal 4` — `c-steal-ok`.
- Замеры после p3-3: `fiber_spawn` k=8 w=12 — 2 µs/оп (47 мс на 20 000, без регресса); k=1 w=1/12 — 16/15 мс на 20 000 (≈1.25–1.33 млн оп/с); `fiber_park` w=1/12 — 0.8/1.55 µs/оп.
- p3-3 отмечен выполненным в `fiber-perf-plan.html`.

## Продолжение 2026-12-15: Фаза 3 (p3-5)

- `runtime/cvnrt_fiber.c`: добавлен `now_us()`; таймеры и `cvn_sleep_ms`/`cvn_event_wait_timeout` используют микросекундные дедлайны, проверка истечения — по `now_us()`. Системное ожидание epoll/IOCP принимает миллисекунды и округляет срок вверх (≤1 мс запаздывания).
- У `cvn_task` появилось поколение `timer_seq`; `event_wait_timeout` при раннем пробуждении по событию шлёт `CVN_LOOP_TIMER_CANCEL`; `timer_cancel` удаляет узел из кучи и отпускает ссылку задачи, не задевая новый таймер той же задачи по `seq`.
- В обоих loop-потоках (Windows/POSIX) при отсутствии таймеров ожидание стало `INFINITE`/`-1`; прежний периодический 1000 мс таймаут убран.
- Добавлен `tests/rt/test_timer_cancel.c` (в `run_posix.sh`): раннее событие на 5 с и обычный таймаут 2 мс; проверяется возврат к `cvn_task_live_count() == 1` после `await`/`release`, то есть отсутствие мёртвого узла-держателя ссылки.
- Проверки: `sh tests/rt/run_posix.sh` — 16/16 зелёные (`test_idle 4` — `idle_cpu_ms=0`, `test_timer_batch 64 4` — `c-timer-batch-ok`, `test_timer_cancel` — `c-timer-cancel-ok`); Windows MinGW `test_timer_cancel`, `test_timer_batch 64 4`, `test_idle 4` пройдены.
- p3-5 отмечен выполненным в `fiber-perf-plan.html` с оговоркой про округление системного ожидания до мс.

## Продолжение 2026-12-15: Фаза 3 (p3-4)

- POSIX epoll-путь: `cvn_fdentry.task` заменён на список `waiters` (связь через `cvn_task.fd_next`); `fd_arm` добавляет второго/последующих ждущих того же fd, не возвращая `-2` и не будя второго фиктивным `CVN_IO_ERR`; при расширении маски событий делает `EPOLL_CTL_MOD`, а `fd_dispatch` и `fd_notify_close` будят всех ждущих.
- `tests/rt/test_fdwait.c`: на POSIX сценарий `test_double_wait` заменён на `test_multi_wait` (две фиберы ждут один fd, отправка байта будит обе); Windows AFD-путь сохраняет прежнюю проверку конфликта и проходит отдельно.
- Проверки: `sh tests/rt/run_posix.sh` — 16/16 зелёные; `test_fdwait 256 4` — `c-fdwait-ok`; strace-гейт `test_fdwait 8 4` — `epoll_ctl: 18 на 17 взведений` (в пределах wake-fd). Windows MinGW `test_fdwait 16 4` — `afd=1`, `c-fdwait-ok`.
- Шардирование epoll-loop и io_uring не реализованы — p3-4 закрыт выбранным минимумом (мульти-ждущие на POSIX); p3-4 отмечен в `fiber-perf-plan.html`.

## Продолжение 2026-12-15: Фаза 3 (p3-1)

- `runtime/cvnrt_fiber.c`: добавлен `task_can_migrate` (POSIX — 1, Windows — 0). `task_stealable_locked` разрешает красть возобновлённую фибру (`t->fiber != NULL`) на POSIX; `enqueue_ready_locked` и `try_enqueue_ready_fast` на POSIX больше не требуют `fiber == NULL` и могут оставлять возобновлённую фибру в деке разбудившего воркера. На Windows `SwitchToFiber` по-прежнему pinned: миграция запрещена.
- `tests/rt/test_steal.c`: добавлен сценарий `run_migrate_scenario` — holder на W держит воркер, target-фибра паркуется на событии и после `event_set` встаёт в хвост дека W за dummy-задачами; свободный вор должен снять её с хвоста. POSIX: `steal_migrate_first=3 resume=1` (переезд на другой воркер), Windows: `first=3 resume=3` (pinned на домашнем).
- Проверки: `sh tests/rt/run_posix.sh` — 16/16 зелёные; Windows MinGW `test_steal 4` — `steal_pack_stolen=5`, `steal_migrate_first=3 resume=3`, `c-steal-ok`.
- p3-1 отмечен выполненным в `fiber-perf-plan.html`.

## Продолжение 2026-12-15: Фаза 3 (p3-6)

- `runtime/cvnrt_fiber.c`: добавлен Windows fallback-поток `winfd_thread_proc` и реестр ждущих `cvn_winfd_wait` (`winfd_add`, `winfd_cancel_fd`, `winfd_take`); поток блокируется в `WSAPoll` на всех зарегистрированных fd + loopback-UDP wake-сокете и будит задачи по готовности/закрытию. `cvn_task_wait_fd` в fallback-ветке теперь паркует фибру через `task_park_begin` и `switch_to_sched`, а не выполняет `WSAPoll(0)+cvn_sleep_ms(1)`.
- `runtime/cvnrt_fiber.c` `cvn_task_notify_fd_close`: на Windows добавлен `winfd_cancel_fd` рядом с `cvn_afd_cancel_fd`; `runtime/cvnrt_afd.c` получил тестовый переключатель `CVN_NO_AFD=1`, отключающий AFD.
- `tests/rt/test_fdwait.c`: проверка пробуждения по close теперь выполняется и на Windows fallback; проверка «один ждущий» остаётся только у AFD.
- Проверки: Windows MinGW `test_fdwait 16 4` — при обычном запуске `afd=1`, `close_us=106`, `c-fdwait-ok`; с `CVN_NO_AFD=1` — `afd=0`, `close_us=125`, `c-fdwait-ok`. POSIX `sh tests/rt/run_posix.sh` — 16/16 зелёные.
- p3-6 отмечен выполненным в `fiber-perf-plan.html`.

## Продолжение 2026-12-15: Фаза 4 (p4-1)

- Добавлен CLI-флаг `--fiber-stealing-lanes`: поле `fiberStealingLanes` в `src/cvnc/options.nim`, разбор и помощь в `src/cvn.nim`, генерация `cvn_exec_set_stealing_lanes(1)` в `src/cvnc/cgen.nim`; объявление и установщик в `runtime/cvнrt.h` / `runtime/cvnrt_fiber.c`.
- В рантайме добавлен `g_stealing_lanes`/`lane_is_pinned`: при выключенном флаге (по умолчанию) serial-lane по-прежнему не берёт общую очередь и не крадёт; при включённом — participates в pool pop/steal и пробуждениях, но impure-задачи остаются привязаны к лейну через `run_task`/`task_stealable_locked`. Убрана неиспользуемая в release `now_ms` (watchdog переведён на `now_us()/1000`), чтобы сборка с `-Werror` проходила.
- Добавлен `tests/rt/test_steal_lanes.c` (включён в `run_posix.sh`): с флагом лейн исполняет параллельные задачи из общей очереди пула (`steal_lanes_lane_used=1`).
- Проверки: `sh tests/rt/run_posix.sh` — 17/17 зелёные; Windows MinGW `test_steal_lanes 2` — `c-steal-lanes-ok`; компилятор `nim c -d:release` собран, `bin/cvn build ... --fiber-workers=2 --fiber-stealing-lanes` собрал `fiber_spawn`, запуск `ok=1`.
- p4-1 отмечен в `fiber-perf-plan.html`; p4-2 (несколько лейнов через конфигурацию доменов) и p4-3 (echo 512 conn на impure-обработчике) остаются открытыми.

## Продолжение 2026-12-15: Фаза 4 (p4-2)

- Проверена существующая конфигурация доменов: `{.pool.}/{.poolsize.}` и `cvn_exec_run_pools` создают отдельный `lane` каждому пулу; impure-задача получает `home` лейна своего домена, `run_task` проверяет инвариант домена. Обход анализа для `no_lock` не добавлялся.
- Добавлен `tests/rt/test_multi_lanes.c` (включён в `run_posix.sh`): таблица `main/db/net`, 4 воркера; impure-задачи db и net обязаны перекрыться на разных лейнах, а main остаётся на своём лейне.
- Проверки: `sh tests/rt/run_posix.sh` — 18/18 зелёные; `test_multi_lanes 4` печатает `multi_lanes_main=0 db=2 net=3 overlap=1`, `c-multi-lanes-ok`; Windows MinGW `test_multi_lanes 4` — те же результаты, `c-multi-lanes-ok`.
- p4-2 отмечен выполненным в `fiber-perf-plan.html`; p4-3 остаётся открытым.

## Продолжение 2026-12-15: Фаза 4 (p4-3, закрытие фазы)

- Собран текущий Linux-компилятор `bin/cvn_p43` (Nim 2.2, release) и снят echo 512 conn с реальным impure-обработчиком (по 3 повтора):
  - workers=1: qps медиана **24 035.593**, p50 медиана 19 113 µs; файлы `bench/echo_server/results_posix_p43_w1.*`;
  - workers=12: qps медиана **21 355.887**, p50 22 203 µs; файлы `results_posix_p43_w12.*`;
  - workers=12 + `--fiber-stealing-lanes`: qps медиана **20 367.224**, p50 21 635 µs; файлы `results_posix_p43_steal_w12.*`.
- Сравнение с фазой 0 (`results_posix_fp0_w1`: qps 25 888.365, p50 18 764 µs): выигрыша нет, p50 не опустился ниже 18.9 мс, 12-воркерный impure-обработчик не ускорился. Дефолт `tmFiber` не менялся; `--fiber-stealing-lanes` оставлен опциональным.
- `fiber_spawn` k=1: w=1 — 16 мс, w=12 — 15 мс на 20 000 задач (без деградации). Windows-гейты `test_steal_lanes`, `test_multi_lanes`, `test_fdwait`, `test_steal`, `test_idle` зелёные.
- `bench/echo_server/run_bench.sh` получил поддержку `EXTRA_FLAGS` для запуска опционального режима; p4-3 отмечен в `fiber-perf-plan.html` как закрытый с отрицательным результатом и сохранением дефолта.

## Продолжение 2026-12-15: Фаза 2 (p2-1, горячий путь await/run_task)

- `wake_parked_locked` теперь берёт `task->lock` задачи-цели (вместо опоры на глобальный `g_lock`); `cvn_task_finish_current` больше не берёт `g_lock` для обхода waiters, `cvn_task_await` и `cvn_task_yield` работают под локом задачи/цели, fiber-ветки `run_task` (старт и хвост) переведены на `task_enter`/`task_leave` с `enqueue_ready_locked` после отпускания лока.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные в ucontext и с `CVN_FIBER_CONTEXT=asm`; Windows MinGW targeted `test_fiber`, `test_park 8`, `test_channel`, `test_sync`, `test_steal 4`, `test_steal_lanes 2`, `test_idle 4` — зелёные.
- Замеры: `fiber_spawn` k=8 w=12 — **1 µs/оп** (32 мс на 20 000, было 2 µs/оп), k=1 w=1/12 — 0/16 мс на 20 000.
- p2-1 остаётся частичным: `g_lock` ещё используется таймерами/событиями/IO и loop-путями, lock-free Chase-Lev не реализован; чекбокс p2-1 не отмечен.

## Продолжение 2026-12-15: Фаза 2 (p2-1, events/sleep без g_lock)

- `runtime/cvnrt_fiber.c`: `cvn_event_set` больше не берёт `g_lock` (список ждущих под собственным локом события, пробуждение через `task->lock`); `cvn_event_wait` и `cvn_event_wait_timeout` паркуются под локом события без `g_lock`; `cvn_sleep_ms` переводит задачу в сон под `task->lock` без `g_lock`.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_channel`, `test_sync`, `test_timer_batch 64 4`, `test_timer_cancel`, `test_steal 4`, `test_idle 4` — зелёные.
- Оставшиеся точки `g_lock`/p2-1: `wake_flush`, `wait_fd`/`io_wait`/`cvn_rt_park_locked`, loop-очереди и lock-free Chase-Lev; p2-1 остаётся частичным.

## Продолжение 2026-12-15: Фаза 2 (p2-1, IO и wake_flush без g_lock)

- `runtime/cvnrt_fiber.c`: `wake_parked_locked` разделён на `_held`-вариант под уже взятым `task->lock` и обёртку; `wake_flush`, `wake_task_io`, `winfd_wake_task`, `cvn_task_wait_fd` (AFD, fallback, POSIX) и `cvn_io_wait` переведены на `task->lock` и не берут `g_lock`.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_net`, `test_fdwait 16 4` (`afd=1` и `CVN_NO_AFD=1`/`afd=0`), `test_timer_batch 64 4`, `test_timer_cancel`, `test_channel`, `test_sync`, `test_idle 4`, `test_steal 4` — зелёные.
- p2-1 остаётся частичным: на `g_lock` ещё остаются `cvn_rt_park_locked` (каналы/WaitGroup), fallback-спавн/служебные пути; lock-free Chase-Lev не реализован.

## Продолжение 2026-12-15: Фаза 2 (p2-1, каналы без g_lock)

- `runtime/cvnrt_channel.c`: блокирующие `send`/`recv` и `close` больше не вызывают `cvn_rt_lock`/`cvn_rt_unlock`; состояние канала, списки ждущих и парковка защищены собственным `chan_enter/chan_leave`, пробуждение идёт через `wake_parked_locked` под `task->lock`. Обновлены комментарии в `cvnrt_channel.c` и `cvnrt_internal.h` (API `cvn_rt_park_locked` остался, но каналом/WaitGroup не используется).
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW `test_channel` — 5/5 прогонов `c-channel-ok`; `test_sync` проходит (наблюдался единичный флейк `elapsed>=20` на Windows из-за 15.6-мс гранулярности `GetTickCount64`, не связанный с каналом).
- p2-1 остаётся частичным: lock-free Chase-Lev и fallback-спавн/служебные пути не сделаны; чекбокс не отмечен.

## Продолжение 2026-12-15: Фаза 2 (p2-1, spawn/steal без g_lock)

- `runtime/cvnrt_fiber.c`: `task_spawn_impl` fallback вызывает `enqueue_ready_locked` без `g_lock`; `worker_loop` в обоих путях берёт `pop_locked`/кражу без `g_lock`; стартовая постановка root в `enqueue_local_locked` также без `g_lock`.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_fiber`, `test_park 8`, `test_steal 4`, `test_steal_lanes 2`, `test_multi_lanes 4`, `test_pool 6`, `test_idle 4`, `test_channel` — зелёные, включая `steal_migrate_first=3 resume=3` (Windows pinned) и `multi_lanes_main=0 db=2 net=3 overlap=1`.
- p2-1 остаётся частичным: Windows `async_op`-список/сервисные пути ещё используют `g_lock`; lock-free Chase-Lev не реализован; чекбокс не отмечен.

## Продолжение 2026-12-15: Фаза 2 (p2-1, async_op SRWLOCK и последний pop)

- Windows `g_async_ops` защищён собственным `SRWLOCK g_async_lock`: `cvn_async_op_begin`, `cvn_async_op_end`, `async_cancel_all` больше не берут `g_lock`.
- В spin-фазе `worker_loop` убран последний `lock_enter/pop_locked/lock_leave` — `pop_locked` вызывается без `g_lock`, как и быстрый путь.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_fiber`, `test_park 8`, `test_steal 4`, `test_channel`, `test_net` — зелёные.
- p2-1 остаётся частичным: hot-path `g_lock` снят, но `cvn_rt_lock/unlock` API и служебные пути ещё используют его; lock-free Chase-Lev не реализован, чекбокс не отмечен.

## Продолжение 2026-12-15: Фаза 2 (p2-1, g_lock удалён из fiber-рантайма)

- `runtime/cvnrt_fiber.c`: удалены `g_lock`, `g_lock_ready`, `lock_init/lock_enter/lock_leave`, `cvn_rt_lock/cvn_rt_unlock` и их вызовы в `cvn_exec_run_pools`/shutdown; из `runtime/cvnrt_internal.h` убраны объявления `cvn_rt_lock/unlock`. В `cvnrt_fiber.c` глобального `g_lock` больше нет; остаются собственные локы воркеров/пулов/задач/событий/каналов и `SRWLOCK g_async_lock`.
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_fiber`, `test_park 8`, `test_steal 4`, `test_channel`, `test_net`, `test_fdwait 16 4` — зелёные.
- p2-1 остаётся частичным только из-за lock-free Chase-Lev для локального дека; чекбокс не отмечен.

## Продолжение 2026-12-15: Фаза 2 (p2-1, Chase-Lev ring)

- `runtime/cvnrt_fiber.c`: добавлен per-worker bounded Chase-Lev ring (`ring_top`, `ring_bottom`, `ring_buf`, ёмкость 1024) для неначатых stealable-задач (`no_lock && fiber == NULL`); `ring_push` (владелец, хвост), `ring_pop` (владелец, хвост), `ring_steal` (вор, голова через CAS `ring_top`); переполнение уходит в локальный список под `deck_lock`. Ring встроен в `enqueue_local_locked`, `try_enqueue_ready_fast`, `enqueue_ready_locked`, `pop_local_locked`, `steal_locked`, `workers_start`/shutdown; пробуждение учитывает непустой ring (`worker_has_ring_work`).
- Проверки: POSIX `sh tests/rt/run_posix.sh` — 18/18 зелёные; Windows MinGW targeted `test_fiber`, `test_park 8`, `test_steal 4`, `test_steal_lanes 2`, `test_multi_lanes 4`, `test_pool 6`, `test_idle 4`, `test_channel` — зелёные (`steal_migrate_first=3 resume=3` на Windows pinned, `steal_migrate_first` != `resume` на POSIX).
- Замеры `fiber_spawn` 20 000 задач: k=1 w=1/12 — 16/16 мс; k=8 w=1/12 — 16/47 мс. Гейт фазы 2 по k=8 (`≤1.3×`) не закрыт; p2-1 отмечен как реализованный, гейт производительности остаётся отдельно открытым.
