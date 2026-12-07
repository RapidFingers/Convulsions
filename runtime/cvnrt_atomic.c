/* Атомарные примитивы (C11 atomics). */
#include "cvnrt_atomic.h"

#include <stdatomic.h>
#include <string.h>

struct cvn_atomic_int {
  cvn_allocator alloc;
  _Atomic int64_t v;
};

struct cvn_atomic_bool {
  cvn_allocator alloc;
  _Atomic bool v;
};

cvn_result_ptr cvn_atomic_int_new(cvn_allocator a, int64_t v) {
  cvn_result_ptr r =
      cvn_alloc_aligned(a, (int64_t)sizeof(cvn_atomic_int), 16);
  cvn_atomic_int *p;
  if (r.tag != 0u)
    return r;
  p = (cvn_atomic_int *)r.u.ok;
  p->alloc = a;
  atomic_init(&p->v, v);
  return r;
}

void cvn_atomic_int_free(cvn_atomic_int *p) {
  if (p == NULL)
    return;
  cvn_free_bytes(p->alloc, p, (int64_t)sizeof *p);
}

int64_t cvn_atomic_int_load(const cvn_atomic_int *p) {
  return p == NULL ? 0 : atomic_load(&p->v);
}

void cvn_atomic_int_store(cvn_atomic_int *p, int64_t v) {
  if (p != NULL)
    atomic_store(&p->v, v);
}

int64_t cvn_atomic_int_add(cvn_atomic_int *p, int64_t d) {
  return p == NULL ? 0 : atomic_fetch_add(&p->v, d);
}

int64_t cvn_atomic_int_sub(cvn_atomic_int *p, int64_t d) {
  return p == NULL ? 0 : atomic_fetch_sub(&p->v, d);
}

int64_t cvn_atomic_int_swap(cvn_atomic_int *p, int64_t v) {
  return p == NULL ? 0 : atomic_exchange(&p->v, v);
}

bool cvn_atomic_int_cas(cvn_atomic_int *p, int64_t cmp, int64_t newv) {
  int64_t expected;
  if (p == NULL)
    return false;
  expected = cmp;
  return atomic_compare_exchange_strong(&p->v, &expected, newv);
}

cvn_result_ptr cvn_atomic_bool_new(cvn_allocator a, bool v) {
  cvn_result_ptr r =
      cvn_alloc_aligned(a, (int64_t)sizeof(cvn_atomic_bool), 16);
  cvn_atomic_bool *p;
  if (r.tag != 0u)
    return r;
  p = (cvn_atomic_bool *)r.u.ok;
  p->alloc = a;
  atomic_init(&p->v, v);
  return r;
}

void cvn_atomic_bool_free(cvn_atomic_bool *p) {
  if (p == NULL)
    return;
  cvn_free_bytes(p->alloc, p, (int64_t)sizeof *p);
}

bool cvn_atomic_bool_load(const cvn_atomic_bool *p) {
  return p == NULL ? false : atomic_load(&p->v);
}

void cvn_atomic_bool_store(cvn_atomic_bool *p, bool v) {
  if (p != NULL)
    atomic_store(&p->v, v);
}

bool cvn_atomic_bool_swap(cvn_atomic_bool *p, bool v) {
  return p == NULL ? false : atomic_exchange(&p->v, v);
}

bool cvn_atomic_bool_cas(cvn_atomic_bool *p, bool cmp, bool newv) {
  bool expected;
  if (p == NULL)
    return false;
  expected = cmp;
  return atomic_compare_exchange_strong(&p->v, &expected, newv);
}
