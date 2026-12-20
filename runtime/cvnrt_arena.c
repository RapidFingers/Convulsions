/* arenaAllocator. */
#include "cvnrt_alloc_internal.h"
#include "cvnrt_ctl.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------- arena --- */

typedef struct arena_chunk {
  struct arena_chunk *next;
  char *data;
  int64_t cap;
  int64_t used;
} arena_chunk;

typedef struct arena_state_s {
  uint32_t magic;
  cvn_allocator backing;
  int64_t chunk_size;
  arena_chunk *head;
  int owner_pool; /* домен создания: arena не потокобезопасен */
  /* Трафик области: запрошенные байты и число выделений всего и с последнего
     reset. arenaFree — no-op, поэтому «живых» блоков арена не знает; трафик
     отвечает на вопрос «сколько область потребила», а не «сколько утекло». */
  int64_t traffic_bytes;
  int64_t alloc_count;
  int64_t traffic_since_reset;
  int64_t allocs_since_reset;
  struct arena_state_s *next_global;
} arena_state;

static void arena_visit(void *st, int mode, FILE *f, int *first,
                        cvn_mem_totals *totals) {
  arena_state *s = (arena_state *)st;
  int chunks = 0;
  int64_t used = 0;
  arena_chunk *c;
  if (s == NULL || s->magic != CVN_ARENA_MAGIC)
    return;
  if (mode == 0) {
    (void)totals;
    return;
  }
  for (c = s->head; c != NULL; c = c->next) {
    chunks++;
    used += c->used;
  }
  if (f != NULL) {
    fputs(*first ? "\n    " : ",\n    ", f);
    fputs("{ \"label\": ", f);
    cvn_ctl_json_str(f, cvn_ctl_phase());
    fprintf(f,
            ", \"chunks\": %d, \"usedBytes\": %lld, \"traffic\": %lld, "
            "\"allocs\": %lld, \"sinceReset\": %lld, "
            "\"allocsSinceReset\": %lld }",
            chunks, (long long)used, (long long)s->traffic_bytes,
            (long long)s->alloc_count, (long long)s->traffic_since_reset,
            (long long)s->allocs_since_reset);
    *first = 0;
  }
}

static int arena_stats_enabled(void) {
  const char *env = getenv("CVN_ARENA_STATS");
  return env != NULL && (strcmp(env, "1") == 0 || strcmp(env, "true") == 0);
}

static void arena_stats_report(const char *event, const arena_state *s) {
  int not_reset;
  if (!arena_stats_enabled())
    return;
  not_reset = s->traffic_since_reset > 0 && strcmp(event, "destroy") == 0;
  fprintf(stderr,
          "[arena] %s: traffic=%lld byte(s), allocs=%lld, "
          "since_reset=%lld byte(s)%s\n",
          event, (long long)s->traffic_bytes, (long long)s->alloc_count,
          (long long)s->traffic_since_reset,
          not_reset ? " (not reset)" : "");
  fflush(stderr);
}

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
  cvn_alloc_pool_check(s->owner_pool, "arenaAllocator");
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
  s->traffic_bytes += need;
  s->alloc_count++;
  s->traffic_since_reset += need;
  s->allocs_since_reset++;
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

static void arena_destroy_state(void *st) {
  arena_state *s = (arena_state *)st;
  if (s != NULL && s->magic == CVN_ARENA_MAGIC) {
    arena_stats_report("destroy", s);
    cvn_ctl_unregister_allocator(CVN_CTL_REG_ARENA, st);
    arena_free_chunks(s);
    s->magic = 0;
    free(s);
  }
}

static const cvn_allocator_vtable arena_vtable = {
    2u, 0u, "arenaAllocator", arena_alloc, arena_realloc, arena_free,
    arena_destroy_state, NULL};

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
  s->owner_pool = cvn_alloc_pool_now();
  s->traffic_bytes = 0;
  s->alloc_count = 0;
  s->traffic_since_reset = 0;
  s->allocs_since_reset = 0;
  a.vtable = &arena_vtable;
  a.state = s;
  cvn_ctl_register_allocator(CVN_CTL_REG_ARENA, s, arena_visit);
  return a;
}

void cvn_arena_reset(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  if (s != NULL && s->magic == CVN_ARENA_MAGIC) {
    cvn_alloc_pool_check(s->owner_pool, "arenaAllocator");
    arena_stats_report("reset", s);
    s->traffic_since_reset = 0;
    s->allocs_since_reset = 0;
    arena_free_chunks(s);
  }
}

int64_t cvn_arena_traffic(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  return s != NULL && s->magic == CVN_ARENA_MAGIC ? s->traffic_bytes : 0;
}

int64_t cvn_arena_alloc_count(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  return s != NULL && s->magic == CVN_ARENA_MAGIC ? s->alloc_count : 0;
}

int64_t cvn_arena_traffic_since_reset(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  return s != NULL && s->magic == CVN_ARENA_MAGIC
             ? s->traffic_since_reset
             : 0;
}

void cvn_arena_destroy(cvn_allocator a) {
  arena_state *s = (arena_state *)a.state;
  if (s != NULL && s->magic == CVN_ARENA_MAGIC)
    cvn_alloc_pool_check(s->owner_pool, "arenaAllocator");
  arena_destroy_state(a.state);
}