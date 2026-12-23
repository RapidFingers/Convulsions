/* debugAllocator: redzone, double free, leak tracking.
 *
 * Утечки по умолчанию только печатаются на выходе (код возврата программы
 * не меняется). Строгий режим: сборка с -DCVN_DEBUG_LEAK_FAIL=1 или env
 * CVN_DEBUG_FAIL_ON_LEAK=1; явный cvn_debug_fail_on_leak() всегда даёт exit 3.
 */
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#endif
#include "cvnrt_alloc_internal.h"
#include "cvnrt_report.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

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
#include <direct.h>
#include <windows.h>
#else
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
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

/* Яд освобождённой памяти и карантина destroy/free (use-after-free). */
#define CVN_DBG_POISON 0xDDu

/* Карантин: освобождённые блоки держим отравленными (CVN_DBG_POISON) у
   backing-аллокатора до конца прогона или лимита (блоков/байт), затем самый
   старый отдаём backing. Запись в такой блок ловится cvn_debug_check. */
#define CVN_QUAR_MAX_BLOCKS 256
#define CVN_QUAR_MAX_BYTES (256 * 1024)

/* Guard-страницы: блоки не меньше порога получают память через ОС (страницы)
   и PROT_NONE-страницу сразу за данными: запись/чтение за пределы блока
   (включая выход за 16-байтный redzone) даёт SIGSEGV/исключение доступа →
   перехватчик пишет cvn-report.json (reason "signal", site, fiber). */
#define CVN_DBG_GUARD_MAGIC 0x44564732u
#define CVN_DBG_GUARD_MIN ((size_t)32 * 1024)

typedef struct dbg_node {
  struct dbg_node *next;
  struct dbg_node *qnext; /* очередь карантина (s->freed остаётся для double free) */
  void *user;
  const char *tag;
  const char *where;
  const char *free_where;
  int fiber; /* id фибера-аллокатора (-1 — вне фибер-задачи) */
  int64_t size;
  void *qbase;   /* backing base, пока блок в карантине (NULL — не в карантине) */
  size_t qtotal;
} dbg_node;

