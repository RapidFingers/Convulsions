/* stackAllocator. */
#include "cvnrt_alloc_internal.h"
#include "cvnrt_ctl.h"

#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------- stack --- */

typedef struct {
  uint32_t magic;
  cvn_allocator backing;
  char *buf;
  int64_t cap;
  int64_t off;
  int64_t peak_off;
  unsigned long long allocs;
  unsigned long long total_bytes;
  int owner_pool; /* домен создания: stack не потокобезопасен */
} stack_state;

static void stack_visit(void *st, int mode, FILE *f, int *first,
                        cvn_mem_totals *totals) {
  stack_state *s = (stack_state *)st;
  if (s == NULL || s->magic != CVN_STACK_MAGIC)
    return;
  if (mode == 0) {
    if (totals != NULL) {
      totals->liveBytes += (unsigned long long)(s->off > 0 ? s->off : 0);
      totals->totalBytes += s->total_bytes;
    }
    return;
  }
  if (f != NULL) {
    fputs(*first ? "\n    " : ",\n    ", f);
    fprintf(f,
            "{ \"label\": \"stack\", \"liveBytes\": %lld, \"peakBytes\": %lld, "
            "\"totalBytes\": %llu, \"allocs\": %llu, \"frees\": 0 }",
            (long long)(s->off > 0 ? s->off : 0),
            (long long)(s->peak_off > 0 ? s->peak_off : 0),
            s->total_bytes, s->allocs);
    *first = 0;
  }
}

static void *stack_alloc(void *st, size_t size, size_t align) {
  stack_state *s = (stack_state *)st;
  int64_t a = (int64_t)align;
  int64_t off;
  if (s == NULL || s->magic != CVN_STACK_MAGIC || size == 0 || !is_pow2(a))
    return NULL;
  cvn_alloc_pool_check(s->owner_pool, "stackAllocator");
  off = align_up(s->off, a);
  if (off < 0 || off + (int64_t)size > s->cap)
    return NULL;
  s->off = off + (int64_t)size;
  if (s->off > s->peak_off)
    s->peak_off = s->off;
  s->allocs++;
  s->total_bytes += (unsigned long long)size;
  return s->buf + off;
}

static void *stack_realloc(void *st, void *oldp, size_t old_size,
                           size_t new_size, size_t align) {
  stack_state *s = (stack_state *)st;
  char *p = (char *)oldp;
  if (s == NULL || s->magic != CVN_STACK_MAGIC)
    return NULL;
  if (oldp == NULL)
    return stack_alloc(st, new_size, align);
  if (p + old_size == s->buf + s->off) {
    int64_t base = (int64_t)(p - s->buf);
    int64_t a = (int64_t)align;
    if (base + (int64_t)new_size <= s->cap && align_up(base, a) == base) {
      s->off = base + (int64_t)new_size;
      return oldp;
    }
  }
  return NULL;
}

static void stack_free(void *st, void *p, size_t size) {
  stack_state *s = (stack_state *)st;
  char *cp = (char *)p;
  if (s == NULL || s->magic != CVN_STACK_MAGIC || p == NULL)
    return;
  if (cp + size != s->buf + s->off)
    cvn_alloc_fatal("stack free out of order");
  s->off = (int64_t)(cp - s->buf);
}

static void stack_destroy_state(void *st) {
  stack_state *s = (stack_state *)st;
  if (s != NULL && s->magic == CVN_STACK_MAGIC) {
    cvn_ctl_unregister_allocator(CVN_CTL_REG_STACK, st);
    if (s->buf != NULL && s->backing.vtable != NULL &&
        s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, s->buf, (size_t)s->cap);
    s->magic = 0;
    free(s);
  }
}

static const cvn_allocator_vtable stack_vtable = {
    2u, 0u, "stackAllocator", stack_alloc, stack_realloc, stack_free,
    stack_destroy_state, NULL};

cvn_allocator cvn_stack_allocator(cvn_allocator backing, int64_t size) {
  stack_state *s;
  cvn_allocator a;
  char *buf;
  if (size <= 0 || backing.vtable == NULL || backing.vtable->alloc == NULL)
    return cvn_null_allocator();
  s = (stack_state *)malloc(sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  buf = (char *)backing.vtable->alloc(backing.state, (size_t)size, 16);
  if (buf == NULL) {
    free(s);
    return cvn_null_allocator();
  }
  s->magic = CVN_STACK_MAGIC;
  s->backing = backing;
  s->buf = buf;
  s->cap = size;
  s->off = 0;
  s->peak_off = 0;
  s->allocs = 0;
  s->total_bytes = 0;
  s->owner_pool = cvn_alloc_pool_now();
  a.vtable = &stack_vtable;
  a.state = s;
  cvn_ctl_register_allocator(CVN_CTL_REG_STACK, s, stack_visit);
  return a;
}

int64_t cvn_stack_mark(cvn_allocator a) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC) {
    cvn_alloc_pool_check(s->owner_pool, "stackAllocator");
    return s->off;
  }
  return 0;
}

void cvn_stack_reset(cvn_allocator a, int64_t mark) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC) {
    cvn_alloc_pool_check(s->owner_pool, "stackAllocator");
    if (mark < 0 || mark > s->off)
      cvn_alloc_fatal("stack reset invalid mark");
    s->off = mark;
  }
}

void cvn_stack_destroy(cvn_allocator a) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC)
    cvn_alloc_pool_check(s->owner_pool, "stackAllocator");
  stack_destroy_state(a.state);
}