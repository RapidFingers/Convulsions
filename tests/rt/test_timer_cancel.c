/* C-юнит p3-5: отмена таймера event_wait_timeout.
 *
 * Раннее пробуждение по событию обязано снять узел таймера из кучи loop'а и
 * отпустить ссылку задачи, иначе запись живёт до истечения длинного таймаута.
 * Проверяем по cvn_task_live_count(): после await/release должна остаться
 * только корневая задача (1). Второй сценарий — обычное истечение таймаута.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static int64_t test_now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

typedef struct {
  cvn_event *ev;
  int64_t timeout_ms;
  int *got;
  int *done;
} wait_env;

static void waiter_task(void *p) {
  wait_env *e = (wait_env *)p;
  int64_t r;
  int got = cvn_event_wait_timeout(e->ev, e->timeout_ms) ? 1 : 0;
  if (e->got != NULL)
    *e->got = got;
  if (e->done != NULL)
    *e->done = 1;
  r = got;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static int wait_live_root_only(int budget_ms) {
  int64_t start = test_now_ms();
  while (cvn_task_live_count() != 1 && test_now_ms() - start < budget_ms)
    cvn_sleep_ms(5);
  return cvn_task_live_count() == 1;
}

static cvn_error run_tests(void) {
  cvn_event *e1 = cvn_event_new();
  cvn_event *e2 = cvn_event_new();
  wait_env w1;
  wait_env w2;
  cvn_task *t1;
  cvn_task *t2;
  int got1 = -1;
  int got2 = -1;
  int done1 = 0;
  int done2 = 0;
  int64_t t0;
  int64_t elapsed;

  CHECK(e1 != NULL && e2 != NULL, "event alloc");
  if (e1 == NULL || e2 == NULL) {
    cvn_event_free(e1);
    cvn_event_free(e2);
    return cvn_error_make(CVN_ERR_OOM);
  }

  /* Раннее событие: таймер на 5 секунд не должен держать запись задачи. */
  w1.ev = e1;
  w1.timeout_ms = 5000;
  w1.got = &got1;
  w1.done = &done1;
  t0 = test_now_ms();
  t1 = cvn_task_spawn_ex(waiter_task, &w1, (int64_t)sizeof w1,
                         (int64_t)sizeof(int64_t), 1);
  CHECK(t1 != NULL, "waiter spawn");
  cvn_sleep_ms(30);
  cvn_event_set(e1);
  if (t1 != NULL) {
    (void)cvn_task_await(t1);
    cvn_task_release(t1);
  }
  elapsed = test_now_ms() - t0;
  CHECK(got1 == 1, "event woke waiter early");
  CHECK(done1 == 1, "early waiter finished");
  CHECK(elapsed < 1000, "early waiter did not wait for the 5s timer");
  printf("timer_cancel_live_before_wait=%lld\n",
         (long long)cvn_task_live_count());
  CHECK(wait_live_root_only(500),
        "early event cancels timer and releases task ref");

  /* Обычное истечение короткого таймаута. */
  w2.ev = e2;
  w2.timeout_ms = 2;
  w2.got = &got2;
  w2.done = &done2;
  t2 = cvn_task_spawn_ex(waiter_task, &w2, (int64_t)sizeof w2,
                         (int64_t)sizeof(int64_t), 1);
  CHECK(t2 != NULL, "timeout waiter spawn");
  if (t2 != NULL) {
    (void)cvn_task_await(t2);
    cvn_task_release(t2);
  }
  CHECK(got2 == 0, "timeout waiter timed out");
  CHECK(done2 == 1, "timeout waiter finished");
  CHECK(wait_live_root_only(500),
        "expired timer releases task ref");

  cvn_event_free(e1);
  cvn_event_free(e2);
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(void) {
  cvn_error e;
  cvn_rt_init();
  e = cvn_exec_run(run_tests, 4, 256);
  if (e.code != 0 || failures != 0) {
    fprintf(stderr, "c-timer-cancel-fail code=%d failures=%d\n",
            (int)e.code, failures);
    return 1;
  }
  printf("c-timer-cancel-ok\n");
  return 0;
}
