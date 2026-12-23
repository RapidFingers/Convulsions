/* trackingAllocator: обёртка над аллокатором, считающая живые блоки и байты,
 * суммарный трафик, пик и сайты аллокаций (метки cvn_alloc_tagged).
 *
 * Живые блоки/байты дают ответ «сколько сейчас занято», total_bytes — трафик
 * за всё время, peak_bytes — водяной знак. Для arena/fixed, где free — no-op,
 * live_bytes не убывает: это видно как «живых = трафик» и означает, что
 * область не сбрасывали (arenaReset/destroy), а не отдельную утечку.
 */
#include "cvnrt_alloc_internal.h"
#include "cvnrt_ctl.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CVN_TRACK_MAGIC 0x54524B31u
#define CVN_TRACK_SITES 16

typedef struct {
  const char *where;
  const char *tag;
  int64_t count;
  int64_t bytes;
} track_site;

typedef struct track_state_s {
  uint32_t magic;
  cvn_allocator backing;
  char label[64];
  int64_t live_blocks;
  int64_t live_bytes;
  int64_t total_bytes;
  int64_t peak_bytes;
  int64_t allocs;
  int64_t frees;
  int64_t site_drops;
  int site_count;
  track_site sites[CVN_TRACK_SITES];
  struct track_state_s *next_global;
} track_state;

static track_state *track_state_ok(void *st);

static void track_visit(void *st, int mode, FILE *f, int *first,
                        cvn_mem_totals *totals) {
  track_state *s = track_state_ok(st);
  if (s == NULL)
    return;
  if (mode == 0) {
    if (totals != NULL) {
      totals->liveBlocks += (unsigned long long)s->live_blocks;
      totals->liveBytes += (unsigned long long)s->live_bytes;
      totals->peakBytes += (unsigned long long)s->peak_bytes;
      totals->totalBytes += (unsigned long long)s->total_bytes;
    }
    return;
  }
  if (f != NULL) {
    fputs(*first ? "\n    " : ",\n    ", f);
    fputs("{ \"label\": ", f);
    cvn_ctl_json_str(f, s->label);
    fprintf(f,
            ", \"liveBlocks\": %lld, \"liveBytes\": %lld, "
            "\"peakBytes\": %lld, \"totalBytes\": %lld, \"allocs\": %lld, "
            "\"frees\": %lld",
            (long long)s->live_blocks, (long long)s->live_bytes,
            (long long)s->peak_bytes, (long long)s->total_bytes,
            (long long)s->allocs, (long long)s->frees);
    if (s->site_drops > 0)
      fprintf(f, ", \"truncatedSites\": %lld", (long long)s->site_drops);
    fputs(" }", f);
    *first = 0;
  }
}

typedef struct cvn_track_tls {
  const char *tag;
  const char *where;
} cvn_track_tls;

static cvn_track_tls *track_tls(void) {
#ifdef _WIN32
  return (cvn_track_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_TRACK,
                                        sizeof(cvn_track_tls));
#else
  static _Thread_local cvn_track_tls t;
  return &t;
#endif
}

static track_state *track_state_ok(void *st) {
  track_state *s = (track_state *)st;
  if (s == NULL || s->magic != CVN_TRACK_MAGIC)
    return NULL;
  return s;
}

static void track_note_site(track_state *s, const char *where,
                            const char *tag, int64_t bytes) {
  int i;
  if (where == NULL)
    return;
  for (i = 0; i < s->site_count; i++) {
    if (s->sites[i].where == where ||
        (s->sites[i].where != NULL && strcmp(s->sites[i].where, where) == 0)) {
      s->sites[i].count++;
      s->sites[i].bytes += bytes;
      return;
    }
  }
  if (s->site_count < CVN_TRACK_SITES) {
    s->sites[s->site_count].where = where;
    s->sites[s->site_count].tag = tag;
    s->sites[s->site_count].count = 1;
    s->sites[s->site_count].bytes = bytes;
    s->site_count++;
  } else {
    s->site_drops++;
  }
}

static void *track_alloc(void *st, size_t size, size_t align) {
  track_state *s = track_state_ok(st);
  void *p;
  if (s == NULL || s->backing.vtable == NULL ||
      s->backing.vtable->alloc == NULL)
    return NULL;
  p = s->backing.vtable->alloc(s->backing.state, size, align);
  if (p == NULL)
    return NULL;
  s->live_blocks++;
  s->live_bytes += (int64_t)size;
  s->total_bytes += (int64_t)size;
  s->allocs++;
  if (s->live_bytes > s->peak_bytes)
    s->peak_bytes = s->live_bytes;
  {
    cvn_track_tls *tls = track_tls();
    track_note_site(s, tls->where, tls->tag, (int64_t)size);
  }
  return p;
}

