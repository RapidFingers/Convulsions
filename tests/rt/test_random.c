/* C-юнит CSPRNG: байты, i64-биты, строка, invalid-аргументы. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_random.h"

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

int main(void) {
  uint8_t a[32];
  uint8_t b[32];
  int i;
  int nonzero = 0;
  cvn_error e;
  cvn_result_i64 r1;
  cvn_result_i64 r2;
  cvn_result_string sr;
  cvn_allocator alloc = cvn_c_allocator();

  cvn_rt_init();

  memset(a, 0, sizeof a);
  memset(b, 0, sizeof b);
  e = cvn_random_bytes(a, (int64_t)sizeof a);
  CHECK(e.code == CVN_OK, "random_bytes(32)");
  for (i = 0; i < (int)sizeof a; i++)
    if (a[i] != 0)
      nonzero++;
  CHECK(nonzero > 0, "random_bytes is not all zero");

  e = cvn_random_bytes(b, (int64_t)sizeof b);
  CHECK(e.code == CVN_OK, "random_bytes second");
  CHECK(memcmp(a, b, sizeof a) != 0, "two random fills differ");

  e = cvn_random_bytes(NULL, 0);
  CHECK(e.code == CVN_OK, "random_bytes(0) with NULL");
  e = cvn_random_bytes(a, -1);
  CHECK(e.code == CVN_ERR_INVALID, "random_bytes(-1) invalid");
  e = cvn_random_bytes(NULL, 1);
  CHECK(e.code == CVN_ERR_INVALID, "random_bytes(NULL,1) invalid");

  r1 = cvn_random_i64();
  r2 = cvn_random_i64();
  CHECK(r1.tag == 0u, "random_i64 first");
  CHECK(r2.tag == 0u, "random_i64 second");
  CHECK(r1.u.ok != r2.u.ok, "two random i64 differ");

  sr = cvn_random_str_from_bytes(alloc, a, 8);
  CHECK(sr.tag == 0u, "random_str_from_bytes");
  if (sr.tag == 0u) {
    CHECK(sr.u.ok.len == 8, "random string length");
    CHECK(memcmp(sr.u.ok.ptr, a, 8) == 0, "random string bytes");
    cvn_str_destroy(&sr.u.ok);
  }

  sr = cvn_random_str_from_bytes(alloc, NULL, 0);
  CHECK(sr.tag == 0u, "random_str_from_bytes empty");
  if (sr.tag == 0u)
    cvn_str_destroy(&sr.u.ok);

  sr = cvn_random_str_from_bytes(alloc, NULL, 1);
  CHECK(sr.tag == 1u, "random_str_from_bytes NULL invalid");

  if (failures != 0) {
    fprintf(stderr, "c-random-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-random-ok\n");
  return 0;
}
