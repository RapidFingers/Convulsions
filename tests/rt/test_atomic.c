/* C-юнит атомиков: семантика операций и конкурентные инкременты. */
#include "cvnrt_atomic.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

#define NTHREADS 4
#define NITERS 100000

static cvn_atomic_int *g_counter;

#ifdef _WIN32
static DWORD WINAPI adder(LPVOID p) {
  int i;
  (void)p;
  for (i = 0; i < NITERS; i++)
    cvn_atomic_int_add(g_counter, 1);
  return 0;
}
#else
static void *adder(void *p) {
  int i;
  (void)p;
  for (i = 0; i < NITERS; i++)
    cvn_atomic_int_add(g_counter, 1);
  return NULL;
}
#endif

int main(void) {
  cvn_allocator a = cvn_c_allocator();
  cvn_result_ptr r = cvn_atomic_int_new(a, 5);
  cvn_atomic_int *p;
  cvn_result_ptr rb;
  cvn_atomic_bool *b;
  int i;

  CHECK(r.tag == 0, "atomic int new");
  if (r.tag != 0)
    return 1;
  p = (cvn_atomic_int *)r.u.ok;
  CHECK(cvn_atomic_int_load(p) == 5, "initial load");
  cvn_atomic_int_store(p, 10);
  CHECK(cvn_atomic_int_load(p) == 10, "store/load");
  CHECK(cvn_atomic_int_add(p, 5) == 10, "add returns previous");
  CHECK(cvn_atomic_int_load(p) == 15, "add value");
  CHECK(cvn_atomic_int_sub(p, 3) == 15, "sub returns previous");
  CHECK(cvn_atomic_int_load(p) == 12, "sub value");
  CHECK(cvn_atomic_int_swap(p, 7) == 12, "swap returns previous");
  CHECK(cvn_atomic_int_load(p) == 7, "swap value");
  CHECK(cvn_atomic_int_cas(p, 7, 9), "cas hit");
  CHECK(cvn_atomic_int_load(p) == 9, "cas value");
  CHECK(!cvn_atomic_int_cas(p, 7, 1), "cas miss");
  CHECK(cvn_atomic_int_load(p) == 9, "cas miss keeps value");

  g_counter = p;
  cvn_atomic_int_store(p, 0);
#ifdef _WIN32
  {
    HANDLE th[NTHREADS];
    for (i = 0; i < NTHREADS; i++) {
      th[i] = CreateThread(NULL, 0, adder, NULL, 0, NULL);
      CHECK(th[i] != NULL, "thread create");
    }
    for (i = 0; i < NTHREADS; i++) {
      if (th[i] != NULL) {
        WaitForSingleObject(th[i], INFINITE);
        CloseHandle(th[i]);
      }
    }
  }
#else
  {
    pthread_t th[NTHREADS];
    for (i = 0; i < NTHREADS; i++)
      CHECK(pthread_create(&th[i], NULL, adder, NULL) == 0, "thread create");
    for (i = 0; i < NTHREADS; i++)
      pthread_join(th[i], NULL);
  }
#endif
  CHECK(cvn_atomic_int_load(p) == NTHREADS * NITERS,
        "concurrent adds exact");
  cvn_atomic_int_free(p);

  rb = cvn_atomic_bool_new(a, false);
  CHECK(rb.tag == 0, "atomic bool new");
  if (rb.tag == 0) {
    b = (cvn_atomic_bool *)rb.u.ok;
    CHECK(!cvn_atomic_bool_load(b), "bool initial");
    cvn_atomic_bool_store(b, true);
    CHECK(cvn_atomic_bool_load(b), "bool store/load");
    CHECK(cvn_atomic_bool_swap(b, false), "bool swap returns previous");
    CHECK(!cvn_atomic_bool_load(b), "bool swap value");
    CHECK(cvn_atomic_bool_cas(b, false, true), "bool cas hit");
    CHECK(cvn_atomic_bool_load(b), "bool cas value");
    CHECK(!cvn_atomic_bool_cas(b, false, true), "bool cas miss");
    cvn_atomic_bool_free(b);
  }

  if (failures != 0)
    return 1;
  printf("c-atomic-ok\n");
  return 0;
}
