/* Аллокаторы Convulsions: vtable-значения, byte-API, debug-обёртка. */
#include "cvnrt.h"

#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <windows.h>
#else
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>
#endif

#ifdef _WIN32
static volatile LONG g_dbg_lock = 0;
static void dbg_lock(void) {
  while (InterlockedCompareExchange(&g_dbg_lock, 1, 0) != 0)
    Sleep(0);
}
static void dbg_unlock(void) { InterlockedExchange(&g_dbg_lock, 0); }
#else
static pthread_mutex_t g_dbg_lock = PTHREAD_MUTEX_INITIALIZER;
static void dbg_lock(void) { pthread_mutex_lock(&g_dbg_lock); }
static void dbg_unlock(void) { pthread_mutex_unlock(&g_dbg_lock); }
#endif

#define CVN_PAGE_SIZE 65536

#define CVN_FIXED_MAGIC 0x46584D31u
#define CVN_ARENA_MAGIC 0x41524D31u
#define CVN_STACK_MAGIC 0x53544B31u
#define CVN_DEBUG_MAGIC 0x44424731u

#define CVN_DBG_MAGIC 0x44564731u
#define CVN_DBG_DEAD 0x44564700u
#define CVN_DBG_HDR 64
#define CVN_DBG_TAIL 16
#define CVN_DBG_TAIL_FILL 0xFDu

static void alloc_fatal(const char *msg) {
  fprintf(stderr, "allocator error: %s\n", msg);
  fflush(stderr);
  _Exit(3);
}