typedef struct dbg_state_s {
  uint32_t magic;
  cvn_allocator backing;
  dbg_node *live;
  dbg_node *freed;
  const char *pending_tag;
  const char *pending_where;
  int fail_on_leak;
  /* Бюджет памяти (cvn_alloc_limit): живые байты и лимит (0 — без лимита). */
  int64_t live_bytes;
  int64_t peak_bytes;
  int64_t total_bytes;
  int64_t limit;
  /* Карантин освобождённых блоков (use-after-free). */
  dbg_node *quar_head;
  dbg_node *quar_tail;
  int quar_count;
  int64_t quar_bytes;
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

/* Реестр уничтоженных адресов: адрес -> тип и сайт destroy. Запись живёт от
   destroy до free или до нового выделения по тому же адресу. Таблица
   статическая и фиксированная: диагностика не растёт вместе с числом
   операций и не становится сама источником утечки. */
#define CVN_DBG_DESTROY_SLOTS 1024u
#define CVN_DBG_REG_TOMBSTONE ((void *)(uintptr_t)1)

typedef struct {
  void *addr;
  const char *type_name;
  const char *destroy_where;
} dbg_destroy_slot;

static dbg_destroy_slot g_destroy_reg[CVN_DBG_DESTROY_SLOTS];
static uint32_t g_destroy_reg_used = 0;
static int64_t g_destroy_reg_evictions = 0;

static uint32_t dbg_reg_hash(void *p) {
  uintptr_t x = (uintptr_t)p >> 4;
  x ^= x >> 16;
  x *= (uintptr_t)0x9E3779B1u;
  x ^= x >> 13;
  return (uint32_t)(x % CVN_DBG_DESTROY_SLOTS);
}

/* Вызывать под dbg_lock: лок не рекурсивный. */
static dbg_destroy_slot *dbg_reg_find_locked(void *p, uint32_t *insert_at) {
  uint32_t h = dbg_reg_hash(p);
  uint32_t first_tomb = UINT32_MAX;
  uint32_t i;
  for (i = 0; i < CVN_DBG_DESTROY_SLOTS; i++) {
    uint32_t idx = (h + i) % CVN_DBG_DESTROY_SLOTS;
    dbg_destroy_slot *slot = &g_destroy_reg[idx];
    if (slot->addr == NULL) {
      if (insert_at != NULL)
        *insert_at = first_tomb != UINT32_MAX ? first_tomb : idx;
      return NULL;
    }
    if (slot->addr == CVN_DBG_REG_TOMBSTONE) {
      if (first_tomb == UINT32_MAX)
        first_tomb = idx;
      continue;
    }
    if (slot->addr == p) {
      if (insert_at != NULL)
        *insert_at = idx;
      return slot;
    }
  }
  if (insert_at != NULL)
    *insert_at = first_tomb;
  return NULL;
}

static void dbg_reg_clear_locked(void *p) {
  uint32_t at = 0;
  dbg_destroy_slot *slot = dbg_reg_find_locked(p, &at);
  if (slot == NULL)
    return;
  slot->addr = CVN_DBG_REG_TOMBSTONE;
  slot->type_name = NULL;
  slot->destroy_where = NULL;
  if (g_destroy_reg_used > 0)
    g_destroy_reg_used--;
}

static void dbg_reg_insert_locked(void *p, const char *type_name,
                                  const char *where) {
  uint32_t at = UINT32_MAX;
  dbg_destroy_slot *slot = dbg_reg_find_locked(p, &at);
  if (slot == NULL) {
    if (at == UINT32_MAX) {
      /* Таблица заполнена: сбрасываем её целиком. Это только страховка от
         неограниченного роста; обычный размер — число уничтоженных, но ещё
         не освобождённых адресов, а не число операций. */
      memset(g_destroy_reg, 0, sizeof g_destroy_reg);
      g_destroy_reg_used = 0;
      g_destroy_reg_evictions++;
      at = dbg_reg_hash(p);
    }
    if (g_destroy_reg[at].addr != CVN_DBG_REG_TOMBSTONE)
      g_destroy_reg_used++;
    slot = &g_destroy_reg[at];
  }
  slot->addr = p;
  slot->type_name = type_name;
  slot->destroy_where = where;
}

/* Hot-allocations (поле hotAllocations в cvn-stats.json): суммарные число и
   байты по паре сайт аллокации + тип за всю жизнь процесса. Таблица
   статическая — диагностика не аллоцирует. Заполняется в dbg_alloc под
   dbg_lock, читается dbg_hot_snapshot (вызывается из cvn_stats_write_json). */
#define CVN_HOT_SLOTS 128

typedef struct {
  const char *site;
  const char *tag;
  unsigned long long count;
  unsigned long long bytes;
} dbg_hot_slot;

#define CVN_AS_MAX 64
#define CVN_AS_FRAMES 8
typedef struct {
  void *frames[CVN_AS_FRAMES];
  int n;
  unsigned long long calls;
  unsigned long long bytes;
} dbg_as_slot;
static dbg_as_slot g_as[CVN_AS_MAX];
static int g_as_n = 0;
static int g_as_on = -1;

static int dbg_alloc_stacks_on(void) {
  const char *v;
  if (g_as_on < 0) {
    v = getenv("CVN_ALLOC_STACKS");
    g_as_on = v != NULL && v[0] != '\0' && strcmp(v, "0") != 0 &&
              strcmp(v, "false") != 0 && strcmp(v, "off") != 0;
  }
  return g_as_on;
}

static void dbg_alloc_site_note(size_t size) {
  void *fr[CVN_AS_FRAMES];
  int n, i;
  if (!dbg_alloc_stacks_on())
    return;
  n = cvn_report_backtrace(fr, CVN_AS_FRAMES);
  if (n <= 0)
    return;
  for (i = 0; i < g_as_n; i++) {
    if (g_as[i].n == n &&
        memcmp(g_as[i].frames, fr, (size_t)n * sizeof(void *)) == 0) {
      g_as[i].calls++;
      g_as[i].bytes += (unsigned long long)size;
      return;
    }
  }
  if (g_as_n < CVN_AS_MAX) {
    memcpy(g_as[g_as_n].frames, fr, (size_t)n * sizeof(void *));
    g_as[g_as_n].n = n;
    g_as[g_as_n].calls = 1;
    g_as[g_as_n].bytes = (unsigned long long)size;
    g_as_n++;
  }
}

int cvn_dbg_alloc_sites(cvn_alloc_site_fn fn, void *ctx) {
  int i;
  if (fn == NULL)
    return 0;
  dbg_lock();
  for (i = 0; i < g_as_n; i++)
    fn(ctx, g_as[i].frames, g_as[i].n, g_as[i].calls, g_as[i].bytes);
  dbg_unlock();
  return g_as_n;
}

static dbg_hot_slot g_hot[CVN_HOT_SLOTS];
static int g_hot_n = 0;
static int g_hot_drops = 0;

static void dbg_hot_note_locked(const char *site, const char *tag,
                                size_t size) {
  int i;
  for (i = 0; i < g_hot_n; i++) {
    if (strcmp(g_hot[i].site, site) == 0 && strcmp(g_hot[i].tag, tag) == 0) {
      g_hot[i].count++;
      g_hot[i].bytes += (unsigned long long)size;
      return;
    }
  }
  if (g_hot_n >= CVN_HOT_SLOTS) {
    g_hot_drops++;
    return;
  }
  g_hot[g_hot_n].site = site;
  g_hot[g_hot_n].tag = tag;
  g_hot[g_hot_n].count = 1;
  g_hot[g_hot_n].bytes = (unsigned long long)size;
  g_hot_n++;
}

/* Топ-N сайтов по байтам (убыв.). Префикс out[] — валидные записи.
   Вызывается из cvn_stats_write_json (cvnrt_stats.c) как weak-символ. */
int cvn_dbg_hot_snapshot(cvn_stats_hot_alloc *out, int max) {
  int i, j, n, k;
  if (out == NULL || max <= 0)
    return 0;
  dbg_lock();
  if (g_hot_n == 0) {
    dbg_unlock();
    return 0;
  }
  n = g_hot_n < max ? g_hot_n : max;
  k = 0;
  {
    int used[CVN_HOT_SLOTS];
    for (i = 0; i < g_hot_n; i++)
      used[i] = 0;
    for (j = 0; j < n; j++) {
      int best = -1;
      for (i = 0; i < g_hot_n; i++) {
        if (used[i])
          continue;
        if (best < 0 || g_hot[i].bytes > g_hot[best].bytes)
          best = i;
      }
      if (best < 0)
        break;
      used[best] = 1;
      out[k].site = g_hot[best].site;
      out[k].tag = g_hot[best].tag;
      out[k].count = g_hot[best].count;
      out[k].bytes = g_hot[best].bytes;
      k++;
    }
  }
  dbg_unlock();
  return k;
}

/* Полная статистика таблицы горячих аллокаций: сколько слотов занято и
 * сколько аллокаций не поместилось (для поля truncated в cvn-stats-1).
 * Вызывается из cvnrt_stats.c как weak-символ. */
void cvn_dbg_hot_stats(int *total, int *dropped) {
  dbg_lock();
  if (total != NULL)
    *total = g_hot_n;
  if (dropped != NULL)
    *dropped = g_hot_drops;
  dbg_unlock();
}

static dbg_state *g_dbg_states = NULL;
static dbg_state *g_global_dbg = NULL;
static int g_leak_json_nonzero = 0;
static int dbg_state_ok(dbg_state *s);

/* Обход живых блоков для онлайн-снимка памяти (cvn-mem-1): под dbg_lock, без
   выделений памяти. totals заполняется суммой по всем состояниям. */
int cvn_dbg_live_visit(cvn_live_block_fn fn, void *ctx,
                       cvn_mem_totals *totals) {
  dbg_state *s;
  int count = 0;
  if (totals != NULL) {
    totals->liveBlocks = 0;
    totals->liveBytes = 0;
    totals->peakBytes = 0;
    totals->totalBytes = 0;
  }
  dbg_lock();
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    dbg_node *cur;
    if (!dbg_state_ok(s))
      continue;
    if (totals != NULL) {
      totals->peakBytes += (unsigned long long)(s->peak_bytes > 0 ? s->peak_bytes : 0);
      totals->totalBytes += (unsigned long long)(s->total_bytes > 0 ? s->total_bytes : 0);
    }
    for (cur = s->live; cur != NULL; cur = cur->next) {
      count++;
      if (totals != NULL) {
        totals->liveBlocks++;
        totals->liveBytes += (unsigned long long)(cur->size > 0 ? cur->size : 0);
      }
      if (fn != NULL)
        fn(ctx, cur->user, (unsigned long long)(cur->size > 0 ? cur->size : 0),
           cur->tag != NULL ? cur->tag : "?",
           cur->where != NULL ? cur->where : "?");
    }
  }
  dbg_unlock();
  return count;
}