static void *track_realloc(void *st, void *oldp, size_t old_size,
                           size_t new_size, size_t align) {
  track_state *s = track_state_ok(st);
  void *p;
  if (s == NULL)
    return NULL;
  if (oldp == NULL)
    return track_alloc(st, new_size, align);
  if (s->backing.vtable == NULL || s->backing.vtable->realloc == NULL)
    return NULL;
  p = s->backing.vtable->realloc(s->backing.state, oldp, old_size, new_size,
                                 align);
  if (p == NULL)
    return NULL;
  s->live_bytes -= (int64_t)old_size;
  s->live_bytes += (int64_t)new_size;
  s->total_bytes += (int64_t)new_size;
  s->allocs++;
  if (s->live_bytes > s->peak_bytes)
    s->peak_bytes = s->live_bytes;
  {
    cvn_track_tls *tls = track_tls();
    track_note_site(s, tls->where, tls->tag, (int64_t)new_size);
  }
  return p;
}

static void track_free(void *st, void *p, size_t size) {
  track_state *s = track_state_ok(st);
  if (s == NULL)
    return;
  if (s->backing.vtable != NULL && s->backing.vtable->free != NULL)
    s->backing.vtable->free(s->backing.state, p, size);
  if (p == NULL)
    return;
  s->live_blocks--;
  s->live_bytes -= (int64_t)size;
  if (s->live_bytes < 0)
    s->live_bytes = 0;
  s->frees++;
}

static void track_destroy(void *st) {
  track_state *s = track_state_ok(st);
  if (s != NULL) {
    cvn_ctl_unregister_allocator(CVN_CTL_REG_TRACKING, st);
    s->magic = 0;
    free(s);
  }
}

static void track_tag(void *st, const char *tag, const char *where) {
  track_state *s = (track_state *)st;
  cvn_track_tls *tls = track_tls();
  tls->tag = tag;
  tls->where = where;
  if (s != NULL && s->magic == CVN_TRACK_MAGIC &&
      s->backing.vtable != NULL && s->backing.vtable->tag != NULL)
    s->backing.vtable->tag(s->backing.state, tag, where);
}

static const cvn_allocator_vtable track_vtable = {
    2u, 0u, "trackingAllocator", track_alloc, track_realloc, track_free,
    track_destroy, track_tag};

cvn_allocator cvn_tracking_allocator(cvn_allocator backing, cvn_string label) {
  track_state *s;
  cvn_allocator a;
  size_t n;
  s = (track_state *)calloc(1, sizeof *s);
  if (s == NULL)
    return cvn_null_allocator();
  s->magic = CVN_TRACK_MAGIC;
  s->backing = backing;
  n = (label.ptr != NULL && label.len > 0) ? (size_t)label.len : 0;
  if (n > sizeof s->label - 1)
    n = sizeof s->label - 1;
  if (n > 0)
    memcpy(s->label, label.ptr, n);
  s->label[n] = '\0';
  a.vtable = &track_vtable;
  a.state = s;
  cvn_ctl_register_allocator(CVN_CTL_REG_TRACKING, s, track_visit);
  return a;
}

int64_t cvn_tracking_live_blocks(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  return s != NULL ? s->live_blocks : 0;
}

int64_t cvn_tracking_live_bytes(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  return s != NULL ? s->live_bytes : 0;
}

int64_t cvn_tracking_total_bytes(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  return s != NULL ? s->total_bytes : 0;
}

int64_t cvn_tracking_peak_bytes(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  return s != NULL ? s->peak_bytes : 0;
}

const char *cvn_tracking_label(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  return s != NULL ? s->label : "";
}

void cvn_tracking_report(cvn_allocator a) {
  track_state *s = track_state_ok(a.state);
  int order[CVN_TRACK_SITES];
  int i, j, n;
  if (s == NULL)
    return;
  fprintf(stderr,
          "[tracking allocator] label=%s live_blocks=%lld live_bytes=%lld "
          "total_bytes=%lld peak_bytes=%lld allocs=%lld frees=%lld\n",
          s->label, (long long)s->live_blocks, (long long)s->live_bytes,
          (long long)s->total_bytes, (long long)s->peak_bytes,
          (long long)s->allocs, (long long)s->frees);
  n = s->site_count;
  for (i = 0; i < n; i++)
    order[i] = i;
  for (i = 0; i < n; i++)
    for (j = i + 1; j < n; j++)
      if (s->sites[order[j]].bytes > s->sites[order[i]].bytes) {
        int t = order[i];
        order[i] = order[j];
        order[j] = t;
      }
  for (i = 0; i < n; i++) {
    const track_site *site = &s->sites[order[i]];
    fprintf(stderr, "  site %lld byte(s) x%lld: %s (%s)\n",
            (long long)site->bytes, (long long)site->count,
            site->where != NULL ? site->where : "?",
            site->tag != NULL ? site->tag : "?");
  }
  fflush(stderr);
}