static void alloc_fatalf(const char *fmt, ...) {
  char buf[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  alloc_fatal(buf);
}

static int is_pow2(int64_t x) { return x > 0 && (x & (x - 1)) == 0; }

static int64_t align_up(int64_t v, int64_t a) {
  if (a <= 1)
    return v;
  return (v + a - 1) & ~(a - 1);
}

/* --------------------------------------------------------------- null --- */

static void *null_alloc(void *s, size_t n, size_t a) {
  (void)s; (void)n; (void)a;
  return NULL;
}
static void *null_realloc(void *s, void *p, size_t o, size_t n, size_t a) {
  (void)s; (void)p; (void)o; (void)n; (void)a;
  return NULL;
}
static void null_free(void *s, void *p, size_t n) {
  (void)s; (void)p; (void)n;
}

static const cvn_allocator_vtable null_vtable = {
    1u, 0u, "nullAllocator", null_alloc, null_realloc, null_free};

cvn_allocator cvn_null_allocator(void) {
  cvn_allocator a;
  a.vtable = &null_vtable;
  a.state = NULL;
  return a;
}

/* ----------------------------------------------------------------- c --- */

static void *c_alloc(void *state, size_t size, size_t align) {
  (void)state;
  (void)align;
  return malloc(size);
}

static void *c_realloc(void *state, void *oldp, size_t old_size,
                       size_t new_size, size_t align) {
  (void)state;
  (void)old_size;
  (void)align;
  return realloc(oldp, new_size);
}

static void c_free(void *state, void *p, size_t size) {
  (void)state;
  (void)size;
  free(p);
}

static const cvn_allocator_vtable c_vtable = {
    1u, 4u, "cAllocator", c_alloc, c_realloc, c_free};

static cvn_allocator c_allocator_raw(void) {
  cvn_allocator a;
  a.vtable = &c_vtable;
  a.state = NULL;
  return a;
}

#ifdef CVN_DEBUG_ALLOC
static cvn_allocator debug_global_allocator(void);
#endif

cvn_allocator cvn_c_allocator(void) {
#ifdef CVN_DEBUG_ALLOC
  return debug_global_allocator();
#else
  return c_allocator_raw();
#endif
}

/* -------------------------------------------------------------- page --- */

static void *page_alloc(void *state, size_t size, size_t align) {
  size_t rounded;
  (void)state;
  (void)align;
  if (size == 0 || size > (size_t)INT64_MAX - CVN_PAGE_SIZE)
    return NULL;
  rounded = (size + CVN_PAGE_SIZE - 1) & ~((size_t)CVN_PAGE_SIZE - 1);
#ifdef _WIN32
  return VirtualAlloc(NULL, rounded, MEM_COMMIT | MEM_RESERVE,
                      PAGE_READWRITE);
#else
  {
    void *p = mmap(NULL, rounded, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return p == MAP_FAILED ? NULL : p;
  }
#endif
}

static void page_free(void *state, void *p, size_t size) {
  size_t rounded;
  (void)state;
  if (p == NULL)
    return;
  rounded = (size + CVN_PAGE_SIZE - 1) & ~((size_t)CVN_PAGE_SIZE - 1);
#ifdef _WIN32
  (void)rounded;
  VirtualFree(p, 0, MEM_RELEASE);
#else
  munmap(p, rounded);
#endif
}

static void *page_realloc(void *state, void *oldp, size_t old_size,
                          size_t new_size, size_t align) {
  void *p = page_alloc(state, new_size, align);
  if (p == NULL)
    return NULL;
  if (oldp != NULL) {
    size_t n = old_size < new_size ? old_size : new_size;
    memcpy(p, oldp, n);
    page_free(state, oldp, old_size);
  }
  return p;
}

static const cvn_allocator_vtable page_vtable = {
    1u, 4u, "pageAllocator", page_alloc, page_realloc, page_free};

cvn_allocator cvn_page_allocator(void) {
  cvn_allocator a;
  a.vtable = &page_vtable;
  a.state = NULL;
  return a;
}

/* ------------------------------------------------------------- fixed --- */

typedef struct {
  uint32_t magic;
  char *buf;
  int64_t size;
  int64_t used;
} fixed_state;

static void *fixed_alloc(void *st, size_t size, size_t align) {
  fixed_state *s = (fixed_state *)st;
  int64_t a = (int64_t)align;
  int64_t off;
  if (s == NULL || s->magic != CVN_FIXED_MAGIC || size == 0 || !is_pow2(a))
    return NULL;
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

static const cvn_allocator_vtable fixed_vtable = {
    1u, 0u, "fixedAllocator", fixed_alloc, fixed_realloc, fixed_free};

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
  a.vtable = &fixed_vtable;
  a.state = s;
  return a;
}

void cvn_fixed_reset(cvn_allocator a) {
  fixed_state *s = (fixed_state *)a.state;
  if (s != NULL && s->magic == CVN_FIXED_MAGIC)
    s->used = 0;
}

void cvn_fixed_destroy(cvn_allocator a) {
  fixed_state *s = (fixed_state *)a.state;
  if (s != NULL && s->magic == CVN_FIXED_MAGIC) {
    s->magic = 0;
    free(s);
  }
}

/* ------------------------------------------------------------- arena --- */

typedef struct arena_chunk {
  struct arena_chunk *next;
  char *data;
  int64_t cap;
  int64_t used;
} arena_chunk;

typedef struct {
  uint32_t magic;
  cvn_allocator backing;
  int64_t chunk_size;
  arena_chunk *head;
} arena_state;

static void arena_free_chunks(arena_state *s) {
  arena_chunk *c = s->head;
  while (c != NULL) {
    arena_chunk *next = c->next;
    if (c->data != NULL && s->backing.vtable != NULL &&
        s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, c->data, (size_t)c->cap);
    free(c);
    c = next;
  }
  s->head = NULL;
}

static void *arena_alloc(void *st, size_t size, size_t align) {
  arena_state *s = (arena_state *)st;
  int64_t a = (int64_t)align;
  int64_t need = (int64_t)size;
  int64_t off;
  if (s == NULL || s->magic != CVN_ARENA_MAGIC || need <= 0 || !is_pow2(a))
    return NULL;
  if (s->head == NULL || align_up(s->head->used, a) + need > s->head->cap) {
    int64_t cap = s->chunk_size > need + a ? s->chunk_size : need + a;
    arena_chunk *c = (arena_chunk *)malloc(sizeof *c);
    if (c == NULL)
      return NULL;
    c->data = NULL;
    c->cap = cap;
    c->used = 0;
    if (s->backing.vtable == NULL || s->backing.vtable->alloc == NULL) {
      free(c);
      return NULL;
    }
    c->data = (char *)s->backing.vtable->alloc(s->backing.state,
                                               (size_t)cap, 16);
    if (c->data == NULL) {
      free(c);
      return NULL;
    }
    c->next = s->head;
    s->head = c;
  }
  off = align_up(s->head->used, a);
  if (off + need > s->head->cap)
    return NULL;
  s->head->used = off + need;
  return s->head->data + off;
}

static void *arena_realloc(void *st, void *oldp, size_t old_size,
                           size_t new_size, size_t align) {
  void *p;
  size_t n;
  if (oldp == NULL)
    return arena_alloc(st, new_size, align);
  p = arena_alloc(st, new_size, align);
  if (p == NULL)
    return NULL;
  n = old_size < new_size ? old_size : new_size;
  memcpy(p, oldp, n);
  return p;
}

static void arena_free(void *st, void *p, size_t size) {
  (void)st; (void)p; (void)size;
}

static const cvn_allocator_vtable arena_vtable = {
    1u, 0u, "arenaAllocator", arena_alloc, arena_realloc, arena_free};

cvn_allocator cvn_arena_allocator(cvn_allocator backing, int64_t chunk) {
  arena_state *s;
  cvn_allocator a;
  if (chunk <= 0)
    return cvn_null_allocator();
  s = (arena_state *)malloc(sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  s->magic = CVN_ARENA_MAGIC;
  s->backing = backing;
  s->chunk_size = chunk;
  s->head = NULL;
  a.vtable = &arena_vtable;
  a.state = s;
  return a;
}

void cvn_arena_reset(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  if (s != NULL && s->magic == CVN_ARENA_MAGIC)
    arena_free_chunks(s);
}

void cvn_arena_destroy(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  if (s != NULL && s->magic == CVN_ARENA_MAGIC) {
    arena_free_chunks(s);
    s->magic = 0;
    free(s);
  }
}

/* ------------------------------------------------------------- stack --- */

typedef struct {
  uint32_t magic;
  cvn_allocator backing;
  char *buf;
  int64_t cap;
  int64_t off;
} stack_state;

static void *stack_alloc(void *st, size_t size, size_t align) {
  stack_state *s = (stack_state *)st;
  int64_t a = (int64_t)align;
  int64_t off;
  if (s == NULL || s->magic != CVN_STACK_MAGIC || size == 0 || !is_pow2(a))
    return NULL;
  off = align_up(s->off, a);
  if (off < 0 || off + (int64_t)size > s->cap)
    return NULL;
  s->off = off + (int64_t)size;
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
    alloc_fatal("stack free out of order");
  s->off = (int64_t)(cp - s->buf);
}

static const cvn_allocator_vtable stack_vtable = {
    1u, 0u, "stackAllocator", stack_alloc, stack_realloc, stack_free};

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
  a.vtable = &stack_vtable;
  a.state = s;
  return a;
}

int64_t cvn_stack_mark(cvn_allocator a) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC)
    return s->off;
  return 0;
}

