/* C-юнит часов: snapshot wall clock и monotonic-миллисекунды. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_time.h"

#include <stdio.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

int main(void) {
  int64_t sec;
  int64_t nsec;
  int64_t prev;
  int i;

  cvn_rt_init();

  cvn_time_snapshot();
  sec = cvn_time_snapshot_sec();
  nsec = cvn_time_snapshot_nsec();
  CHECK(sec > 1000000000, "wall clock after 2001");
  CHECK(nsec >= 0, "nanos >= 0");
  CHECK(nsec < 1000000000, "nanos < 1e9");

  prev = cvn_time_monotonic_ms();
  CHECK(prev > 0, "monotonic > 0");
  for (i = 0; i < 5; i++) {
    int64_t now = cvn_time_monotonic_ms();
    CHECK(now >= prev, "monotonic non-decreasing");
    prev = now;
  }

  if (failures != 0) {
    fprintf(stderr, "c-time-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-time-ok\n");
  return 0;
}