/* Разбивка живых блоков по фиберу (поле byFiber[] снимка cvn-mem-1):
   out[].fiber — id фибера (-1 — вне задачи), out[].bytes/count — живые.
   Возвращает число записей (не больше max). */
int cvn_dbg_live_by_fiber(int *out_fiber, unsigned long long *out_blocks,
                          unsigned long long *out_bytes, int max) {
  dbg_state *s;
  int n = 0, i;
  if (max <= 0)
    return 0;
  dbg_lock();
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    dbg_node *cur;
    if (!dbg_state_ok(s))
      continue;
    for (cur = s->live; cur != NULL; cur = cur->next) {
      unsigned long long sz = (unsigned long long)(cur->size > 0 ? cur->size : 0);
      for (i = 0; i < n; i++)
        if (out_fiber[i] == cur->fiber)
          break;
      if (i == n) {
        if (n >= max)
          continue;
        out_fiber[n] = cur->fiber;
        out_blocks[n] = 0;
        out_bytes[n] = 0;
        n++;
      }
      out_blocks[i]++;
      out_bytes[i] += sz;
    }
  }
  dbg_unlock();
  return n;
}
typedef struct cvn_dbg_tls {
  const char *tag;
  const char *where;
  const char *free_where;
  const char *destroy_site;
} cvn_dbg_tls;