void cvn_stack_reset(cvn_allocator a, int64_t mark) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC) {
    if (mark < 0 || mark > s->off)
      alloc_fatal("stack reset invalid mark");
    s->off = mark;
  }
}

void cvn_stack_destroy(cvn_allocator a) {
  stack_state *s = (stack_state *)a.state;
  if (s != NULL && s->magic == CVN_STACK_MAGIC) {
    if (s->buf != NULL && s->backing.vtable != NULL &&
        s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, s->buf, (size_t)s->cap);
    s->magic = 0;
    free(s);
  }
}

/* ------------------------------------------------------------- debug --- */

typedef struct dbg_node {
  struct dbg_node *next;
  void *user;
  const char *tag;
  const char *where;
  int64_t size;
} dbg_node;

typedef struct dbg_state_s {
  uint32_t magic;
  cvn_allocator backing;
  dbg_node *live;
  dbg_node *freed;
  const char *pending_tag;
  const char *pending_where;
  int fail_on_leak;
  struct dbg_state_s *next_global;
} dbg_state;

typedef struct {
  uint32_t magic;
  uint32_t align;
  int64_t size;
  void *base;
  int64_t total;
  void *owner;
  dbg_node *node;
  char pad[CVN_DBG_HDR - 48];
} dbg_hdr;

_Static_assert(sizeof(dbg_hdr) == CVN_DBG_HDR, "debug header size");

