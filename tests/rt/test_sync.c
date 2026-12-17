/* C-юнит WaitGroup/Cancel: ожидание парковкой, а не опросом (этап 4).
 *
 * Проверяется: неблокирующие проверки, бесконечное ожидание (счётчик обнуляет
 * другая задача), ожидание с таймаутом (и его фактическая длительность) и
 * несколько ждущих на одном WaitGroup. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_sync.h"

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

static int64_t cpu_ms(void) {
#ifdef _WIN32
  FILETIME c, e, k, u;
  ULARGE_INTEGER kk, uu;
  if (!GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u))
    return -1;
  kk.LowPart = k.dwLowDateTime;
  kk.HighPart = k.dwHighDateTime;
  uu.LowPart = u.dwLowDateTime;
  uu.HighPart = u.dwHighDateTime;
  return (int64_t)((kk.QuadPart + uu.QuadPart) / 10000);
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) != 0)
    return -1;
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

static int64_t now_ms(void) {
#ifdef _WIN32
  static LARGE_INTEGER freq;
  LARGE_INTEGER c;
  if (freq.QuadPart == 0)
    QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&c);
  return (int64_t)(c.QuadPart * 1000 / freq.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

/* Задача, которая обнуляет счётчик не сразу: даёт ожидающему припарковаться. */
typedef struct {
  cvn_waitgroup *wg;
  int64_t delay_ms;
} done_env;

