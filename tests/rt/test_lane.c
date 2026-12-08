/* C-юнит serial lane: impure задачи исполняются на воркере 0,
   lock-free — параллельно на остальных воркерах. */
#include "cvnrt.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

typedef struct {
  int iters;
  long *counter;
  int *bad_worker;
  int *ran;
} serial_env;

static void serial_task(void *p) {
  serial_env *e = (serial_env *)p;
  int i;
  int r = 0;
  if (cvn_worker_id() != 0)
    *e->bad_worker = 1;
  for (i = 0; i < e->iters; i++)
    (*e->counter)++;
  *e->ran = *e->ran + 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

typedef struct {
  _Atomic int *started;
  int *both;
  int *worker;
} lf_env;

static void lf_task(void *p) {
  lf_env *e = (lf_env *)p;
  int spin = 0;
  int r;
  *e->worker = cvn_worker_id();
  atomic_fetch_add(e->started, 1);
  while (atomic_load(e->started) < 2 && spin < 20000000)
    spin++;
  *e->both = atomic_load(e->started) >= 2 ? 1 : 0;
  r = *e->both;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static int g_workers = 4;

static cvn_error run_tests(void) {
  serial_env se[4];
  cvn_task *ts[4];
  long counter = 0;
  int bad_worker = 0;
  int ran = 0;
  int i;
  cvn_error err;

  memset(&err, 0, sizeof err);
  CHECK(cvn_worker_id() == 0, "root on worker 0");

  for (i = 0; i < 4; i++) {
    memset(&se[i], 0, sizeof se[i]);
    se[i].iters = 50000;
    se[i].counter = &counter;
    se[i].bad_worker = &bad_worker;
    se[i].ran = &ran;
    ts[i] = cvn_task_spawn_ex(serial_task, &se[i], (int64_t)sizeof se[i],
                              (int64_t)sizeof(int), 0);
    CHECK(ts[i] != NULL, "serial spawn");
  }
  for (i = 0; i < 4; i++) {
    if (ts[i] != NULL) {
      (void)cvn_task_await(ts[i]);
      cvn_task_release(ts[i]); /* хендл линеен */
    }
  }
  CHECK(counter == 4 * 50000, "serial counter exact");
  CHECK(bad_worker == 0, "serial task on worker 0");
  CHECK(ran == 4, "serial tasks ran");

  {
    _Atomic int started;
    int both[2] = {0, 0};
    int workers[2] = {-1, -1};
    lf_env lf[2];
    cvn_task *lt[2];
    memset(lf, 0, sizeof lf);
    atomic_init(&started, 0);
    for (i = 0; i < 2; i++) {
      lf[i].started = &started;
      lf[i].both = &both[i];
      lf[i].worker = &workers[i];
      lt[i] = cvn_task_spawn_ex(lf_task, &lf[i], (int64_t)sizeof lf[i],
                                (int64_t)sizeof(int), 1);
      CHECK(lt[i] != NULL, "lock-free spawn");
    }
    {
      int off_lane = 0;
      for (i = 0; i < 2; i++) {
        int *r = NULL;
        int v = 0;
        if (lt[i] != NULL) {
          r = (int *)cvn_task_await(lt[i]);
          if (r != NULL)
            v = *r;
          cvn_task_release(lt[i]); /* результат скопирован, хендл больше не нужен */
        }
        CHECK(r != NULL, "lock-free task result");
        if (g_workers > 1) {
          CHECK(r != NULL && v == 1, "lock-free tasks overlapped");
          if (workers[i] != 0)
            off_lane = 1;
        } else {
          CHECK(workers[i] == 0, "single worker runs lock-free on lane");
        }
      }
      /* С этапа 5 воркер может взять собственного параллельного ребёнка в слот
         runnext, поэтому «никогда на воркере 0» больше не гарантия. Гарантия
         другая: параллельная работа исполняется и вне serial lane. */
      if (g_workers > 1)
        CHECK(off_lane, "at least one lock-free task ran off the serial lane");
    }
  }
  return err;
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1)
    g_workers = atoi(argv[1]);
  e = cvn_exec_run_mode(CVN_THREADS_FIBER_SYNC, run_tests, g_workers, 256);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0)
    return 1;
  printf("c-lane-ok\n");
  return 0;
}