static dbg_state *g_dbg_states = NULL;
static dbg_state *g_global_dbg = NULL;
static _Thread_local const char *tls_dbg_tag = NULL;
static _Thread_local const char *tls_dbg_where = NULL;
#ifdef CVN_DEBUG_ALLOC
static cvn_allocator g_global_alloc;
static int g_global_dbg_active = 0;
#endif
static int g_dbg_atexit_installed = 0;
static void dbg_atexit(void);
static int64_t dbg_report_state(dbg_state *s);

static dbg_hdr *hdr_of(void *p) {
  return (dbg_hdr *)((char *)p - CVN_DBG_HDR);
}

static int dbg_state_ok(dbg_state *s) {
  return s != NULL && s->magic == CVN_DEBUG_MAGIC;
}

static void dbg_unlink(dbg_state *s, dbg_node *node) {
  dbg_node **cur = &s->live;
  while (*cur != NULL) {
    if (*cur == node) {
      *cur = node->next;
      return;
    }
    cur = &(*cur)->next;
  }
}

static dbg_node *dbg_take_freed(dbg_state *s, void *user) {
  dbg_node **cur = &s->freed;
  while (*cur != NULL) {
    if ((*cur)->user == user) {
      dbg_node *n = *cur;
      *cur = n->next;
      n->next = NULL;
      return n;
    }
    cur = &(*cur)->next;
  }
  return NULL;
}

static void *dbg_alloc(void *st, size_t size, size_t align) {
  dbg_state *s = (dbg_state *)st;
  int64_t a = (int64_t)align;
  int64_t alloc_align;
  int64_t total;
  char *base;
  char *user;
  dbg_hdr *h;
  dbg_node *node;
  if (!dbg_state_ok(s) || size == 0 || size > (size_t)INT64_MAX / 2 ||
      !is_pow2(a) || a > 4096)
    return NULL;
  alloc_align = a > CVN_DBG_HDR ? a : CVN_DBG_HDR;
  total = alloc_align + (int64_t)size + CVN_DBG_TAIL;
  if (s->backing.vtable == NULL || s->backing.vtable->alloc == NULL)
    return NULL;
  base = (char *)s->backing.vtable->alloc(s->backing.state, (size_t)total,
                                          (size_t)alloc_align);
  if (base == NULL)
    return NULL;
  user = base + alloc_align;
  h = hdr_of(user);
  memset(h, 0, sizeof *h);
  h->magic = CVN_DBG_MAGIC;
  h->align = (uint32_t)a;
  h->size = (int64_t)size;
  h->base = base;
  h->total = total;
  h->owner = s;
  memset(user + size, CVN_DBG_TAIL_FILL, CVN_DBG_TAIL);
  dbg_lock();
  node = dbg_take_freed(s, user);
  if (node == NULL) {
    node = (dbg_node *)malloc(sizeof *node);
    if (node == NULL) {
      dbg_unlock();
      s->backing.vtable->free(s->backing.state, base, (size_t)total);
      return NULL;
    }
  }
  node->user = user;
  node->tag = tls_dbg_tag != NULL ? tls_dbg_tag : "bytes";
  node->where = tls_dbg_where != NULL ? tls_dbg_where : "?";
  node->size = (int64_t)size;
  node->next = s->live;
  s->live = node;
  h->node = node;
  dbg_unlock();
  return user;
}

static void dbg_free(void *st, void *p, size_t size) {
  dbg_state *s = (dbg_state *)st;
  dbg_hdr *h;
  dbg_node *cur;
  int64_t i;
  if (p == NULL)
    return;
  if (!dbg_state_ok(s))
    alloc_fatal("debug free with wrong allocator");
  dbg_lock();
  for (cur = s->freed; cur != NULL; cur = cur->next)
    if (cur->user == p)
      alloc_fatalf("double free of %s (%lld byte(s)) allocated at %s",
                   cur->tag, (long long)cur->size, cur->where);
  h = hdr_of(p);
  if (h->magic != CVN_DBG_MAGIC || h->owner != s)
    alloc_fatal("invalid free");
  if (h->size != (int64_t)size)
    alloc_fatalf("wrong size for %s at %s: expected %lld, got %lld",
                 h->node->tag, h->node->where, (long long)h->size,
                 (long long)size);
  for (i = 0; i < CVN_DBG_TAIL; i++)
    if ((unsigned char)((char *)p)[h->size + i] != CVN_DBG_TAIL_FILL)
      alloc_fatalf("redzone corrupted for %s at %s", h->node->tag,
                   h->node->where);
  dbg_unlink(s, h->node);
  h->magic = CVN_DBG_DEAD;
  h->node->next = s->freed;
  s->freed = h->node;
  {
    void *base = h->base;
    size_t total = (size_t)h->total;
    dbg_unlock();
    if (s->backing.vtable != NULL && s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, base, total);
  }
}

