/* C-юнит сигналов и graceful shutdown: флаги, отложенная доставка, ожидание. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_signal.h"
#include "cvnrt_signal_internal.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

typedef struct {
  atomic_int started;
  atomic_int done;
} wait_state;

typedef struct {
  wait_state *state; /* env копируется в задачу — храним указатель */
} awaiter_env;

static void awaiter_task(void *p) {
  wait_state *st = ((awaiter_env *)p)->state;
  int32_t ok = 1;
  atomic_fetch_add(&st->started, 1);
  cvn_signal_await();
  atomic_fetch_add(&st->done, 1);
  cvn_task_finish_current(&ok, (int64_t)sizeof ok);
}

/* Пробуждение loop'а и poll-hook: доставка должна произойти без ОС-сигнала. */
static void test_deferred_delivery(void) {
  int64_t t0;
  int64_t runs_before = cvn_signal_test_hook_runs();
  cvn_signal_test_deliver(CVN_SIGNAL_INT);
  cvn_sleep_ms(20); /* loop успевает проснуться и вызвать poll-hook */
  CHECK(cvn_signal_test_hook_runs() > runs_before,
        "deferred: loop ran poll hook");
  t0 = now_ms();
  while (!cvn_signal_requested() && now_ms() - t0 < 2000)
    cvn_sleep_ms(1);
  CHECK(cvn_signal_requested(), "deferred: flag set after delivery");
  CHECK(cvn_signal_number() == CVN_SIGNAL_INT, "deferred: signal number");
  CHECK(cvn_signal_count() == 1, "deferred: first delivery counted");

  cvn_signal_test_deliver(CVN_SIGNAL_TERM);
  t0 = now_ms();
  while (cvn_signal_count() < 2 && now_ms() - t0 < 2000)
    cvn_sleep_ms(1);
  CHECK(cvn_signal_count() == 2, "deferred: second delivery counted");
  CHECK(cvn_signal_number() == CVN_SIGNAL_INT,
        "deferred: number of the first signal is kept");
}

/* Две фиберы ждут завершения; программный запрос будит обе. */
static void test_multiple_waiters(void) {
  wait_state st;
  awaiter_env env;
  cvn_task *t1;
  cvn_task *t2;
  int64_t t0;

  memset(&st, 0, sizeof st);
  atomic_init(&st.started, 0);
  atomic_init(&st.done, 0);
  env.state = &st;

  t1 = cvn_task_spawn(awaiter_task, &env, (int64_t)sizeof env, 4);
  t2 = cvn_task_spawn(awaiter_task, &env, (int64_t)sizeof env, 4);
  CHECK(t1 != NULL && t2 != NULL, "waiters: spawn");

  t0 = now_ms();
  while (atomic_load(&st.started) < 2 && now_ms() - t0 < 2000)
    cvn_sleep_ms(1);
  CHECK(atomic_load(&st.started) == 2, "waiters: both started");
  cvn_sleep_ms(20); /* дать им припарковаться */

  cvn_signal_request();
  t0 = now_ms();
  while (atomic_load(&st.done) < 2 && now_ms() - t0 < 2000)
    cvn_sleep_ms(1);
  CHECK(atomic_load(&st.done) == 2, "waiters: both woken");
  CHECK(cvn_task_await(t1) != NULL, "waiters: first task finished");
  CHECK(cvn_task_await(t2) != NULL, "waiters: second task finished");
  CHECK(cvn_signal_count() == 1, "waiters: request counted once");
}

static cvn_error run_tests(void) {
  int64_t t0;

  /* 1. Установка идемпотентна, начальное состояние чистое. */
  CHECK(cvn_signal_install().code == CVN_OK, "install");
  CHECK(cvn_signal_install().code == CVN_OK, "install twice");
  CHECK(!cvn_signal_requested(), "not requested initially");
  CHECK(cvn_signal_number() == 0, "no signal number initially");
  CHECK(cvn_signal_count() == 0, "no signals initially");

  /* 2. Программный запрос. */
  cvn_signal_request();
  CHECK(cvn_signal_requested(), "request sets flag");
  CHECK(cvn_signal_number() == 0, "request has no signal number");
  CHECK(cvn_signal_count() == 1, "request counted once");

  /* 3. await после запроса не паркует. */
  t0 = now_ms();
  cvn_signal_await();
  CHECK(now_ms() - t0 < 100, "await after request returns immediately");

  /* 4. Отложенный путь (как у настоящего обработчика). */
  cvn_signal_test_reset();
  CHECK(!cvn_signal_requested(), "reset clears flag");
  test_deferred_delivery();

  /* 5. Несколько ожидающих. */
  cvn_signal_test_reset();
  test_multiple_waiters();

  /* 6. Восстановление обработчиков и повторная установка. */
  cvn_signal_restore();
  CHECK(cvn_signal_install().code == CVN_OK, "reinstall after restore");
  cvn_signal_restore();
  return cvn_error_make(CVN_OK);
}

int main(void) {
  cvn_error e;
  cvn_rt_init();
  e = cvn_exec_run(run_tests, 2, 256);
  if (e.code != CVN_OK) {
    fprintf(stderr, "c-signal-fail exec: code=%d\n", (int)e.code);
    return 1;
  }
  if (failures != 0) {
    fprintf(stderr, "c-signal-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-signal-ok\n");
  return 0;
}
