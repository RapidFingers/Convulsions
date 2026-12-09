/* fixedAllocator. */
#include "cvnrt_alloc_internal.h"

#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------- fixed --- */

typedef struct {
  uint32_t magic;
  char *buf;
  int64_t size;
  int64_t used;
  int owner_pool; /* домен создания: fixed не потокобезопасен */
} fixed_state;

static void *fixed_alloc(void *st, size_t size, size_t align) {
  fixed_state *s = (fixed_state *)st;
  int64_t a = (int64_t)align;
  int64_t off;
  if (s == NULL || s->magic != CVN_FIXED_MAGIC || size == 0 || !is_pow2(a))
    return NULL;
  cvn_alloc_pool_check(s->owner_pool, "fixedAllocator");
  off = align_up(s->used, a);
  if (off < 0 || off + (int64_t)size > s->size)
    return NULL;
  s->used = off + (int64_t)size;
  return s->buf + off;
}

static void *fixed_realloc(void *st, void *oldp, size_t old_size,
                           size_t new_size, size_t align) {
  void *p;
  size_t n;
  if (oldp == NULL)
    return fixed_alloc(st, new_size, align);
  p = fixed_alloc(st, new_size, align);
  if (p == NULL)
    return NULL;
  n = old_size < new_size ? old_size : new_size;
  memcpy(p, oldp, n);
  return p;
}

static void fixed_free(void *st, void *p, size_t size) {
  (void)st; (void)p; (void)size;
}

static void fixed_destroy_state(void *st) {
  fixed_state *s = (fixed_state *)st;
  if (s != NULL && s->magic == CVN_FIXED_MAGIC) {
    s->magic = 0;
    free(s);
  }
}

static const cvn_allocator_vtable fixed_vtable = {
    2u, 0u, "fixedAllocator", fixed_alloc, fixed_realloc, fixed_free,
    fixed_destroy_state, NULL};

cvn_allocator cvn_fixed_allocator(void *buf, int64_t size) {
  fixed_state *s;
  cvn_allocator a;
  if (buf == NULL || size <= 0)
    return cvn_null_allocator();
  s = (fixed_state *)malloc(sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  s->magic = CVN_FIXED_MAGIC;
  s->buf = (char *)buf;
  s->size = size;
  s->used = 0;
  s->owner_pool = cvn_alloc_pool_now();
  a.vtable = &fixed_vtable;
  a.state = s;
  return a;
}

void cvn_fixed_reset(cvn_allocator a) {
  fixed_state *s = (fixed_state *)a.state;
  if (s != NULL && s->magic == CVN_FIXED_MAGIC) {
    cvn_alloc_pool_check(s->owner_pool, "fixedAllocator");
    s->used = 0;
  }
}

void cvn_fixed_destroy(cvn_allocator a) {
  fixed_state *s = (fixed_state *)a.state;
  if (s != NULL && s->magic == CVN_FIXED_MAGIC)
    cvn_alloc_pool_check(s->owner_pool, "fixedAllocator");
  fixed_destroy_state(a.state);
}