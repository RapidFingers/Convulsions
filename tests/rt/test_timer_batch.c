/* C-юнит батчинга таймеров (этап 6, event loop).
 *
 * N фибер паркуются на sleep(1..2) одновременно; loop обязан разобрать
 * истёкшие таймеры одной пачкой и разбудить всех под одним захватом g_lock,
 * а не по одному. Проверяется по cvn-stats в tests/tester.nim:
 *   * loop_cmds >= sleeps    — каждая парковка прошла через очередь команд;
 *   * wake_writes * 4 <= loop_cmds * 3 — коалесинг пробуждений потока loop
 *     (порог 75%: коалесинг по пустой очереди зависит от гонки с drain'ом);
 *   * wake_writes <= loop_rounds + 2 — запись не опережает разбор.
 *
 * Аргументы: [1] число фибер (64), [2] воркеров (4).
 * Вывод: c-timer-batch-ok, timers=
 */
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#endif
#include "cvnrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;
static int g_timers = 64;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

typedef struct {
  int index;
  int *results;
} timer_env;

static void sleeper(void *p) {
  timer_env *e = (timer_env *)p;
  int r = 1;
  cvn_sleep_ms(2);
  e->results[e->index] = 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run_tests(void) {
  int n = g_timers;
  int *results;
  timer_env *envs;
  cvn_task **tasks;
  int i;
  if (n < 1)
    n = 1;
  results = (int *)calloc((size_t)n, sizeof(int));
  envs = (timer_env *)calloc((size_t)n, sizeof(timer_env));
  tasks = (cvn_task **)calloc((size_t)n, sizeof(cvn_task *));
  if (results == NULL || envs == NULL || tasks == NULL) {
    fprintf(stderr, "FAIL: не хватило памяти под %d таймеров\n", n);
    return cvn_error_make(CVN_ERR_OOM);
  }
  for (i = 0; i < n; i++) {
    results[i] = -100;
    envs[i].index = i;
    envs[i].results = results;
  }
  for (i = 0; i < n; i++)
    tasks[i] = cvn_task_spawn(sleeper, &envs[i], (int64_t)sizeof envs[i],
                              (int64_t)sizeof(int));
  for (i = 0; i < n; i++)
    (void)cvn_task_await(tasks[i]);
  for (i = 0; i < n; i++)
    CHECK(results[i] == 1, "все таймеры сработали");
  printf("timers=%d\n", n);
  free(results);
  free(envs);
  free(tasks);
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  int workers = 4;
  cvn_error e;
  if (argc > 1) {
    g_timers = atoi(argv[1]);
    if (g_timers < 1)
      g_timers = 1;
    if (g_timers > 4096)
      g_timers = 4096;
  }
  if (argc > 2) {
    workers = atoi(argv[2]);
    if (workers < 1)
      workers = 1;
  }
  cvn_rt_init();
  e = cvn_exec_run(run_tests, workers, 256);
  if (e.code != 0 || failures != 0) {
    fprintf(stderr, "c-timer-batch-fail code=%d failures=%d\n", (int)e.code,
            failures);
    return 1;
  }
  printf("c-timer-batch-ok\n");
  return 0;
}