static void *dbg_realloc(void *st, void *oldp, size_t old_size,
                         size_t new_size, size_t align) {
  void *p;
  size_t n;
  if (oldp == NULL)
    return dbg_alloc(st, new_size, align);
  p = dbg_alloc(st, new_size, align);
  if (p == NULL)
    return NULL;
  n = old_size < new_size ? old_size : new_size;
  memcpy(p, oldp, n);
  dbg_free(st, oldp, old_size);
  return p;
}

static const cvn_allocator_vtable debug_vtable = {
    1u, 0u, "debugAllocator", dbg_alloc, dbg_realloc, dbg_free};

cvn_allocator cvn_debug_allocator(cvn_allocator backing) {
  dbg_state *s;
  cvn_allocator a;
  if (backing.vtable == &debug_vtable) {
    backing = c_allocator_raw();
  }
  s = (dbg_state *)malloc(sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  s->magic = CVN_DEBUG_MAGIC;
  s->backing = backing;
  s->live = NULL;
  s->freed = NULL;
  s->pending_tag = NULL;
  s->pending_where = NULL;
  s->fail_on_leak = 0;
  dbg_lock();
  s->next_global = g_dbg_states;
  g_dbg_states = s;
  if (!g_dbg_atexit_installed) {
    atexit(dbg_atexit);
    g_dbg_atexit_installed = 1;
  }
  dbg_unlock();
  a.vtable = &debug_vtable;
  a.state = s;
  return a;
}

bool cvn_debug_check(cvn_allocator a) {
  dbg_state *s = (dbg_state *)a.state;
  dbg_node *cur;
  bool ok = true;
  if (!dbg_state_ok(s))
    return false;
  dbg_lock();
  for (cur = s->live; cur != NULL; cur = cur->next) {
    dbg_hdr *h = hdr_of(cur->user);
    int64_t i;
    if (h->magic != CVN_DBG_MAGIC || h->owner != s) {
      ok = false;
      break;
    }
    for (i = 0; i < CVN_DBG_TAIL; i++)
      if ((unsigned char)((char *)cur->user)[h->size + i] !=
          CVN_DBG_TAIL_FILL) {
        ok = false;
        break;
      }
    if (!ok)
      break;
  }
  dbg_unlock();
  return ok;
}

static int64_t dbg_report_state(dbg_state *s) {
  dbg_node *cur;
  int64_t n = 0;
  int64_t total = 0;
  int64_t idx = 0;
  if (!dbg_state_ok(s))
    return 0;
  for (cur = s->live; cur != NULL; cur = cur->next) {
    n++;
    total += cur->size;
  }
  if (n == 0)
    return 0;
  fprintf(stderr, "[debug allocator] leaked %lld block(s), %lld byte(s)\n",
          (long long)n, (long long)total);
  for (cur = s->live; cur != NULL; cur = cur->next) {
    idx++;
    fprintf(stderr, "  #%lld %s (%lld byte(s)) at %s ptr=%p\n",
            (long long)idx, cur->tag, (long long)cur->size, cur->where,
            cur->user);
  }
  fprintf(stderr, "  by type:\n");
  for (cur = s->live; cur != NULL; cur = cur->next) {
    dbg_node *prev;
    dbg_node *scan;
    int earlier = 0;
    int64_t cnt = 0;
    int64_t sum = 0;
    for (prev = s->live; prev != cur; prev = prev->next)
      if (strcmp(prev->tag, cur->tag) == 0)
        earlier = 1;
    if (earlier)
      continue;
    for (scan = s->live; scan != NULL; scan = scan->next)
      if (strcmp(scan->tag, cur->tag) == 0) {
        cnt++;
        sum += scan->size;
      }
    fprintf(stderr, "    %s x%lld, %lld byte(s)\n", cur->tag,
            (long long)cnt, (long long)sum);
  }
  fflush(stderr);
  return n;
}

int64_t cvn_debug_report(cvn_allocator a) {
  dbg_state *s = (dbg_state *)a.state;
  int64_t n;
  if (!dbg_state_ok(s))
    return 0;
  dbg_lock();
  n = dbg_report_state(s);
  dbg_unlock();
  return n;
}

static void dbg_atexit(void) {
  dbg_state *s;
  int leaked = 0;
  int fail = 0;
  const char *env = getenv("CVN_DEBUG_FAIL_ON_LEAK");
  if (env != NULL && strcmp(env, "1") == 0)
    fail = 1;
  dbg_lock();
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    if (dbg_state_ok(s) && dbg_report_state(s) > 0) {
      leaked = 1;
      if (s->fail_on_leak)
        fail = 1;
    }
  }
  dbg_unlock();
  if (leaked && fail) {
    fflush(stderr);
    _Exit(3);
  }
}