static cvn_dbg_tls *dbg_tls(void) {
#ifdef _WIN32
  return (cvn_dbg_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_DEBUG,
                                      sizeof(cvn_dbg_tls));
#else
  static _Thread_local cvn_dbg_tls t;
  return &t;
#endif
}
#ifdef CVN_DEBUG_ALLOC
static cvn_allocator g_global_alloc;
static int g_global_dbg_active = 0;
#endif
static int g_dbg_atexit_installed = 0;
static void dbg_atexit(void);
static int64_t dbg_report_state(dbg_state *s);
static void dbg_write_leak_json(dbg_state **states, int nstates);


static dbg_hdr *hdr_of(void *p) {
  return (dbg_hdr *)((char *)p - CVN_DBG_HDR);
}

#if defined(__GNUC__) || defined(__clang__)
extern int cvn_fiber_current_id(void) __attribute__((weak));
static int dbg_current_fiber(void) {
  return cvn_fiber_current_id != NULL ? cvn_fiber_current_id() : -1;
}
#else
static int dbg_current_fiber(void) { return -1; }
#endif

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

/* Память через ОС: [данные: data байт, выровнено на CVN_PAGE_SIZE][guard:
   PROT_NONE]. Возвращает начало региона или NULL. */
static void *dbg_guard_alloc(size_t region, size_t data) {
#ifdef _WIN32
  char *base = (char *)VirtualAlloc(NULL, region, MEM_RESERVE | MEM_COMMIT,
                                    PAGE_READWRITE);
  DWORD old = 0;
  if (base == NULL)
    return NULL;
  if (!VirtualProtect(base + data, region - data, PAGE_NOACCESS, &old)) {
    (void)VirtualFree(base, 0, MEM_RELEASE);
    return NULL;
  }
  return base;
#else
  char *base = (char *)mmap(NULL, region, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (base == MAP_FAILED)
    return NULL;
  if (mprotect(base + data, region - data, PROT_NONE) != 0) {
    (void)munmap(base, region);
    return NULL;
  }
  return base;
#endif
}

static void dbg_guard_free(void *base, size_t region) {
  if (base == NULL)
    return;
#ifdef _WIN32
  (void)region;
  (void)VirtualFree(base, 0, MEM_RELEASE);
#else
  (void)munmap(base, region);
#endif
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
  int guarded;
  if (!dbg_state_ok(s) || size == 0 || size > (size_t)INT64_MAX / 2 ||
      !is_pow2(a) || a > 4096)
    return NULL;
  alloc_align = a > CVN_DBG_HDR ? a : CVN_DBG_HDR;
  total = alloc_align + (int64_t)size + CVN_DBG_TAIL;
  guarded = size >= CVN_DBG_GUARD_MIN;
  if (guarded) {
    size_t payload = (size_t)total;
    size_t data = (payload + CVN_PAGE_SIZE - 1) & ~((size_t)CVN_PAGE_SIZE - 1);
    size_t region = data + CVN_PAGE_SIZE;
    base = (char *)dbg_guard_alloc(region, data);
    if (base != NULL)
      total = (int64_t)region;
    else
      guarded = 0; /* не удалось взять страницы — обычный путь */
  }
  if (!guarded) {
    if (s->backing.vtable == NULL || s->backing.vtable->alloc == NULL)
      return NULL;
    base = (char *)s->backing.vtable->alloc(s->backing.state, (size_t)total,
                                            (size_t)alloc_align);
    if (base == NULL)
      return NULL;
  }
  user = base + alloc_align;
  h = hdr_of(user);
  memset(h, 0, sizeof *h);
  h->magic = guarded ? CVN_DBG_GUARD_MAGIC : CVN_DBG_MAGIC;
  h->align = (uint32_t)a;
  h->size = (int64_t)size;
  h->base = base;
  h->total = total;
  h->owner = s;
  memset(user + size, CVN_DBG_TAIL_FILL, CVN_DBG_TAIL);
  if (size >= (size_t)(64 * 1024) && cvn_trace_enabled()) {
    char tb[64];
    snprintf(tb, sizeof tb, "bytes=%llu guarded=%d",
             (unsigned long long)size, guarded);
    cvn_trace_event("alloc", tb);
  }
  dbg_lock();
  /* Новое выделение по этому адресу начинает новую жизнь объекта: отметка
     прошлого destroy к ней не относится. */
  dbg_reg_clear_locked(user);
  node = dbg_take_freed(s, user);
  if (node == NULL) {
    node = (dbg_node *)malloc(sizeof *node);
    if (node == NULL) {
      dbg_unlock();
      if (h->magic == CVN_DBG_GUARD_MAGIC)
        dbg_guard_free(base, (size_t)total);
      else if (s->backing.vtable != NULL &&
               s->backing.vtable->free != NULL)
        s->backing.vtable->free(s->backing.state, base, (size_t)total);
      return NULL;
    }
  }
  node->user = user;
  {
    cvn_dbg_tls *tls = dbg_tls();
    node->tag = tls->tag != NULL ? tls->tag : "bytes";
    node->where = tls->where != NULL ? tls->where : "?";
  }
  node->free_where = NULL;
  node->fiber = dbg_current_fiber();
  node->size = (int64_t)size;
  node->qnext = NULL;
  node->qbase = NULL;
  node->qtotal = 0;
  node->next = s->live;
  s->live = node;
  h->node = node;
  dbg_hot_note_locked(node->where, node->tag, size);
  if (dbg_alloc_stacks_on())
    dbg_alloc_site_note(size);
  s->live_bytes += (int64_t)size;
  s->total_bytes += (int64_t)size;
  if (s->live_bytes > s->peak_bytes)
    s->peak_bytes = s->live_bytes;
  if (s->limit > 0 && s->live_bytes > s->limit) {
    /* Бюджет памяти: превышение фатально, с сайтом и типом блока. */
    const char *tag = node->tag;
    const char *where = node->where;
    int64_t live = s->live_bytes;
    int64_t lim = s->limit;
    int64_t sz = node->size;
    dbg_unlock();
    cvn_alloc_fatalf(
        "allocation limit exceeded: live %lld byte(s) > limit %lld byte(s)\n"
        "  allocation of %lld byte(s) %s at %s",
        (long long)live, (long long)lim, (long long)sz, tag, where);
    return NULL;
  }
  dbg_unlock();
  return user;
}

static void dbg_free(void *st, void *p, size_t size) {
  cvn_dbg_tls *tls = dbg_tls();
  const char *where = tls->free_where;
  dbg_state *s = (dbg_state *)st;
  dbg_hdr *h;
  dbg_node *cur;
  int64_t i;
  int guarded;
  tls->free_where = NULL;
  if (p == NULL)
    return;
  if (!dbg_state_ok(s))
    cvn_alloc_fatal("debug free with wrong allocator");
  dbg_lock();
  /* Освобождение закрывает жизнь объекта: отметка destroy больше не нужна. */
  dbg_reg_clear_locked(p);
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
  guarded = (h->magic == CVN_DBG_GUARD_MAGIC);
  if (h->magic != CVN_DBG_MAGIC && !guarded) {
    /* Адреса нет ни в живых, ни в освобождённых: это не повтор, а чужой
       указатель. Отдельный текст важен: «двойное освобождение» и «free не
       того указателя» чинятся по-разному. */
    dbg_unlock();
    cvn_alloc_fatalf(
        "free of untracked pointer (never allocated by this allocator)\n"
        "  free at %s\n"
        "  ptr=%p",
        where != NULL ? where : "?", p);
    return;
  }
  if (h->owner != s) {
    const char *tag = h->node != NULL ? h->node->tag : "?";
    const char *allocated = h->node != NULL ? h->node->where : "?";
    int64_t n = h->size;
    dbg_unlock();
    cvn_alloc_fatalf(
        "free with wrong allocator: block %s (%lld byte(s))\n"
        "  allocated at %s\n"
        "  free at %s\n"
        "  ptr=%p",
        tag, (long long)n, allocated, where != NULL ? where : "?", p);
    return;
  }
  if (h->size != (int64_t)size)
    cvn_alloc_fatalf("wrong size for %s at %s: expected %lld, got %lld",
                 h->node->tag, h->node->where, (long long)h->size,
                 (long long)size);
  for (i = 0; i < CVN_DBG_TAIL; i++)
    if ((unsigned char)((char *)p)[h->size + i] != CVN_DBG_TAIL_FILL)
      cvn_alloc_fatalf("redzone corrupted for %s at %s", h->node->tag,
                   h->node->where);
  dbg_unlink(s, h->node);
  s->live_bytes -= h->node->size;
  h->magic = CVN_DBG_DEAD;
  h->node->free_where = where;
  h->node->next = s->freed;
  s->freed = h->node;
  if (guarded) {
    /* Guard-блок: отравляем данные и сразу возвращаем регион ОС. */
    void *gbase = h->base;
    size_t gregion = (size_t)h->total;
    memset(p, CVN_DBG_POISON, (size_t)h->size);
    dbg_unlock();
    dbg_guard_free(gbase, gregion);
    return;
  }
  /* Карантин: блок остаётся выделенным у backing, но заполнен ядом 0xDD —
     cvn_debug_check ловит запись в освобождённую память. При переполнении
     лимита самый старый блок отдаётся backing. */
  memset(p, CVN_DBG_POISON, (size_t)h->size);
  h->node->qbase = h->base;
  h->node->qtotal = (size_t)h->total;
  h->node->qnext = NULL;
  if (s->quar_tail != NULL)
    s->quar_tail->qnext = h->node;
  else
    s->quar_head = h->node;
  s->quar_tail = h->node;
  s->quar_count++;
  s->quar_bytes += h->node->size;
  while (s->quar_head != NULL &&
         (s->quar_count > CVN_QUAR_MAX_BLOCKS ||
          s->quar_bytes > CVN_QUAR_MAX_BYTES)) {
    dbg_node *q = s->quar_head;
    void *qbase = q->qbase;
    size_t qtotal = q->qtotal;
    s->quar_head = q->qnext;
    if (s->quar_head == NULL)
      s->quar_tail = NULL;
    q->qnext = NULL;
    q->qbase = NULL;
    q->qtotal = 0;
    s->quar_count--;
    s->quar_bytes -= q->size;
    dbg_unlock();
    if (qbase != NULL && s->backing.vtable != NULL &&
        s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, qbase, qtotal);
    dbg_lock();
  }
  dbg_unlock();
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
  cvn_dbg_tls *tls = dbg_tls();
  (void)st;
  tls->tag = tag;
  tls->where = where;
}

void cvn_debug_free_site(cvn_allocator a, const char *where) {
  dbg_state *s = (dbg_state *)a.state;
  if (!dbg_state_ok(s))
    return;
  dbg_tls()->free_where = where;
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
  s->live_bytes = 0;
  s->peak_bytes = 0;
  s->total_bytes = 0;
  s->limit = 0;
  s->quar_head = NULL;
  s->quar_tail = NULL;
  s->quar_count = 0;
  s->quar_bytes = 0;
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
    if ((h->magic != CVN_DBG_MAGIC && h->magic != CVN_DBG_GUARD_MAGIC) ||
        h->owner != s) {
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
  /* Карантин: освобождённые блоки обязаны оставаться заполненными ядом. */
  if (ok) {
    for (cur = s->quar_head; cur != NULL; cur = cur->qnext) {
      const unsigned char *q = (const unsigned char *)cur->user;
      int64_t j;
      for (j = 0; j < cur->size; j++) {
        if (q[j] != CVN_DBG_POISON) {
          ok = false;
          break;
        }
      }
      if (!ok)
        break;
    }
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
   отравой, а вход в destroy сверяет адрес с реестром уничтоженных: запись
   хранит тип и место первого вызова. Отравa и реестр проверяются вместе:
   адрес мог достаться новому объекту, тогда память уже не отравлена и это не
   повторный destroy, а новая жизнь. В release ни проверки, ни заполнения
   нет. Яд CVN_DBG_POISON определён выше (рядом с карантином). */

void cvn_dbg_destroy_site(const char *where) {
  dbg_tls()->destroy_site = where;
}

static int dbg_all_poison(const unsigned char *b, int64_t n) {
  int64_t i;
  for (i = 0; i < n; i++)
    if (b[i] != CVN_DBG_POISON)
      return 0;
  return 1;
}

void cvn_dbg_destroy_begin(void *p, int64_t size, const char *type_name) {
  const char *tn = type_name != NULL ? type_name : "?";
  const char *now = dbg_tls()->destroy_site != NULL ? dbg_tls()->destroy_site : "?";
  dbg_destroy_slot *prev;
  int poisonous;
  int64_t n;
  if (p == NULL || size <= 0)
    return;
  /* Только начало объекта: конструкторы обнуляют поля, но не обязаны
     затирать выравнивающие промежутки в конце структуры. */
  n = size < 8 ? size : 8;
  poisonous = dbg_all_poison((const unsigned char *)p, n);
  dbg_lock();
  prev = dbg_reg_find_locked(p, NULL);
  if (prev != NULL && poisonous &&
      prev->type_name != NULL && strcmp(prev->type_name, tn) == 0) {
    const char *first =
        prev->destroy_where != NULL ? prev->destroy_where : "?";
    dbg_unlock();
    cvn_alloc_fatalf(
        "destroy of %s twice\n"
        "  first destroy at %s\n"
        "  second destroy at %s\n"
        "  ptr=%p",
        tn, first, now, p);
    return;
  }
  if (prev == NULL && poisonous) {
    /* Память отравлена, но записи нет: реестр был сброшен или destroy вызван
       до появления отметки. Место первого вызова неизвестно. */
    dbg_unlock();
    cvn_alloc_fatalf(
        "destroy of %s twice\n"
        "  second destroy at %s\n"
        "  ptr=%p",
        tn, now, p);
    return;
  }
  /* Новая жизнь по тому же адресу (другой тип или память перезаписана) —
     заменяем отметку. */
  dbg_reg_insert_locked(p, tn, now);
  dbg_unlock();
}

void cvn_dbg_destroy_end(void *p, int64_t size, const char *type_name) {
  (void)type_name;
  if (p == NULL || size <= 0)
    return;
  memset(p, CVN_DBG_POISON, (size_t)size);
}

/* Машинный отчёт об утечках (схема cvn-leak-1): тот же список живых блоков,
   что и текстовый отчёт, но агрегированный по паре (тип, сайт аллокации).
   Включается переменной окружения CVN_DEBUG_LEAK_JSON=1; файл пишется в
   CVN_REPORT_DIR (по умолчанию build/) как cvn-leak.json. Вызывать под
   dbg_lock: функция читает списки s->live без блокировки. */
static int dbg_leak_json_enabled(void) {
  const char *env = getenv("CVN_DEBUG_LEAK_JSON");
  return env != NULL &&
         (strcmp(env, "1") == 0 || strcmp(env, "true") == 0);
}

static void dbg_json_str(FILE *f, const char *s) {
  const unsigned char *p = (const unsigned char *)(s != NULL ? s : "?");
  fputc('"', f);
  for (; *p != 0; p++) {
    unsigned char c = *p;
    if (c == '"' || c == '\\') {
      fputc('\\', f);
      fputc((int)c, f);
    } else if (c == '\n') {
      fputs("\\n", f);
    } else if (c == '\r') {
      fputs("\\r", f);
    } else if (c == '\t') {
      fputs("\\t", f);
    } else if (c < 0x20) {
      fprintf(f, "\\u%04x", (unsigned)c);
    } else {
      fputc((int)c, f);
    }
  }
  fputc('"', f);
}

static int dbg_same_site(const dbg_node *a, const dbg_node *b) {
  const char *at = a->tag != NULL ? a->tag : "?";
  const char *bt = b->tag != NULL ? b->tag : "?";
  const char *aw = a->where != NULL ? a->where : "?";
  const char *bw = b->where != NULL ? b->where : "?";
  return strcmp(at, bt) == 0 && strcmp(aw, bw) == 0;
}

static void dbg_write_leak_json(dbg_state **states, int nstates) {
  char path[1024];
  const char *dir;
  FILE *f;
  int64_t blocks = 0;
  int64_t bytes = 0;
  int first = 1;
  int i, j;
  if (!dbg_leak_json_enabled())
    return;
  dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  cvn_report_archive_artifact("cvn-leak.json", "cvn-leak-1", "leak");
  snprintf(path, sizeof path, "%s/cvn-leak.json", dir);
  f = fopen(path, "wb");
  if (f == NULL) {
#ifdef _WIN32
    (void)_mkdir(dir);
#else
    (void)mkdir(dir, 0755);
#endif
    f = fopen(path, "wb");
  }
  if (f == NULL) {
    snprintf(path, sizeof path, "cvn-leak.json");
    f = fopen(path, "wb");
  }
  if (f == NULL) {
    fprintf(stderr, "[debug allocator] cannot write leak JSON\n");
    fflush(stderr);
    return;
  }
  for (i = 0; i < nstates; i++) {
    dbg_node *cur;
    if (!dbg_state_ok(states[i]))
      continue;
    for (cur = states[i]->live; cur != NULL; cur = cur->next) {
      blocks++;
      bytes += cur->size;
    }
  }
  if (blocks > 0)
    g_leak_json_nonzero = 1;
  fprintf(f,
          "{\n  \"schema\": \"cvn-leak-1\",\n  \"blocks\": %lld,\n"
          "  \"bytes\": %lld,\n  \"sites\": [",
          (long long)blocks, (long long)bytes);
  for (i = 0; i < nstates; i++) {
    dbg_node *cur;
    if (!dbg_state_ok(states[i]))
      continue;
    for (cur = states[i]->live; cur != NULL; cur = cur->next) {
      int earlier = 0;
      int64_t cnt = 0;
      int64_t sum = 0;
      for (j = 0; j <= i && !earlier; j++) {
        dbg_node *scan;
        if (!dbg_state_ok(states[j]))
          continue;
        for (scan = states[j]->live; scan != NULL; scan = scan->next) {
          if (j == i && scan == cur)
            break;
          if (dbg_same_site(scan, cur)) {
            earlier = 1;
            break;
          }
        }
      }
      if (earlier)
        continue;
      for (j = 0; j < nstates; j++) {
        dbg_node *scan;
        if (!dbg_state_ok(states[j]))
          continue;
        for (scan = states[j]->live; scan != NULL; scan = scan->next)
          if (dbg_same_site(scan, cur)) {
            cnt++;
            sum += scan->size;
          }
      }
      fprintf(f, "%s\n    { \"tag\": ", first ? "" : ",");
      dbg_json_str(f, cur->tag);
      fputs(", \"where\": ", f);
      dbg_json_str(f, cur->where);
      fprintf(f, ", \"count\": %lld, \"bytes\": %lld }", (long long)cnt,
              (long long)sum);
      first = 0;
    }
  }
  if (!first)
    fputs("\n  ", f);
  fputs("]", f);
  if (g_destroy_reg_evictions > 0)
    fprintf(f, ",\n  \"truncated\": { \"destroyedRegistry\": %lld }",
            (long long)g_destroy_reg_evictions);
  fputs("\n}\n", f);
  fclose(f);
  fprintf(stderr, "[debug allocator] leak JSON: %s\n", path);
  fflush(stderr);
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
  {
    dbg_state *one[1];
    one[0] = s;
    dbg_write_leak_json(one, 1);
  }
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
  int64_t total_leaked = 0;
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
  if (g_destroy_reg_evictions > 0)
    fprintf(stderr,
            "[debug allocator] destroy registry: %lld eviction(s) "
            "(%u slot(s) in use)\n",
            (long long)g_destroy_reg_evictions,
            (unsigned)g_destroy_reg_used);
  for (s = g_dbg_states; s != NULL; s = s->next_global) {
    int64_t n;
    if (!dbg_state_ok(s))
      continue;
    n = dbg_report_state(s);
    if (n > 0) {
      leaked = 1;
      total_leaked += n;
      if (s->fail_on_leak)
        state_fail = 1;
    }
  }
  {
    dbg_state *all[128];
    int nall = 0;
    int64_t live_all = 0;
    for (s = g_dbg_states; s != NULL && nall < 128; s = s->next_global) {
      dbg_node *cur;
      all[nall++] = s;
      if (dbg_state_ok(s))
        for (cur = s->live; cur != NULL; cur = cur->next)
          live_all++;
    }
    /* Не затирать уже записанный непустой отчёт нулём: утечки могли быть
       отчитаны при destroy отдельного аллокатора (например, defer d.destroy()). */
    if (!(live_all == 0 && g_leak_json_nonzero))
      dbg_write_leak_json(all, nall);
  }
  dbg_unlock();
  if (!leaked)
    return;
  do_fail = (forced >= 0) ? forced : (state_fail || g_fail_on_leak_default);
  if (do_fail) {
    char msg[96];
    snprintf(msg, sizeof msg, "leaked %lld block(s)",
             (long long)total_leaked);
    (void)cvn_report_write("leak", 3, msg, "", NULL);
    fflush(stderr);
    _Exit(3);
  }
  fprintf(stderr,
          "[debug allocator] leak check: report-only; set "
          "CVN_DEBUG_FAIL_ON_LEAK=1 or build with --leak-check=fail "
          "to exit 3\n");
  fflush(stderr);
}

void cvn_alloc_limit(cvn_allocator a, int64_t bytes) {
  dbg_state *s = (dbg_state *)a.state;
  if (!dbg_state_ok(s))
    return;
  dbg_lock();
  s->limit = bytes > 0 ? bytes : 0;
  dbg_unlock();
}

void cvn_debug_fail_on_leak(cvn_allocator a) {
  int64_t n = cvn_debug_report(a);
  if (n > 0) {
    char msg[96];
    snprintf(msg, sizeof msg, "leaked %lld block(s)", (long long)n);
    fprintf(stderr, "allocator error: %s\n", msg);
    fflush(stderr);
    (void)cvn_report_write("leak", 3, msg, "", NULL);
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
  if (s->live != NULL) {
    dbg_state *one[1];
    (void)dbg_report_state(s);
    one[0] = s;
    dbg_write_leak_json(one, 1);
  }
  link = &g_dbg_states;
  while (*link != NULL) {
    if (*link == s) {
      *link = s->next_global;
      break;
    }
    link = &(*link)->next_global;
  }
  /* Карантин: вернуть удерживаемые блоки backing-аллокатору (узлы freed-list
     освобождаются ниже общим циклом). */
  cur = s->quar_head;
  while (cur != NULL) {
    dbg_node *qnext = cur->qnext;
    if (cur->qbase != NULL && s->backing.vtable != NULL &&
        s->backing.vtable->free != NULL)
      s->backing.vtable->free(s->backing.state, cur->qbase, cur->qtotal);
    cur->qbase = NULL;
    cur->qtotal = 0;
    cur->qnext = NULL;
    cur = qnext;
  }
  s->quar_head = NULL;
  s->quar_tail = NULL;
  s->quar_count = 0;
  s->quar_bytes = 0;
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