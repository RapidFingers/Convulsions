/* C-юнит seq-helper: alloc/realloc/free. */
#include "cvnrt.h"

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
  cvn_result_ptr a;
  cvn_result_ptr b;
  int *p;
  int i;
  cvn_rt_init();
  a = cvn_seq_alloc(cvn_c_allocator(), 3 * (int64_t)sizeof(int),
                    (int64_t)_Alignof(int));
  CHECK(a.tag == 0u && a.u.ok != NULL, "alloc");
  p = (int *)a.u.ok;
  for (i = 0; i < 3; i++)
    CHECK(p[i] == 0, "zeroed");
  p[0] = 10;
  p[1] = 20;
  p[2] = 30;
  b = cvn_seq_realloc(cvn_c_allocator(), p, 3 * (int64_t)sizeof(int),
                      5 * (int64_t)sizeof(int), (int64_t)_Alignof(int));
  CHECK(b.tag == 0u && b.u.ok != NULL, "realloc");
  p = (int *)b.u.ok;
  CHECK(p[0] == 10 && p[1] == 20 && p[2] == 30, "realloc preserves");
  cvn_seq_free(cvn_c_allocator(), p, 5 * (int64_t)sizeof(int));
  a = cvn_seq_alloc(cvn_c_allocator(), 0, (int64_t)_Alignof(int));
  CHECK(a.tag == 0u && a.u.ok == NULL, "zero bytes");
  a = cvn_seq_alloc(cvn_c_allocator(), -1, (int64_t)_Alignof(int));
  CHECK(a.tag == 1u && a.u.err.code == CVN_ERR_INVALID, "negative bytes");
  CHECK(cvn_null_ptr() == NULL, "null pointer");
  if (failures != 0) {
    fprintf(stderr, "c-seq-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-seq-ok\n");
  return 0;
}
