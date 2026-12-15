/* Диагностика: возвращает ли пул фибер RSS после завершения задач. */
#include "cvnrt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <unistd.h>
#endif

static long rss_kb(void) {
#ifdef _WIN32
  return -1;
#else
  FILE *f = fopen("/proc/self/statm", "r");
  long pages = 0;
  if (f == NULL)
    return -1;
  if (fscanf(f, "%*d %ld", &pages) != 1)
    pages = 0;
  fclose(f);
  return pages * (sysconf(_SC_PAGESIZE) / 1024);
#endif
}

static void deep_task(void *p) {
  volatile unsigned char buf[180 * 1024];
  size_t i;
  int64_t r;
  for (i = 0; i < sizeof buf; i += 4096)
    buf[i] = (unsigned char)(i >> 12);
  cvn_sleep_ms(50);
  r = (int64_t)buf[0];
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run(void) {
  enum { N = 64 };
  cvn_task *ts[N];
  long before = rss_kb();
  long after;
  int i;
  for (i = 0; i < N; i++)
    ts[i] = cvn_task_spawn_ex(deep_task, NULL, 0, (int64_t)sizeof(int64_t), 0);
  for (i = 0; i < N; i++) {
    if (ts[i] != NULL) {
      (void)cvn_task_await(ts[i]);
      cvn_task_release(ts[i]);
    }
  }
  cvn_sleep_ms(100);
  after = rss_kb();
  printf("rss_before_kb=%ld rss_after_kb=%ld delta_kb=%ld\n", before, after,
         after - before);
  return cvn_error_make((after - before) < 4096 ? CVN_OK : CVN_ERR_TASK);
}

int main(void) {
  cvn_error e = cvn_exec_run(run, 12, 256);
  if (e.code != 0) {
    fprintf(stderr, "rss check failed: %d\n", (int)e.code);
    return 1;
  }
  printf("c-stack-rss-ok\n");
  return 0;
}
