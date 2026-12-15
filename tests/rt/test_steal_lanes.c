/* C-юнит p4-1: режим «крадущие лейны».
 *
 * С флагом cvn_exec_set_stealing_lanes(1) serial-lane пула (воркер 0) обязан
 * брать общую очередь/красть параллельные задачи, оставаясь исполнителем
 * impure-задач. Без флага поведение tmFiber не меняется (это проверяют
 * test_steal/test_lane).
 */
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#endif
#include "cvnrt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef LANES_BATCH
#define LANES_BATCH 32
#endif
#ifndef LANES_SPIN
#define LANES_SPIN 250000
#endif

static int failures = 0;
static int g_workers = 2;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static void lanes_child(void *p) {
  int **slot = (int **)p;
  volatile long acc = 0;
  int i;
  int64_t r;
  for (i = 0; i < LANES_SPIN; i++)
    acc += i;
  r = (int64_t)cvn_worker_id();
  **slot = (int)r;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void lanes_blocker(void *p) {
  int64_t r = 0;
  (void)p;
  cvn_sleep_ms(60);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run_tests(void) {
  static int slots[LANES_BATCH];
  cvn_task *tasks[LANES_BATCH];
  cvn_task *blocker;
  int i;
  int lane_used = 0;

  memset(slots, 0xFF, sizeof slots);
  /* Занимаем runnext лейна impure-блокиратором: параллельные дети уйдут в
     общую очередь пула, а лейн сможет взяться за них только в режиме
     «крадущие лейны». */
  blocker = cvn_task_spawn_ex(lanes_blocker, NULL, 0,
                              (int64_t)sizeof(int64_t), 0);
  CHECK(blocker != NULL, "blocker spawn");
  for (i = 0; i < LANES_BATCH; i++) {
    int *dst = &slots[i];
    tasks[i] = cvn_task_spawn_ex(lanes_child, &dst, (int64_t)sizeof dst,
                                 (int64_t)sizeof(int64_t), 1);
    CHECK(tasks[i] != NULL, "parallel child spawn");
  }
  for (i = 0; i < LANES_BATCH; i++) {
    if (tasks[i] != NULL) {
      (void)cvn_task_await(tasks[i]);
      cvn_task_release(tasks[i]);
    }
  }
  if (blocker != NULL) {
    (void)cvn_task_await(blocker);
    cvn_task_release(blocker);
  }
  for (i = 0; i < LANES_BATCH; i++) {
    if (slots[i] == 0)
      lane_used = 1;
    CHECK(slots[i] >= 0, "child recorded worker id");
  }
  printf("steal_lanes_lane_used=%d\n", lane_used);
  CHECK(lane_used, "stealing lane executed parallel pool work");
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1) {
    g_workers = atoi(argv[1]);
    if (g_workers < 2)
      g_workers = 2;
    if (g_workers > 16)
      g_workers = 16;
  }
  cvn_exec_set_stealing_lanes(1);
  e = cvn_exec_run_mode(CVN_THREADS_FIBER, run_tests, g_workers, 64);
  if (e.code != 0 || failures != 0)
    return 1;
  printf("c-steal-lanes-ok\n");
  return 0;
}