void cvn_debug_fail_on_leak(cvn_allocator a) {
  int64_t n = cvn_debug_report(a);
  if (n > 0) {
    fprintf(stderr, "allocator error: leaked %lld block(s)\n",
            (long long)n);
    fflush(stderr);
    _Exit(3);
  }
}

void cvn_debug_destroy(cvn_allocator a) {
  dbg_state *s = (dbg_state *)a.state;
  dbg_node *cur;
  dbg_state **link;
  if (!dbg_state_ok(s))
    return;
  if (s == g_global_dbg)
    return;
  dbg_lock();
  if (s->live != NULL)
    (void)dbg_report_state(s);
  link = &g_dbg_states;
  while (*link != NULL) {
    if (*link == s) {
      *link = s->next_global;
      break;
    }
    link = &(*link)->next_global;
  }
  cur = s->live;
  while (cur != NULL) {
    dbg_node *next = cur->next;
    free(cur);
    cur = next;
  }
  cur = s->freed;
  while (cur != NULL) {
    dbg_node *next = cur->next;
    free(cur);
    cur = next;
  }
  s->magic = 0;
  free(s);
  dbg_unlock();
}

#ifdef CVN_DEBUG_ALLOC
static cvn_allocator debug_global_allocator(void) {
  if (g_global_dbg_active)
    return g_global_alloc;
  return c_allocator_raw();
}

void cvn_debug_global_init(void) {
  if (g_global_dbg_active)
    return;
  g_global_alloc = cvn_debug_allocator(c_allocator_raw());
  g_global_dbg = (dbg_state *)g_global_alloc.state;
  if (g_global_dbg == NULL)
    return;
  g_global_dbg->fail_on_leak = 1;
  g_global_dbg_active = 1;
}
#endif

void cvn_allocator_destroy(cvn_allocator *ap) {
  cvn_allocator a;
  if (ap == NULL)
    return;
  a = *ap;
  if (a.vtable == &fixed_vtable) {
    cvn_fixed_destroy(a);
  } else if (a.vtable == &arena_vtable) {
    cvn_arena_destroy(a);
  } else if (a.vtable == &stack_vtable) {
    cvn_stack_destroy(a);
  } else if (a.vtable == &debug_vtable) {
    cvn_debug_destroy(a);
  }
  *ap = cvn_null_allocator();
}

/* ------------------------------------------------------------ task --- */

/* --------------------------------------------------------- wrappers --- */

static cvn_result_ptr ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr ptr_err(int32_t code) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = (cvn_error){code, 0, 0, NULL};
  return r;
}

