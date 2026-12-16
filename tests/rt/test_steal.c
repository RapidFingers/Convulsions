/* C-юнит этапа 5: кража работы.
 *
 * Сценарий. Воркер 0 (serial lane) занят «блокиратором» (задача в слоте
 * runnext 0), поэтому параллельный родитель уходит в общую очередь и
 * исполняется на другом воркере. Родитель порождает пачку детей сразу:
 * первый попадает в его слот runnext, остальные — в его локальный дек.
 * Пока родитель ждёт, простаивающие воркеры обязаны снять работу с хвоста
 * этого дека (кража), иначе пачка целиком ляжет на один воркер.
 *
 * Проверяется: (1) дети исполнились более чем на одном воркере, (2) каждый
 * ребёнок вернул свой номер воркера, (3) под CVN_STATS=1 видно steals > 0,
 * (4) пачка impure/начатых задач у хвоста дека не мешает вору снять
 * крадущихся детей за ней (сценарий p3-2).
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_internal.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

#ifndef BATCH
#define BATCH 64
#endif

#ifndef PACK_WAITERS
#define PACK_WAITERS 12
#endif

#ifndef PACK_STEAL
#define PACK_STEAL 8
#endif

#ifndef PACK_CHILD_SPIN
#define PACK_CHILD_SPIN 400000
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static uint64_t test_now_ms(void) {
#ifdef _WIN32
  return (uint64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
#endif
}

static void test_busy_spin(void) {
  volatile unsigned long x = 0;
  int j;
  for (j = 0; j < 2000; j++)
    x += (unsigned long)j;
  (void)x;
}

static _Atomic unsigned g_batch_mask;
static _Atomic int g_batch_release;
static int g_batch_target = 1;

static int batch_seen_count(unsigned mask) {
  int n = 0;
  while (mask != 0) {
    n += (int)(mask & 1u);
    mask >>= 1;
  }
  return n;
}

/* Ребёнок: крутит короткий цикл (чтобы работа жила дольше, чем нужно вору
   проснуться и дойти до дека), записывает номер воркера и возвращает его.
   Перед завершением дети ждут, пока пачка разойдётся по g_batch_target
   воркерам (или истечёт таймаут): так проверка не зависит от того, успел ли
   третий воркер проснуться до окончания короткой работы на медленном CI.
   Цикл достаточно длинный, чтобы проверка «пачка разошлась минимум на три
   воркера» была устойчивой: на 20 000 итераций разлёт иногда укладывался
   всего в два воркера, и проверка мигала. */
#ifndef CHILD_SPIN
#define CHILD_SPIN 100000
#endif