static void done_later(void *p) {
  done_env *e = (done_env *)p;
  int r = 0;
  cvn_sleep_ms(e->delay_ms);
  cvn_waitgroup_done(e->wg);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* Задача, которая ждёт на группе и должна проснуться от done. */
/* env копируется в задачу, поэтому результат пишем по указателю в хранилище
   вызывающего. */
typedef struct {
  cvn_waitgroup *wg;
  int *ok;
} waiter_env;

static void waiter(void *p) {
  waiter_env *e = (waiter_env *)p;
  int r = 0;
  *e->ok = cvn_waitgroup_wait(e->wg, -1) ? 1 : 0;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run_tests(void) {
  cvn_waitgroup *wg;
  cvn_cancel *c;

  /* 1. Неблокирующие проверки (как в исходном юните). */
  wg = cvn_waitgroup_new();
  CHECK(wg != NULL, "waitgroup new");
  if (wg != NULL) {
    CHECK(cvn_waitgroup_count(wg) == 0, "waitgroup empty");
    cvn_waitgroup_add(wg, 1);
    CHECK(cvn_waitgroup_count(wg) == 1, "waitgroup add");
    CHECK(!cvn_waitgroup_wait(wg, 0), "waitgroup wait(0) false");
    cvn_waitgroup_done(wg);
    CHECK(cvn_waitgroup_count(wg) == 0, "waitgroup done");
    CHECK(cvn_waitgroup_wait(wg, 1000), "waitgroup wait(1000) true");
    cvn_waitgroup_free(wg);
  }
  c = cvn_cancel_new();
  CHECK(c != NULL, "cancel new");
  if (c != NULL) {
    CHECK(!cvn_cancel_requested(c), "cancel initial");
    cvn_cancel_request(c);
    CHECK(cvn_cancel_requested(c), "cancel requested");
    cvn_cancel_free(c);
  }

  /* 2. Бесконечное ожидание: парковка, счётчик обнуляет другая задача. */
  {
    cvn_waitgroup *g = cvn_waitgroup_new();
    cvn_task *t;
    int64_t t0;
    int64_t elapsed;
    CHECK(g != NULL, "wg new (block)");
    if (g != NULL) {
      done_env de;
      de.wg = g;
      de.delay_ms = 20;
      cvn_waitgroup_add(g, 1);
      t0 = now_ms();
      t = cvn_task_spawn(done_later, &de, (int64_t)sizeof de,
                         (int64_t)sizeof(int));
      CHECK(cvn_waitgroup_wait(g, -1), "blocking wait returned true");
      elapsed = now_ms() - t0;
      CHECK(elapsed >= 20, "blocking wait took at least the delay");
      CHECK(elapsed < 2000, "blocking wait did not hang");
      if (t != NULL) {
        (void)cvn_task_await(t);
        cvn_task_release(t);
      }
      cvn_waitgroup_free(g);
    }
  }

  /* 3. Ожидание с таймаутом: счётчик не обнуляется, должно вернуться false
        примерно через запрошенное время. */
  {
    cvn_waitgroup *g = cvn_waitgroup_new();
    int64_t t0;
    int64_t elapsed;
    int ok;
    CHECK(g != NULL, "wg new (timeout)");
    if (g != NULL) {
      cvn_waitgroup_add(g, 1);
      t0 = now_ms();
      ok = cvn_waitgroup_wait(g, 100) ? 1 : 0;
      elapsed = now_ms() - t0;
      CHECK(!ok, "timed wait returned false");
      CHECK(elapsed >= 90, "timed wait not shorter than requested");
      CHECK(elapsed < 400, "timed wait within requested plus granularity");
      cvn_waitgroup_free(g);
    }
  }

  /* 3b. Процессорное время за блокирующее ожидание: парковка не жжёт ядро.
        До этапа 4 здесь был опрос с паузой 1 мс и кругами через loop. */
  {
    cvn_waitgroup *g = cvn_waitgroup_new();
    CHECK(g != NULL, "wg new (cpu)");
    if (g != NULL) {
      done_env de;
      cvn_task *t;
      int64_t c0;
      int64_t c1;
      de.wg = g;
      de.delay_ms = 200;
      cvn_waitgroup_add(g, 1);
      t = cvn_task_spawn(done_later, &de, (int64_t)sizeof de,
                         (int64_t)sizeof(int));
      c0 = cpu_ms();
      CHECK(cvn_waitgroup_wait(g, -1), "cpu wait returned true");
      c1 = cpu_ms();
      if (c0 >= 0 && c1 >= 0) {
        /* 200 мс ожидания должны стоить заметно меньше 200 мс CPU. */
        CHECK(c1 - c0 < 60,
              "блокирующее ожидание почти не тратит CPU");
      }
      if (t != NULL) {
        (void)cvn_task_await(t);
        cvn_task_release(t);
      }
      cvn_waitgroup_free(g);
    }
  }

  /* 4. Несколько ждущих на одном WaitGroup дожидаются одного события. */
  {
    cvn_waitgroup *g = cvn_waitgroup_new();
    cvn_task *ts[8];
    waiter_env we[8];
    int results[8];
    int i;
    int all_ok = 1;
    CHECK(g != NULL, "wg new (many)");
    if (g != NULL) {
      for (i = 0; i < 8; i++) {
        memset(&we[i], 0, sizeof we[i]);
        results[i] = 0;
        we[i].wg = g;
        we[i].ok = &results[i];
      }
      cvn_waitgroup_add(g, 8);
      for (i = 0; i < 8; i++)
        ts[i] = cvn_task_spawn(waiter, &we[i], (int64_t)sizeof we[i],
                               (int64_t)sizeof(int));
      /* Дать всем припарковаться, затем обнулить счётчик. */
      cvn_sleep_ms(20);
      for (i = 0; i < 8; i++)
        cvn_waitgroup_done(g);
      for (i = 0; i < 8; i++) {
        if (ts[i] != NULL) {
          (void)cvn_task_await(ts[i]);
          cvn_task_release(ts[i]);
        }
      }
      for (i = 0; i < 8; i++)
        if (results[i] != 1)
          all_ok = 0;
      CHECK(all_ok, "all waiters woke on zero");
      cvn_waitgroup_free(g);
    }
  }

  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  int workers = 4;
  cvn_error e;
  if (argc > 1) {
    workers = atoi(argv[1]);
    if (workers < 1)
      workers = 1;
    if (workers > 16)
      workers = 16;
  }
  cvn_rt_init();
  e = cvn_exec_run_mode(CVN_THREADS_FIBER, run_tests, workers, 64);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0) {
    fprintf(stderr, "c-sync-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-sync-ok\n");
  return 0;
}