cvn_result_ptr cvn_alloc_aligned(cvn_allocator a, int64_t n, int64_t align) {
  void *p;
  if (n <= 0)
    return ptr_err(CVN_ERR_INVALID);
  if (align <= 0 || !is_pow2(align) || align > (1 << 20))
    return ptr_err(CVN_ERR_BAD_ALIGN);
  if (a.vtable == NULL || a.vtable == &null_vtable ||
      a.vtable->alloc == NULL)
    return ptr_err(CVN_ERR_NO_ALLOC);
  p = a.vtable->alloc(a.state, (size_t)n, (size_t)align);
  if (p == NULL)
    return ptr_err(CVN_ERR_OOM);
  if (((uintptr_t)p & (uintptr_t)(align - 1)) != 0) {
    if (a.vtable->free != NULL)
      a.vtable->free(a.state, p, (size_t)n);
    return ptr_err(CVN_ERR_BAD_ALIGN);
  }
  return ptr_ok(p);
}

cvn_result_ptr cvn_alloc_bytes(cvn_allocator a, int64_t n) {
  return cvn_alloc_aligned(a, n, 8);
}

cvn_result_ptr cvn_alloc_tagged(cvn_allocator a, int64_t n, int64_t align,
                                const char *tag, const char *where) {
  if (a.vtable == &debug_vtable) {
    dbg_state *s = (dbg_state *)a.state;
    if (dbg_state_ok(s)) {
      cvn_result_ptr r;
      tls_dbg_tag = tag != NULL ? tag : "?";
      tls_dbg_where = where != NULL ? where : "?";
      r = cvn_alloc_aligned(a, n, align);
      tls_dbg_tag = NULL;
      tls_dbg_where = NULL;
      return r;
    }
  }
  return cvn_alloc_aligned(a, n, align);
}

cvn_result_ptr cvn_alloc_zeroed(cvn_allocator a, int64_t n) {
  cvn_result_ptr r = cvn_alloc_aligned(a, n, 8);
  if (r.tag == 0u)
    memset(r.u.ok, 0, (size_t)n);
  return r;
}

cvn_result_ptr cvn_realloc_aligned(cvn_allocator a, void *p, int64_t oldn,
                                   int64_t newn, int64_t align) {
  void *q;
  if (newn <= 0)
    return ptr_err(CVN_ERR_INVALID);
  if (align <= 0 || !is_pow2(align) || align > (1 << 20))
    return ptr_err(CVN_ERR_BAD_ALIGN);
  if (a.vtable == NULL || a.vtable == &null_vtable ||
      a.vtable->realloc == NULL)
    return ptr_err(CVN_ERR_NO_ALLOC);
  if (p == NULL)
    return cvn_alloc_aligned(a, newn, align);
  q = a.vtable->realloc(a.state, p, (size_t)oldn, (size_t)newn,
                        (size_t)align);
  if (q == NULL)
    return ptr_err(CVN_ERR_OOM);
  if (((uintptr_t)q & (uintptr_t)(align - 1)) != 0)
    return ptr_err(CVN_ERR_BAD_ALIGN);
  return ptr_ok(q);
}

cvn_result_ptr cvn_realloc_bytes(cvn_allocator a, void *p, int64_t oldn,
                                 int64_t newn) {
  return cvn_realloc_aligned(a, p, oldn, newn, 8);
}

void cvn_free_bytes(cvn_allocator a, void *p, int64_t n) {
  if (p == NULL || n < 0)
    return;
  if (a.vtable == NULL || a.vtable->free == NULL)
    return;
  a.vtable->free(a.state, p, (size_t)n);
}

/* ---------------------------------------------------------- helpers --- */

void *cvn_null_pointer(void) { return NULL; }

bool cvn_is_aligned(void *p, int64_t align) {
  if (p == NULL || align <= 0)
    return false;
  return ((uintptr_t)p % (uintptr_t)align) == 0;
}

bool cvn_is_null_ptr(void *p) { return p == NULL; }

int64_t cvn_ptr_addr(void *p) { return (int64_t)(uintptr_t)p; }

void cvn_mem_fill(void *p, uint8_t v, int64_t n) {
  if (p != NULL && n > 0)
    memset(p, v, (size_t)n);
}

void cvn_mem_copy(void *dst, void *src, int64_t n) {
  if (dst != NULL && src != NULL && n > 0)
    memcpy(dst, src, (size_t)n);
}

uint8_t cvn_mem_byte(void *p, int64_t i) {
  return ((uint8_t *)p)[i];
}

void cvn_mem_set_byte(void *p, int64_t i, uint8_t v) {
  ((uint8_t *)p)[i] = v;
}
