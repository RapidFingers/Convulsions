/* C-юнит WaitGroup/Cancel. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_sync.h"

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
  cvn_waitgroup *wg = cvn_waitgroup_new();
  cvn_cancel *c = cvn_cancel_new();

  cvn_rt_init();

  CHECK(wg != NULL, "waitgroup new");
  CHECK(c != NULL, "cancel new");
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
  if (c != NULL) {
    CHECK(!cvn_cancel_requested(c), "cancel initial");
    cvn_cancel_request(c);
    CHECK(cvn_cancel_requested(c), "cancel requested");
    cvn_cancel_free(c);
  }

  if (failures != 0) {
    fprintf(stderr, "c-sync-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-sync-ok\n");
  return 0;
}
