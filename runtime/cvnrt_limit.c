/* limitAllocator: обёртка над любым аллокатором с бюджетом памяти.
 * При превышении бюджета — фатальная ошибка аллокатора (как allocLimit
 * debug-аллокатора). Счётчики live/peak/total публикуются в byAllocator[]
 * снимка cvn-mem-1. */
#include "cvnrt_alloc_internal.h"
#include "cvnrt_ctl.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CVN_LIMIT_MAGIC 0x4C4D5431u

typedef struct {
  uint32_t magic;
  cvn_allocator backing;
  int64_t limit;
  int64_t live;
  int64_t peak;
  unsigned long long allocs;
  unsigned long long frees;
  unsigned long long total_bytes;
} limit_state;

static limit_state *limit_ok(void *st) {
  limit_state *s = (limit_state *)st;
  if (s == NULL || s->magic != CVN_LIMIT_MAGIC)
    return NULL;
  return s;
}

static void limit_visit(void *st, int mode, FILE *f, int *first,
                        cvn_mem_totals *totals) {
  limit_state *s = limit_ok(st);
  if (s == NULL)
    return;
  if (mode == 0) {
    if (totals != NULL) {
      totals->liveBytes += (unsigned long long)(s->live > 0 ? s->live : 0);
      totals->totalBytes += s->total_bytes;
    }
    return;
  }
  if (f != NULL) {
    fputs(*first ? "\n    " : ",\n    ", f);
    fprintf(f,
            "{ \"label\": \"limit\", \"limitBytes\": %lld, "
            "\"liveBytes\": %lld, \"peakBytes\": %lld, \"totalBytes\": %llu, "
            "\"allocs\": %llu, \"frees\": %llu }",
            (long long)s->limit, (long long)s->live,
            (long long)(s->peak > 0 ? s->peak : 0), s->total_bytes,
            s->allocs, s->frees);
    *first = 0;
  }
}

static void *limit_alloc(void *st, size_t size, size_t align) {
  limit_state *s = limit_ok(st);
  void *p;
  if (s == NULL || s->backing.vtable == NULL ||
      s->backing.vtable->alloc == NULL)
    return NULL;
  if (s->limit > 0 && s->live + (int64_t)size > s->limit)
    cvn_alloc_fatalf("limitAllocator: budget exceeded: live=%lld size=%llu "
                     "limit=%lld", (long long)s->live,
                     (unsigned long long)size, (long long)s->limit);
  p = s->backing.vtable->alloc(s->backing.state, size, align);
  if (p == NULL)
    return NULL;
  s->live += (int64_t)size;
  s->total_bytes += size;
  s->allocs++;
  if (s->live > s->peak)
    s->peak = s->live;
  return p;
}

static void *limit_realloc(void *st, void *oldp, size_t old_size,
                           size_t new_size, size_t align) {
  limit_state *s = limit_ok(st);
  void *p;
  if (s == NULL)
    return NULL;
  if (oldp == NULL)
    return limit_alloc(st, new_size, align);
  if (s->backing.vtable == NULL || s->backing.vtable->realloc == NULL)
    return NULL;
  if (s->limit > 0 && s->live - (int64_t)old_size + (int64_t)new_size > s->limit)
    cvn_alloc_fatalf("limitAllocator: budget exceeded on realloc: live=%lld "
                     "old=%llu new=%llu limit=%lld",
                     (long long)s->live, (unsigned long long)old_size,
                     (unsigned long long)new_size, (long long)s->limit);
  p = s->backing.vtable->realloc(s->backing.state, oldp, old_size, new_size,
                                 align);
  if (p == NULL)
    return NULL;
  s->live -= (int64_t)old_size;
  s->live += (int64_t)new_size;
  s->total_bytes += new_size;
  s->allocs++;
  if (s->live > s->peak)
    s->peak = s->live;
  return p;
}

static void limit_free(void *st, void *p, size_t size) {
  limit_state *s = limit_ok(st);
  if (s == NULL)
    return;
  if (s->backing.vtable != NULL && s->backing.vtable->free != NULL)
    s->backing.vtable->free(s->backing.state, p, size);
  if (p == NULL)
    return;
  s->live -= (int64_t)size;
  if (s->live < 0)
    s->live = 0;
  s->frees++;
}

static void limit_destroy(void *st) {
  limit_state *s = limit_ok(st);
  if (s != NULL) {
    cvn_ctl_unregister_allocator(CVN_CTL_REG_LIMIT, st);
    s->magic = 0;
    free(s);
  }
}

static void limit_tag(void *st, const char *tag, const char *where) {
  limit_state *s = limit_ok(st);
  if (s != NULL && s->backing.vtable != NULL &&
      s->backing.vtable->tag != NULL)
    s->backing.vtable->tag(s->backing.state, tag, where);
}

static const cvn_allocator_vtable limit_vtable = {
    2u, 0u, "limitAllocator", limit_alloc, limit_realloc, limit_free,
    limit_destroy, limit_tag};

cvn_allocator cvn_limit_allocator(cvn_allocator backing, int64_t limit) {
  limit_state *s;
  cvn_allocator a;
  if (backing.vtable == NULL || backing.vtable->alloc == NULL)
    return cvn_null_allocator();
  s = (limit_state *)calloc(1, sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  s->magic = CVN_LIMIT_MAGIC;
  s->backing = backing;
  s->limit = limit > 0 ? limit : 0;
  a.vtable = &limit_vtable;
  a.state = s;
  cvn_ctl_register_allocator(CVN_CTL_REG_LIMIT, s, limit_visit);
  return a;
}
