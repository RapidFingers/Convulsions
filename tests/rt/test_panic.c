/* C-юнит recover: panic/assert -> error.Panic + сообщение. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_panic.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static cvn_error boom(void *ctx) {
  cvn_string s;
  (void)ctx;
  s.ptr = (char *)"boom";
  s.len = 4;
  s.cap = 5;
  memset(&s.alloc, 0, sizeof s.alloc);
  cvn_panic(s);
  {
    cvn_error e = cvn_error_make(0);
    return e;
  }
}

static cvn_error trip(void *ctx) {
  (void)ctx;
  cvn_rt_assert_fail("unit.c", "nope");
  {
    cvn_error e = cvn_error_make(0);
    return e;
  }
}

static cvn_error quiet(void *ctx) {
  (void)ctx;
  return cvn_error_make(0);
}

int main(void) {
  cvn_error e;
  cvn_rt_init();

  e = cvn_recover_call(boom, NULL);
  CHECK(e.code == CVN_ERR_PANIC, "panic caught");
  CHECK(strcmp(cvn_last_panic(), "boom") == 0, "panic message");

  e = cvn_recover_call(trip, NULL);
  CHECK(e.code == CVN_ERR_PANIC, "assert caught");
  CHECK(strstr(cvn_last_panic(), "assertion failed") != NULL,
        "assert message");

  e = cvn_recover_call(quiet, NULL);
  CHECK(e.code == 0, "success passes through");

  if (failures != 0) {
    fprintf(stderr, "c-panic-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-panic-ok\n");
  return 0;
}