static void child_task(void *p) {
  int **slot = (int **)p;
  volatile long acc = 0;
  int i;
  int wid;
  int64_t r;
  uint64_t start;
  wid = cvn_worker_id();
  **slot = wid;
  atomic_fetch_or_explicit(&g_batch_mask, 1u << (unsigned)wid,
                           memory_order_relaxed);
  if (batch_seen_count(atomic_load_explicit(&g_batch_mask,
                                            memory_order_relaxed)) >=
      g_batch_target)
    atomic_store_explicit(&g_batch_release, 1, memory_order_release);
  start = test_now_ms();
  while (!atomic_load_explicit(&g_batch_release, memory_order_acquire) &&
         test_now_ms() - start < 2000) {
    test_busy_spin();
  }
  for (i = 0; i < CHILD_SPIN; i++)
    acc += i;
  r = (int64_t)wid;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

typedef struct {
  int *slots;
  int n;
} parent_env;

/* Родитель: порождает пачку детей одним залпом и ждёт их. */
static void parent_task(void *p) {
  parent_env *e = (parent_env *)p;
  cvn_task *ts[BATCH];
  int i;
  for (i = 0; i < e->n; i++) {
    int *dst = &e->slots[i];
    ts[i] = cvn_task_spawn_ex(child_task, &dst, (int64_t)sizeof dst,
                              (int64_t)sizeof(int64_t), 1);
  }
  for (i = 0; i < e->n; i++) {
    if (ts[i] != NULL) {
      (void)cvn_task_await(ts[i]);
      cvn_task_release(ts[i]);
    }
  }
  {
    int64_t r = 0;
    cvn_task_finish_current(&r, (int64_t)sizeof r);
  }
}

/* Блокиратор: держит слот runnext воркера 0, пока родитель стартует. */
static void blocker_task(void *p) {
  int64_t r = 0;
  (void)p;
  cvn_sleep_ms(60);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static int g_workers = 8;

/* --- Сценарий p3-2: пачка impure/начатых задач у хвоста деки -------------
 *
 * Воркер W держит родителя. Родитель сначала паркует PACK_WAITERS фибер на
 * событии (после первого запуска у них fiber != NULL, поэтому красть их
 * нельзя), затем кладёт PACK_STEAL крадущихся детей в runnext/локальный дек W
 * и одним event_set ставит всех ждущих в хвост этого же дека. Пока родитель
 * занят, соседние воркеры-воры обязаны просмотреть пачку начатых задач и
 * снять крадущихся детей за ней. Старый жёсткий CVN_STEAL_PROBE=8 на пачке
 * из 12 начатых задач отступал и дети исполнялись только на W.
 */
static _Atomic int g_gate_release;
static _Atomic int g_gates_started;
static _Atomic int g_pack_stolen;
static _Atomic int g_pack_waiters_done;
static int g_pack_steal_slots[PACK_STEAL];
static int g_pack_wait_slots[PACK_WAITERS];

static void gate_task(void *p) {
  int64_t r = 0;
  (void)p;
  atomic_fetch_add_explicit(&g_gates_started, 1, memory_order_relaxed);
  while (!atomic_load_explicit(&g_gate_release, memory_order_acquire))
    test_busy_spin();
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

typedef struct {
  int *slot;
  cvn_event *ev;
} pack_waiter_env;

static void pack_waiter_task(void *p) {
  pack_waiter_env *e = (pack_waiter_env *)p;
  int64_t r = 0;
  cvn_event_wait(e->ev);
  if (e->slot != NULL)
    *e->slot = cvn_worker_id();
  atomic_fetch_add_explicit(&g_pack_waiters_done, 1, memory_order_relaxed);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

typedef struct {
  int *slot;
  int owner;
} pack_child_env;

static void pack_child_task(void *p) {
  pack_child_env *e = (pack_child_env *)p;
  volatile long acc = 0;
  int wid = cvn_worker_id();
  int i;
  int64_t r;
  if (e->slot != NULL)
    *e->slot = wid;
  if (wid != e->owner)
    atomic_fetch_add_explicit(&g_pack_stolen, 1, memory_order_relaxed);
  for (i = 0; i < PACK_CHILD_SPIN; i++)
    acc += i;
  r = (int64_t)wid;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

typedef struct {
  cvn_event *ev;
  int n_steal;
  int *steal_slots;
  int *wait_slots;
} pack_parent_env;

static void pack_parent_task(void *p) {
  pack_parent_env *e = (pack_parent_env *)p;
  cvn_task *steal_tasks[PACK_STEAL];
  cvn_task *wait_tasks[PACK_WAITERS];
  int owner = cvn_worker_id();
  int i;
  for (i = 0; i < PACK_WAITERS; i++) {
    pack_waiter_env we;
    we.slot = e->wait_slots != NULL ? &e->wait_slots[i] : NULL;
    we.ev = e->ev;
    wait_tasks[i] = cvn_task_spawn_ex(pack_waiter_task, &we,
                                      (int64_t)sizeof we,
                                      (int64_t)sizeof(int64_t), 1);
  }
  /* Даём W самому запустить и припарковать всех ждущих: воры сейчас заняты
     gate-задачами и в дек W не заходят. */
  cvn_sleep_ms(30);
  for (i = 0; i < e->n_steal; i++) {
    pack_child_env ce;
    ce.slot = e->steal_slots != NULL ? &e->steal_slots[i] : NULL;
    ce.owner = owner;
    steal_tasks[i] = cvn_task_spawn_ex(pack_child_task, &ce,
                                       (int64_t)sizeof ce,
                                       (int64_t)sizeof(int64_t), 1);
  }
  /* Под g_lock события все ждущие встают в хвост дека W за крадущимися. */
  cvn_event_set(e->ev);
  atomic_store_explicit(&g_gate_release, 1, memory_order_release);
  {
    uint64_t start = test_now_ms();
    while (atomic_load_explicit(&g_pack_stolen, memory_order_relaxed) == 0 &&
           test_now_ms() - start < 250) {
      test_busy_spin();
    }
  }
  for (i = 0; i < PACK_WAITERS; i++) {
    if (wait_tasks[i] != NULL) {
      (void)cvn_task_await(wait_tasks[i]);
      cvn_task_release(wait_tasks[i]);
    }
  }
  for (i = 0; i < e->n_steal; i++) {
    if (steal_tasks[i] != NULL) {
      (void)cvn_task_await(steal_tasks[i]);
      cvn_task_release(steal_tasks[i]);
    }
  }
  {
    int64_t r = owner;
    cvn_task_finish_current(&r, (int64_t)sizeof r);
  }
}

static void run_pack_scenario(void) {
  cvn_task *blocker;
  cvn_task *gates[16];
  cvn_task *parent;
  cvn_event *ev;
  pack_parent_env pe;
  int n_gates = g_workers - 2;
  int i;
  int stolen;
  int waiters_done;

  if (n_gates < 1) {
    printf("steal_pack_skipped_workers=%d\n", g_workers);
    return;
  }
  memset(g_pack_steal_slots, 0xFF, sizeof g_pack_steal_slots);
  memset(g_pack_wait_slots, 0xFF, sizeof g_pack_wait_slots);
  atomic_store_explicit(&g_gate_release, 0, memory_order_relaxed);
  atomic_store_explicit(&g_gates_started, 0, memory_order_relaxed);
  atomic_store_explicit(&g_pack_stolen, 0, memory_order_relaxed);
  atomic_store_explicit(&g_pack_waiters_done, 0, memory_order_relaxed);
  ev = cvn_event_new();
  CHECK(ev != NULL, "pack event alloc");

  /* Занимаем runnext лейна, чтобы gate-задачи и родитель ушли в пул. */
  blocker = cvn_task_spawn_ex(blocker_task, NULL, 0,
                              (int64_t)sizeof(int64_t), 0);
  CHECK(blocker != NULL, "pack blocker spawn");
  for (i = 0; i < n_gates; i++) {
    gates[i] = cvn_task_spawn_ex(gate_task, NULL, 0,
                                 (int64_t)sizeof(int64_t), 1);
    CHECK(gates[i] != NULL, "pack gate spawn");
  }
  {
    uint64_t start = test_now_ms();
    while (atomic_load_explicit(&g_gates_started, memory_order_relaxed) <
               n_gates &&
           test_now_ms() - start < 2000) {
      test_busy_spin();
    }
  }
  CHECK(atomic_load_explicit(&g_gates_started, memory_order_relaxed) ==
            n_gates,
        "pack gates started");

  pe.ev = ev;
  pe.n_steal = PACK_STEAL;
  pe.steal_slots = g_pack_steal_slots;
  pe.wait_slots = g_pack_wait_slots;
  parent = cvn_task_spawn_ex(pack_parent_task, &pe, (int64_t)sizeof pe,
                             (int64_t)sizeof(int64_t), 1);
  CHECK(parent != NULL, "pack parent spawn");
  if (parent != NULL) {
    (void)cvn_task_await(parent);
    cvn_task_release(parent);
  }
  for (i = 0; i < n_gates; i++) {
    if (gates[i] != NULL) {
      (void)cvn_task_await(gates[i]);
      cvn_task_release(gates[i]);
    }
  }
  if (blocker != NULL) {
    (void)cvn_task_await(blocker);
    cvn_task_release(blocker);
  }

  stolen = atomic_load_explicit(&g_pack_stolen, memory_order_relaxed);
  waiters_done = atomic_load_explicit(&g_pack_waiters_done,
                                      memory_order_relaxed);
  for (i = 0; i < PACK_STEAL; i++) {
    CHECK(g_pack_steal_slots[i] >= 0, "pack child recorded worker id");
  }
  for (i = 0; i < PACK_WAITERS; i++) {
    CHECK(g_pack_wait_slots[i] >= 0, "pack waiter recorded worker id");
  }
  CHECK(waiters_done == PACK_WAITERS, "pack waiters all resumed");
  printf("steal_pack_stolen=%d\n", stolen);
  CHECK(stolen > 0,
        "thief scanned past impure/started tail pack and stole work");
  cvn_event_free(ev);
}

/* p3-1: возобновлённая фибра на POSIX может переехать на другой воркер.
 * Holder на W держит воркер, пока цель (уже начатая фибра) припаркована на
 * событии; после event_set цель встаёт в хвост дека W за двумя dummy, а
 * свободный вор должен снять её с хвоста. На Windows фибра pinned и обязана
 * возобновиться на W. */
static _Atomic int g_mig_first_worker;
static _Atomic int g_mig_resume_worker;
static _Atomic int g_mig_target_done;
static cvn_event *g_mig_event;

static void mig_target_task(void *p) {
  int64_t r = 0;
  (void)p;
  atomic_store_explicit(&g_mig_first_worker, cvn_worker_id(),
                        memory_order_relaxed);
  cvn_event_wait(g_mig_event);
  atomic_store_explicit(&g_mig_resume_worker, cvn_worker_id(),
                        memory_order_relaxed);
  atomic_store_explicit(&g_mig_target_done, 1, memory_order_release);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void mig_dummy_task(void *p) {
  int64_t r = 0;
  (void)p;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void mig_holder_task(void *p) {
  cvn_task *target;
  cvn_task *d1;
  cvn_task *d2;
  int64_t r = 0;
  uint64_t start;
  (void)p;
  target = cvn_task_spawn_ex(mig_target_task, NULL, 0,
                             (int64_t)sizeof(int64_t), 1);
  cvn_sleep_ms(25);
  d1 = cvn_task_spawn_ex(mig_dummy_task, NULL, 0,
                         (int64_t)sizeof(int64_t), 1);
  d2 = cvn_task_spawn_ex(mig_dummy_task, NULL, 0,
                         (int64_t)sizeof(int64_t), 1);
  cvn_event_set(g_mig_event);
  start = test_now_ms();
  while (!atomic_load_explicit(&g_mig_target_done, memory_order_acquire) &&
         test_now_ms() - start < 300) {
    test_busy_spin();
  }
  if (target != NULL) {
    (void)cvn_task_await(target);
    cvn_task_release(target);
  }
  if (d1 != NULL) {
    (void)cvn_task_await(d1);
    cvn_task_release(d1);
  }
  if (d2 != NULL) {
    (void)cvn_task_await(d2);
    cvn_task_release(d2);
  }
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void run_migrate_scenario(void) {
  cvn_task *blocker;
  cvn_task *holder;
  int first;
  int resume;

  if (g_workers < 3) {
    printf("steal_migrate_skipped_workers=%d\n", g_workers);
    return;
  }
  atomic_store_explicit(&g_mig_first_worker, -1, memory_order_relaxed);
  atomic_store_explicit(&g_mig_resume_worker, -1, memory_order_relaxed);
  atomic_store_explicit(&g_mig_target_done, 0, memory_order_relaxed);
  g_mig_event = cvn_event_new();
  CHECK(g_mig_event != NULL, "migrate event alloc");

  blocker = cvn_task_spawn_ex(blocker_task, NULL, 0,
                              (int64_t)sizeof(int64_t), 0);
  CHECK(blocker != NULL, "migrate blocker spawn");
  holder = cvn_task_spawn_ex(mig_holder_task, NULL, 0,
                             (int64_t)sizeof(int64_t), 1);
  CHECK(holder != NULL, "migrate holder spawn");
  if (holder != NULL) {
    (void)cvn_task_await(holder);
    cvn_task_release(holder);
  }
  if (blocker != NULL) {
    (void)cvn_task_await(blocker);
    cvn_task_release(blocker);
  }
  first = atomic_load_explicit(&g_mig_first_worker, memory_order_relaxed);
  resume = atomic_load_explicit(&g_mig_resume_worker, memory_order_acquire);
  printf("steal_migrate_first=%d resume=%d\n", first, resume);
  CHECK(first >= 0, "migrated target recorded first worker");
  CHECK(resume >= 0, "migrated target resumed");
#ifdef _WIN32
  CHECK(resume == first, "Windows pinned resumed fiber stays on home worker");
#else
  CHECK(resume != first, "POSIX resumed fiber migrated to another worker");
  CHECK(resume != 0, "POSIX resumed fiber left serial lane");
#endif
  cvn_event_free(g_mig_event);
  g_mig_event = NULL;
}

static cvn_error run_tests(void) {
  static int slots[BATCH];
  parent_env pe;
  cvn_task *blocker;
  cvn_task *parent;
  int i;
  int distinct = 0;
  int seen[17];

  memset(seen, 0, sizeof seen);
  memset(slots, 0, sizeof slots);
  g_batch_target = (g_workers >= 4) ? 3 : (g_workers > 2 ? 2 : 1);
  atomic_store_explicit(&g_batch_mask, 0, memory_order_relaxed);
  atomic_store_explicit(&g_batch_release, 0, memory_order_relaxed);

  /* Сначала блокиратор: он занимает runnext воркера 0, поэтому следующий spawn
     уйдёт в общую очередь и родитель исполнится не на лейне. */
  blocker = cvn_task_spawn_ex(blocker_task, NULL, 0, (int64_t)sizeof(int64_t), 0);
  CHECK(blocker != NULL, "blocker spawn");

  pe.slots = slots;
  pe.n = BATCH;
  parent = cvn_task_spawn_ex(parent_task, &pe, (int64_t)sizeof pe,
                             (int64_t)sizeof(int64_t), 1);
  CHECK(parent != NULL, "parent spawn");
  if (parent != NULL) {
    (void)cvn_task_await(parent);
    cvn_task_release(parent);
  }
  if (blocker != NULL) {
    (void)cvn_task_await(blocker);
    cvn_task_release(blocker);
  }

  for (i = 0; i < BATCH; i++) {
    if (slots[i] < 0 || slots[i] >= (int)(sizeof seen / sizeof seen[0])) {
      CHECK(0, "child recorded a sane worker id");
      continue;
    }
    if (!seen[slots[i]]) {
      seen[slots[i]] = 1;
      distinct++;
    }
  }
  printf("steal_workers_used=%d\n", distinct);
  /* Воркер 0 — serial lane: он не берёт параллельную работу и не крадёт её,
     поэтому при одном параллельном воркере (g_workers == 2) вся пачка честно
     ложится на него одного. Разлёт проверяем там, где есть кому подхватить:
     при трёх и более параллельных воркерах пачка обязана уйти минимум на три
     (замер на 8 воркерах даёт 7). */
  if (g_workers >= 4)
    CHECK(distinct >= 3, "batch was spread over at least three workers");
  else if (g_workers > 2)
    CHECK(distinct >= 2, "batch was spread over more than one worker");

  run_pack_scenario();
  run_migrate_scenario();

  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1) {
    g_workers = atoi(argv[1]);
    if (g_workers < 1)
      g_workers = 1;
    if (g_workers > 16)
      g_workers = 16;
  }
  e = cvn_exec_run_mode(CVN_THREADS_FIBER, run_tests, g_workers, 64);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0)
    return 1;
  printf("c-steal-ok\n");
  return 0;
}
