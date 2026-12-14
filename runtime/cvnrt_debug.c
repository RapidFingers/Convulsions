/* debugAllocator: redzone, double free, leak tracking.
 *
 * Утечки по умолчанию только печатаются на выходе (код возврата программы
 * не меняется). Строгий режим: сборка с -DCVN_DEBUG_LEAK_FAIL=1 или env
 * CVN_DEBUG_FAIL_ON_LEAK=1; явный cvn_debug_fail_on_leak() всегда даёт exit 3.
 */
#include "cvnrt_alloc_internal.h"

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

/* ------------------------------------------------------------- debug --- */

typedef struct dbg_node {
  struct dbg_node *next;
  void *user;
  const char *tag;
  const char *where;
  const char *free_where;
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
static _Thread_local const char *tls_dbg_free_where = NULL;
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
  node->free_where = NULL;
  node->size = (int64_t)size;
  node->next = s->live;
  s->live = node;
  h->node = node;
  dbg_unlock();
  return user;
}

static void dbg_free(void *st, void *p, size_t size) {
  const char *where = tls_dbg_free_where;
  dbg_state *s = (dbg_state *)st;
  dbg_hdr *h;
  dbg_node *cur;
  int64_t i;
  tls_dbg_free_where = NULL;
  if (p == NULL)
    return;
  if (!dbg_state_ok(s))
    cvn_alloc_fatal("debug free with wrong allocator");
  dbg_lock();
  for (cur = s->freed; cur != NULL; cur = cur->next) {
    if (cur->user == p) {
      const char *tag = cur->tag;
      const char *allocated = cur->where;
      const char *first = cur->free_where != NULL ? cur->free_where : "?";
      int64_t n = cur->size;
      dbg_unlock();
      cvn_alloc_fatalf(
          "double free of %s (%lld byte(s))\n"
          "  allocated at %s\n"
          "  first freed at %s\n"
          "  second free at %s\n"
          "  ptr=%p",
          tag, (long long)n, allocated, first,
          where != NULL ? where : "?", p);
      return;
    }
  }
  h = hdr_of(p);
  if (h->magic != CVN_DBG_MAGIC || h->owner != s)
    cvn_alloc_fatal("invalid free");
  if (h->size != (int64_t)size)
    cvn_alloc_fatalf("wrong size for %s at %s: expected %lld, got %lld",
                 h->node->tag, h->node->where, (long long)h->size,
                 (long long)size);
  for (i = 0; i < CVN_DBG_TAIL; i++)
    if ((unsigned char)((char *)p)[h->size + i] != CVN_DBG_TAIL_FILL)
      cvn_alloc_fatalf("redzone corrupted for %s at %s", h->node->tag,
                   h->node->where);
  dbg_unlink(s, h->node);
  h->magic = CVN_DBG_DEAD;
  h->node->free_where = where;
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

static void debug_destroy_state(void *st);

static void debug_tag_state(void *st, const char *tag, const char *where) {
  (void)st;
  tls_dbg_tag = tag;
  tls_dbg_where = where;
}

void cvn_debug_free_site(cvn_allocator a, const char *where) {
  dbg_state *s = (dbg_state *)a.state;
  if (!dbg_state_ok(s))
    return;
  tls_dbg_free_where = where;
}

static const cvn_allocator_vtable debug_vtable = {
    2u, 0u, "debugAllocator", dbg_alloc, dbg_realloc, dbg_free,
    debug_destroy_state, debug_tag_state};

cvn_allocator cvn_debug_allocator(cvn_allocator backing) {
  dbg_state *s;
  cvn_allocator a;
  if (backing.vtable == &debug_vtable) {
    backing = cvn_c_allocator_raw();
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

void cvn_dbg_check_destroy(void *p, const char *type_name,
                          const char *where) {
  dbg_state *s;
  dbg_node *cur;
  if (p == NULL)
    return;
  dbg_lock();
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    if (!dbg_state_ok(s))
      continue;
    for (cur = s->freed; cur != NULL; cur = cur->next) {
      if (cur->user == p) {
        const char *tag = type_name != NULL ? type_name : cur->tag;
        const char *allocated = cur->where;
        const char *freed_at =
            cur->free_where != NULL ? cur->free_where : "?";
        int64_t n = cur->size;
        dbg_unlock();
        cvn_alloc_fatalf(
            "destroy of %s after free (%lld byte(s))\n"
            "  allocated at %s\n"
            "  freed at %s\n"
            "  destroy at %s\n"
            "  ptr=%p",
            tag, (long long)n, allocated, freed_at,
            where != NULL ? where : "?", p);
        return;
      }
    }
    for (cur = s->live; cur != NULL; cur = cur->next) {
      if (cur->user == p) {
        dbg_unlock();
        return;
      }
    }
  }
  dbg_unlock();
}

/* Контракт destroy: ровно один раз. В debug уничтоженный объект заполняется
   отравой, а вход в destroy проверяет первые байты: совпали — объект уже
   уничтожен. В release ни проверки, ни заполнения нет. */
#define CVN_DBG_POISON 0xDDu

static _Thread_local const char *tls_destroy_site = NULL;

void cvn_dbg_destroy_site(const char *where) { tls_destroy_site = where; }

static int dbg_all_poison(const unsigned char *b, int64_t n) {
  int64_t i;
  for (i = 0; i < n; i++)
    if (b[i] != CVN_DBG_POISON)
      return 0;
  return 1;
}

void cvn_dbg_destroy_begin(void *p, int64_t size, const char *type_name) {
  int64_t n;
  if (p == NULL || size <= 0)
    return;
  /* Только начало объекта: конструкторы обнуляют поля, но не обязаны
     затирать выравнивающие промежутки в конце структуры. */
  n = size < 8 ? size : 8;
  if (dbg_all_poison((const unsigned char *)p, n))
    cvn_alloc_fatalf(
        "destroy of %s twice\n"
        "  destroy at %s\n"
        "  ptr=%p",
        type_name != NULL ? type_name : "?",
        tls_destroy_site != NULL ? tls_destroy_site : "?", p);
}

void cvn_dbg_destroy_end(void *p, int64_t size, const char *type_name) {
  (void)type_name;
  if (p == NULL || size <= 0)
    return;
  memset(p, CVN_DBG_POISON, (size_t)size);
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

#ifdef CVN_DEBUG_LEAK_FAIL
static const int g_fail_on_leak_default = 1;
#else
static const int g_fail_on_leak_default = 0;
#endif

static void dbg_atexit(void) {
  dbg_state *s;
  int leaked = 0;
  int state_fail = 0;
  int forced = -1; /* -1: env не задан, 0: report, 1: fail */
  int do_fail;
  const char *env = getenv("CVN_DEBUG_FAIL_ON_LEAK");
  if (env != NULL) {
    if (strcmp(env, "1") == 0 || strcmp(env, "true") == 0)
      forced = 1;
    else if (strcmp(env, "0") == 0 || strcmp(env, "false") == 0)
      forced = 0;
  }
  dbg_lock();
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    if (dbg_state_ok(s) && dbg_report_state(s) > 0) {
      leaked = 1;
      if (s->fail_on_leak)
        state_fail = 1;
    }
  }
  dbg_unlock();
  if (!leaked)
    return;
  do_fail = (forced >= 0) ? forced : (state_fail || g_fail_on_leak_default);
  if (do_fail) {
    fflush(stderr);
    _Exit(3);
  }
  fprintf(stderr,
          "[debug allocator] leak check: report-only; set "
          "CVN_DEBUG_FAIL_ON_LEAK=1 or build with --leak-check=fail "
          "to exit 3\n");
  fflush(stderr);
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

static void debug_destroy_state(void *st) {
  dbg_state *s = (dbg_state *)st;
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

void cvn_debug_destroy(cvn_allocator a) {
  debug_destroy_state(a.state);
}

#ifdef CVN_DEBUG_ALLOC
cvn_allocator cvn_debug_global_allocator(void) {
  if (g_global_dbg_active)
    return g_global_alloc;
  return cvn_c_allocator_raw();
}

void cvn_debug_global_init(void) {
  if (g_global_dbg_active)
    return;
  g_global_alloc = cvn_debug_allocator(cvn_c_allocator_raw());
  g_global_dbg = (dbg_state *)g_global_alloc.state;
  if (g_global_dbg == NULL)
    return;
  g_global_dbg_active = 1;
}
#endif