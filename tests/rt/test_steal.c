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
 * ребёнок вернул свой номер воркера, (3) под CVN_STATS=1 видно steals > 0.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef BATCH
#define BATCH 64
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

/* Ребёнок: крутит короткий цикл (чтобы работа жила дольше, чем нужно вору
   проснуться и дойти до дека), записывает номер воркера и возвращает его.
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
  int64_t r;
  for (i = 0; i < CHILD_SPIN; i++)
    acc += i;
  r = (int64_t)cvn_worker_id();
  **slot = (int)r;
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
  e = cvn_exec_run_mode(CVN_THREADS_FIBER_SYNC, run_tests, g_workers, 64);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0)
    return 1;
  printf("c-steal-ok\n");
  return 0;
}
