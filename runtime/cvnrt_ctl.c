/* Контур онлайн-наблюдения (CVN_SNAPSHOT_ENABLE=1): нить-наблюдатель,
 * файл-триггер cvnctl.json, PID-файл cvn-pid.txt, сигналы POSIX и
 * программный API core/diag.
 *
 * Файл-триггер — основной канал: одинаков на Windows и POSIX; процесс раз в
 * 200 мс проверяет CVN_REPORT_DIR на cvnctl.json, атомарно переименовывает его
 * в cvnctl.done и выполняет команду. Сериализация — только в нити-наблюдателе,
 * обработчик сигнала лишь ставит флаг (async-signal-safe, как в cvnrt_report.c).
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_ctl.h"
#include "cvnrt_report.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <direct.h>
#include <io.h>
#include <process.h>
#include <windows.h>
#else
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#endif

static char g_phase[96] = "";

const char *cvn_ctl_phase(void) { return g_phase; }

void cvn_ctl_json_str(FILE *f, const char *s) {
  const unsigned char *p = (const unsigned char *)(s != NULL ? s : "");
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

void cvn_ctl_sanitize_label(const char *in, char *out, size_t cap) {
  size_t n = 0;
  const char *p;
  if (out == NULL || cap == 0)
    return;
  if (in == NULL)
    in = "";
  for (p = in; *p != '\0' && n + 1 < cap; p++) {
    unsigned char c = (unsigned char)*p;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.')
      out[n++] = (char)c;
    else
      out[n++] = '_';
  }
  out[n] = '\0';
}

static void ctl_report_dir(char *out, size_t cap) {
  const char *dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  snprintf(out, cap, "%s", dir);
#ifdef _WIN32
  (void)_mkdir(out);
#else
  (void)mkdir(out, 0755);
#endif
}

void cvn_ctl_report_path(char *out, size_t cap, const char *name) {
  char dir[512];
  ctl_report_dir(dir, sizeof dir);
  snprintf(out, cap, "%s/%s", dir, name);
}

int cvn_ctl_atomic_replace(const char *tmp, const char *dst) {
#ifdef _WIN32
  return MoveFileExA(tmp, dst, MOVEFILE_REPLACE_EXISTING) ? 0 : -1;
#else
  return rename(tmp, dst);
#endif
}

static int ctl_truthy(const char *v) {
  if (v == NULL || v[0] == '\0')
    return 0;
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0 || strcmp(v, "off") == 0)
    return 0;
  return 1;
}

/* -------- реестр аллокаторов (tracking/arena): фиксированная таблица -------- */

#define CVN_CTL_REG_MAX 256

typedef struct {
  int kind;
  void *state;
  cvn_ctl_reg_visit_fn visit;
} ctl_reg_ent;

static ctl_reg_ent g_reg[CVN_CTL_REG_MAX];
static int g_reg_n = 0;
static atomic_flag g_reg_lock = ATOMIC_FLAG_INIT;

void cvn_ctl_register_allocator(int kind, void *state,
                                cvn_ctl_reg_visit_fn visit) {
  int i;
  if (state == NULL || visit == NULL)
    return;
  while (atomic_flag_test_and_set_explicit(&g_reg_lock,
                                           memory_order_acquire)) {
  }
  for (i = 0; i < g_reg_n; i++) {
    if (g_reg[i].kind == kind && g_reg[i].state == state) {
      g_reg[i].visit = visit;
      atomic_flag_clear_explicit(&g_reg_lock, memory_order_release);
      return;
    }
  }
  if (g_reg_n < CVN_CTL_REG_MAX) {
    g_reg[g_reg_n].kind = kind;
    g_reg[g_reg_n].state = state;
    g_reg[g_reg_n].visit = visit;
    g_reg_n++;
  }
  atomic_flag_clear_explicit(&g_reg_lock, memory_order_release);
}

void cvn_ctl_unregister_allocator(int kind, void *state) {
  int i;
  while (atomic_flag_test_and_set_explicit(&g_reg_lock,
                                           memory_order_acquire)) {
  }
  for (i = 0; i < g_reg_n; i++) {
    if (g_reg[i].kind == kind && g_reg[i].state == state) {
      g_reg[i] = g_reg[g_reg_n - 1];
      g_reg_n--;
      break;
    }
  }
  atomic_flag_clear_explicit(&g_reg_lock, memory_order_release);
}

int cvn_ctl_registry_count(int kind) {
  int i, n = 0;
  while (atomic_flag_test_and_set_explicit(&g_reg_lock,
                                           memory_order_acquire)) {
  }
  for (i = 0; i < g_reg_n; i++)
    if (g_reg[i].kind == kind)
      n++;
  atomic_flag_clear_explicit(&g_reg_lock, memory_order_release);
  return n;
}

void cvn_ctl_visit_allocators(int kind, cvn_ctl_reg_visit_fn visit, int mode,
                              FILE *f, int *first, cvn_mem_totals *totals) {
  (void)visit;
  int i;
  for (i = 0; i < g_reg_n; i++) {
    if (g_reg[i].kind == kind && g_reg[i].visit != NULL)
      g_reg[i].visit(g_reg[i].state, mode, f, first, totals);
  }
}

/* --------------------------------------------------------------- время ---- */

static void ctl_iso_utc(char *out, size_t cap) {
  time_t t = time(NULL);
  struct tm g;
#ifdef _WIN32
  if (gmtime_s(&g, &t) != 0) {
    snprintf(out, cap, "1970-01-01T00:00:00Z");
    return;
  }
#else
  if (gmtime_r(&t, &g) == NULL) {
    snprintf(out, cap, "1970-01-01T00:00:00Z");
    return;
  }
#endif
  snprintf(out, cap, "%04d-%02d-%02dT%02d:%02d:%02dZ", g.tm_year + 1900,
           g.tm_mon + 1, g.tm_mday, g.tm_hour, g.tm_min, g.tm_sec);
}

static void ctl_sleep_ms(int ms) {
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  struct timespec ts;
  ts.tv_sec = ms / 1000;
  ts.tv_nsec = (long)(ms % 1000) * 1000000L;
  (void)nanosleep(&ts, NULL);
#endif
}

#ifdef _WIN32
typedef struct ctl_process_memory_counters {
  DWORD cb;
  DWORD PageFaultCount;
  SIZE_T PeakWorkingSetSize;
  SIZE_T WorkingSetSize;
  SIZE_T QuotaPeakPagedPoolUsage;
  SIZE_T QuotaPagedPoolUsage;
  SIZE_T QuotaPeakNonPagedPoolUsage;
  SIZE_T QuotaNonPagedPoolUsage;
  SIZE_T PagefileUsage;
  SIZE_T PeakPagefileUsage;
} ctl_process_memory_counters;
#endif

static unsigned long long ctl_rss_bytes(void) {
#ifdef _WIN32
  typedef BOOL(WINAPI * get_pmc_fn)(HANDLE, ctl_process_memory_counters *,
                                    DWORD);
  ctl_process_memory_counters pmc;
  get_pmc_fn fn;
  HMODULE psapi;
  memset(&pmc, 0, sizeof pmc);
  pmc.cb = (DWORD)sizeof pmc;
  fn = (get_pmc_fn)(void *)GetProcAddress(
      GetModuleHandleA("kernel32.dll"), "K32GetProcessMemoryInfo");
  if (fn == NULL) {
    psapi = GetModuleHandleA("psapi.dll");
    if (psapi == NULL)
      psapi = LoadLibraryA("psapi.dll");
    if (psapi != NULL)
      fn = (get_pmc_fn)(void *)GetProcAddress(psapi, "GetProcessMemoryInfo");
  }
  if (fn != NULL && fn(GetCurrentProcess(), &pmc, (DWORD)sizeof pmc))
    return (unsigned long long)pmc.WorkingSetSize;
  return 0;
#else
  FILE *f = fopen("/proc/self/statm", "r");
  unsigned long long size = 0, resident = 0;
  long page = 4096;
  if (f == NULL)
    return 0;
  if (fscanf(f, "%llu %llu", &size, &resident) != 2)
    resident = 0;
  fclose(f);
  return resident * (unsigned long long)page;
#endif
}

static long ctl_pid(void) {
#ifdef _WIN32
  return (long)GetCurrentProcessId();
#else
  return (long)getpid();
#endif
}

/* ---------------------------------------------- снимок памяти cvn-mem-1 ---- */

typedef struct {
  const char *where;
  const char *tag;
  unsigned long long count;
  unsigned long long bytes;
} mem_bucket;

typedef struct {
  const char *tag;
  const char *cls;
  unsigned long long count;
  unsigned long long bytes;
} mem_size_row;

typedef struct {
  mem_bucket *by_site;
  int n_site;
  int cap_site;
  mem_bucket *by_tag;
  int n_tag;
  int cap_tag;
  mem_size_row *by_size;
  int n_size;
  int cap_size;
  int oom;
} mem_agg;

static const char *mem_size_class(unsigned long long sz) {
  if (sz <= 16) return "16";
  if (sz <= 32) return "32";
  if (sz <= 64) return "64";
  if (sz <= 128) return "128";
  if (sz <= 512) return "512";
  if (sz <= 4096) return "4K";
  if (sz <= 65536) return "64K";
  return "64K+";
}

static void mem_add_size(mem_agg *a, const char *tag, unsigned long long sz) {
  int i;
  const char *cls = mem_size_class(sz);
  if (a == NULL)
    return;
  for (i = 0; i < a->n_size; i++) {
    if (strcmp(a->by_size[i].tag, tag) == 0 &&
        strcmp(a->by_size[i].cls, cls) == 0) {
      a->by_size[i].count++;
      a->by_size[i].bytes += sz;
      return;
    }
  }
  if (a->n_size >= a->cap_size) {
    int nc = a->cap_size > 0 ? a->cap_size * 2 : 32;
    mem_size_row *na =
        (mem_size_row *)realloc(a->by_size, (size_t)nc * sizeof *na);
    if (na == NULL)
      return;
    a->by_size = na;
    a->cap_size = nc;
  }
  a->by_size[a->n_size].tag = tag;
  a->by_size[a->n_size].cls = cls;
  a->by_size[a->n_size].count = 1;
  a->by_size[a->n_size].bytes = sz;
  a->n_size++;
}

static unsigned long long ctl_now_ms(void);
#define CTL_DIFF_MAX 4
#define CTL_DIFF_SITES 256
typedef struct {
  const char *where;
  const char *tag;
  unsigned long long count;
  unsigned long long bytes;
} ctl_diff_site;
typedef struct {
  char label[96];
  int n;
  ctl_diff_site sites[CTL_DIFF_SITES];
  unsigned long long ts_ms;
} ctl_prev_snap;
static ctl_prev_snap g_prev[CTL_DIFF_MAX];
static int g_prev_n = 0;

static void ctl_auto_diff(const char *slabel, mem_agg *agg) {
  int k, i, j, found = -1;
  unsigned long long now = ctl_now_ms(), elapsed;
  FILE *f;
  char path[1024], tmppath[1040];
  int wrote = 0;
  if (!ctl_truthy(getenv("CVN_SNAPSHOT_DIFF")) || slabel == NULL ||
      slabel[0] == '\0' || agg == NULL)
    return;
  for (k = 0; k < g_prev_n; k++) {
    if (strcmp(g_prev[k].label, slabel) == 0) {
      found = k;
      break;
    }
  }
  if (found < 0) {
    if (g_prev_n >= CTL_DIFF_MAX)
      return;
    found = g_prev_n++;
    memset(&g_prev[found], 0, sizeof g_prev[found]);
    snprintf(g_prev[found].label, sizeof g_prev[found].label, "%s", slabel);
    for (i = 0; i < agg->n_site && i < CTL_DIFF_SITES; i++) {
      g_prev[found].sites[i].where = agg->by_site[i].where;
      g_prev[found].sites[i].tag = agg->by_site[i].tag;
      g_prev[found].sites[i].count = agg->by_site[i].count;
      g_prev[found].sites[i].bytes = agg->by_site[i].bytes;
    }
    g_prev[found].n = i;
    g_prev[found].ts_ms = now;
    return;
  }
  elapsed = now > g_prev[found].ts_ms ? (now - g_prev[found].ts_ms) / 1000ULL
                                      : 0;
  {
    char diffname[192];
    snprintf(diffname, sizeof diffname, "cvn-mem-diff-1.%s.json", slabel);
    cvn_ctl_report_path(path, sizeof path, diffname);
  }
  snprintf(tmppath, sizeof tmppath, "%s.tmp", path);
  f = fopen(tmppath, "wb");
  if (f == NULL)
    return;
  fputs("{\n  \"schema\": \"cvn-mem-diff-1\",\n  \"a\": ", f);
  cvn_ctl_json_str(f, slabel);
  fputs(",\n  \"b\": ", f);
  cvn_ctl_json_str(f, slabel);
  fprintf(f, ",\n  \"elapsedSec\": %llu,\n  \"growth\": [", elapsed);
  for (i = 0; i < agg->n_site && wrote < 100; i++) {
    long long dc;
    long long db;
    const ctl_diff_site *p = NULL;
    for (j = 0; j < g_prev[found].n; j++) {
      if (strcmp(g_prev[found].sites[j].where, agg->by_site[i].where) == 0 &&
          strcmp(g_prev[found].sites[j].tag, agg->by_site[i].tag) == 0) {
        p = &g_prev[found].sites[j];
        break;
      }
    }
    dc = (long long)agg->by_site[i].count - (p != NULL ? (long long)p->count : 0);
    db = (long long)agg->by_site[i].bytes - (long long)(p != NULL ? p->bytes : 0);
    if (dc <= 0 && db <= 0)
      continue;
    fputs(wrote > 0 ? ",\n    { \"where\": " : "\n    { \"where\": ", f);
    cvn_ctl_json_str(f, agg->by_site[i].where);
    fputs(", \"tag\": ", f);
    cvn_ctl_json_str(f, agg->by_site[i].tag);
    fprintf(f,
            ", \"deltaCount\": %lld, \"deltaBytes\": %lld, "
            "\"bytesPerSec\": %lld }",
            dc, db, elapsed > 0 ? db / (long long)elapsed : 0);
    wrote++;
  }
  if (wrote > 0)
    fputs("\n  ", f);
  fputs("]\n}\n", f);
  fclose(f);
  if (cvn_ctl_atomic_replace(tmppath, path) != 0)
    remove(tmppath);
  for (i = 0; i < agg->n_site && i < CTL_DIFF_SITES; i++) {
    g_prev[found].sites[i].where = agg->by_site[i].where;
    g_prev[found].sites[i].tag = agg->by_site[i].tag;
    g_prev[found].sites[i].count = agg->by_site[i].count;
    g_prev[found].sites[i].bytes = agg->by_site[i].bytes;
  }
  g_prev[found].n = i;
  g_prev[found].ts_ms = now;
}

#define CTL_SERIES_MAX 256
typedef struct {
  unsigned long long tMs;
  unsigned long long liveBytes;
  unsigned long long rssBytes;
} ctl_series_pt;
static ctl_series_pt g_series_pts[CTL_SERIES_MAX];
static int g_series_n = 0;
static int g_series_head = 0;
static int g_series_on = 0;
static unsigned long long g_series_start_ms = 0;

static unsigned long long ctl_now_ms(void) {
#ifdef _WIN32
  return (unsigned long long)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (unsigned long long)ts.tv_sec * 1000ULL +
         (unsigned long long)(ts.tv_nsec / 1000000L);
#endif
}

static void ctl_series_sample(void) {
  cvn_mem_totals t;
  cvn_mem_totals tr;
  ctl_series_pt pt;
  int idx;
  if (!g_series_on)
    return;
  memset(&t, 0, sizeof t);
  memset(&tr, 0, sizeof tr);
  (void)cvn_dbg_live_visit(NULL, NULL, &t);
  cvn_ctl_visit_allocators(CVN_CTL_REG_TRACKING, NULL, 0, NULL, NULL, &tr);
  pt.tMs = ctl_now_ms() - g_series_start_ms;
  pt.liveBytes = t.liveBytes + tr.liveBytes;
  pt.rssBytes = ctl_rss_bytes();
  idx = g_series_head;
  g_series_pts[idx] = pt;
  g_series_head = (g_series_head + 1) % CTL_SERIES_MAX;
  if (g_series_n < CTL_SERIES_MAX)
    g_series_n++;
}

static void ctl_series_write_file(void) {
  char path[1024], tmppath[1040], ts[40];
  FILE *f;
  int i, n, start;
  if (g_series_n == 0)
    return;
  cvn_ctl_report_path(path, sizeof path, "cvn-mem-series-1.json");
  snprintf(tmppath, sizeof tmppath, "%s.tmp", path);
  f = fopen(tmppath, "wb");
  if (f == NULL)
    return;
  ctl_iso_utc(ts, sizeof ts);
  fputs("{\n  \"schema\": \"cvn-mem-series-1\",\n  \"ts\": \"", f);
  fputs(ts, f);
  fputs("\",\n  \"samples\": [", f);
  n = g_series_n;
  start = (g_series_head - n + CTL_SERIES_MAX) % CTL_SERIES_MAX;
  for (i = 0; i < n; i++) {
    ctl_series_pt *p = &g_series_pts[(start + i) % CTL_SERIES_MAX];
    fprintf(f,
            "%s\n    { \"tMs\": %llu, \"liveBytes\": %llu, \"rssBytes\": %llu }",
            i > 0 ? "," : "", p->tMs, p->liveBytes, p->rssBytes);
  }
  if (n > 0)
    fputs("\n  ", f);
  fputs("]\n}\n", f);
  fclose(f);
  if (cvn_ctl_atomic_replace(tmppath, path) != 0)
    remove(tmppath);
}

static void mem_add_bucket(mem_bucket **arr, int *n, int *cap, const char *where,
                           const char *tag, unsigned long long bytes) {
  int i;
  if (*arr == NULL) {
    *cap = 64;
    *arr = (mem_bucket *)calloc((size_t)*cap, sizeof **arr);
    if (*arr == NULL)
      return;
  }
  for (i = 0; i < *n; i++) {
    if (strcmp((*arr)[i].where, where) == 0 && strcmp((*arr)[i].tag, tag) == 0) {
      (*arr)[i].count++;
      (*arr)[i].bytes += bytes;
      return;
    }
  }
  if (*n >= *cap) {
    int nc = *cap * 2;
    mem_bucket *na = (mem_bucket *)realloc(*arr, (size_t)nc * sizeof **arr);
    if (na == NULL)
      return;
    *arr = na;
    *cap = nc;
  }
  (*arr)[*n].where = where;
  (*arr)[*n].tag = tag;
  (*arr)[*n].count = 1;
  (*arr)[*n].bytes = bytes;
  (*n)++;
}

static void mem_add_tag(mem_bucket **arr, int *n, int *cap, const char *tag,
                        unsigned long long bytes) {
  int i;
  if (*arr == NULL) {
    *cap = 32;
    *arr = (mem_bucket *)calloc((size_t)*cap, sizeof **arr);
    if (*arr == NULL)
      return;
  }
  for (i = 0; i < *n; i++) {
    if (strcmp((*arr)[i].tag, tag) == 0) {
      (*arr)[i].count++;
      (*arr)[i].bytes += bytes;
      return;
    }
  }
  if (*n >= *cap) {
    int nc = *cap * 2;
    mem_bucket *na = (mem_bucket *)realloc(*arr, (size_t)nc * sizeof **arr);
    if (na == NULL)
      return;
    *arr = na;
    *cap = nc;
  }
  (*arr)[*n].tag = tag;
  (*arr)[*n].where = "";
  (*arr)[*n].count = 1;
  (*arr)[*n].bytes = bytes;
  (*n)++;
}

struct cs_ctx {
  FILE *f;
  int first;
};

static void mem_callsite_cb(void *ctx, void *const *frames, int n,
                            unsigned long long calls,
                            unsigned long long bytes) {
  struct cs_ctx *c = (struct cs_ctx *)ctx;
  int i;
  fprintf(c->f, "%s\n    { \"calls\": %llu, \"bytes\": %llu, \"frames\": [",
          c->first ? "" : ",", calls, bytes);
  for (i = 0; i < n; i++) {
    const cvn_map_proc *mp = NULL;
    unsigned long long a = (unsigned long long)(uintptr_t)frames[i];
    if (i > 0)
      fputs(", ", c->f);
    if (cvn_report_resolve(a, &mp) && mp != NULL) {
      char site[512];
      snprintf(site, sizeof site, "%s:%d",
               mp->file != NULL ? mp->file : "?", mp->line);
      fputs("{ \"proc\": ", c->f);
      cvn_ctl_json_str(c->f, mp->cname != NULL ? mp->cname : "?");
      fputs(", \"site\": ", c->f);
      cvn_ctl_json_str(c->f, site);
      fputs(" }", c->f);
    } else {
      fprintf(c->f, "{ \"addr\": \"0x%llx\" }", a);
    }
  }
  fputs("] }", c->f);
  c->first = 0;
}

struct live_ctx {
  mem_agg *agg;
  FILE *full;
  int full_max;
  int full_n;
  int full_first;
  int full_dropped;
};

static void mem_live_cb(void *ctx, const void *addr, unsigned long long size,
                        const char *tag, const char *where) {
  struct live_ctx *lc = (struct live_ctx *)ctx;
  if (lc == NULL)
    return;
  if (lc->agg != NULL) {
    mem_add_bucket(&lc->agg->by_site, &lc->agg->n_site, &lc->agg->cap_site,
                   where, tag, size);
    mem_add_tag(&lc->agg->by_tag, &lc->agg->n_tag, &lc->agg->cap_tag, tag,
                size);
    mem_add_size(lc->agg, tag, size);
  }
  if (lc->full != NULL) {
    if (lc->full_n < lc->full_max) {
      fprintf(lc->full, "%s\n    { \"addr\": \"%p\", \"size\": %llu, \"tag\": ",
              lc->full_first ? "" : ",",
              (const void *)addr, size);
      cvn_ctl_json_str(lc->full, tag);
      fputs(", \"where\": ", lc->full);
      cvn_ctl_json_str(lc->full, where);
      fputs(" }", lc->full);
      lc->full_first = 0;
      lc->full_n++;
    } else {
      lc->full_dropped++;
    }
  }
}

#define CTL_BLOCKS_MAX_DEFAULT 10000
#define CTL_ARTIFACT_KEEP_DEFAULT 10000

static int g_legacy_max_warned = 0;

static void ctl_warn_legacy_max(void) {
  if (!g_legacy_max_warned) {
    g_legacy_max_warned = 1;
    fprintf(stderr,
            "[cvn-ctl] CVN_SNAPSHOT_MAX устарела: используйте "
            "CVN_SNAPSHOT_BLOCKS_MAX (лимит blocks[]) и CVN_ARTIFACT_KEEP "
            "(глубина ротации)\n");
  }
}

static int ctl_positive_env(const char *name, int dflt) {
  const char *v = getenv(name);
  int n;
  if (v == NULL || v[0] == '\0')
    return dflt;
  n = atoi(v);
  return n > 0 ? n : dflt;
}

static int ctl_blocks_max(void) {
  const char *v = getenv("CVN_SNAPSHOT_BLOCKS_MAX");
  if (v != NULL && v[0] != '\0')
    return ctl_positive_env("CVN_SNAPSHOT_BLOCKS_MAX", CTL_BLOCKS_MAX_DEFAULT);
  v = getenv("CVN_SNAPSHOT_MAX");
  if (v != NULL && v[0] != '\0') {
    ctl_warn_legacy_max();
    return ctl_positive_env("CVN_SNAPSHOT_MAX", CTL_BLOCKS_MAX_DEFAULT);
  }
  return CTL_BLOCKS_MAX_DEFAULT;
}

static int ctl_artifact_keep(void) {
  const char *v = getenv("CVN_ARTIFACT_KEEP");
  if (v != NULL && v[0] != '\0')
    return ctl_positive_env("CVN_ARTIFACT_KEEP", CTL_ARTIFACT_KEEP_DEFAULT);
  v = getenv("CVN_SNAPSHOT_MAX");
  if (v != NULL && v[0] != '\0') {
    ctl_warn_legacy_max();
    return ctl_positive_env("CVN_SNAPSHOT_MAX", CTL_ARTIFACT_KEEP_DEFAULT);
  }
  return CTL_ARTIFACT_KEEP_DEFAULT;
}

typedef struct {
  char name[256];
  unsigned long long mtime;
} ctl_snap_entry;

static int ctl_snap_entry_cmp(const void *a, const void *b) {
  const ctl_snap_entry *x = (const ctl_snap_entry *)a;
  const ctl_snap_entry *y = (const ctl_snap_entry *)b;
  if (x->mtime < y->mtime)
    return -1;
  if (x->mtime > y->mtime)
    return 1;
  return strcmp(x->name, y->name);
}

static int ctl_snap_name_ok(const char *name, const char *prefix) {
  size_t plen = strlen(prefix);
  size_t nlen = strlen(name);
  if (strncmp(name, prefix, plen) != 0)
    return 0;
  if (nlen < plen + 5)
    return 0;
  return strcmp(name + nlen - 5, ".json") == 0;
}

static void ctl_snap_add(ctl_snap_entry **arr, int *n, int *cap,
                         const char *name, unsigned long long mtime) {
  if (*n >= *cap) {
    int nc = (*cap == 0) ? 16 : *cap * 2;
    ctl_snap_entry *na =
        (ctl_snap_entry *)realloc(*arr, (size_t)nc * sizeof **arr);
    if (na == NULL)
      return;
    *arr = na;
    *cap = nc;
  }
  snprintf((*arr)[*n].name, sizeof (*arr)[*n].name, "%s", name);
  (*arr)[*n].mtime = mtime;
  (*n)++;
}

static void ctl_rotate_snapshots(const char *prefix, const char *keep,
                                 int limit) {
  char dir[512];
  char path[1024];
  ctl_snap_entry *arr = NULL;
  int n = 0;
  int cap = 0;
  int total = 0;
  int remaining = 0;
  int i;
  if (limit <= 0)
    return;
  ctl_report_dir(dir, sizeof dir);
#ifdef _WIN32
  {
    char pattern[1024];
    WIN32_FIND_DATAA fd;
    HANDLE h;
    snprintf(pattern, sizeof pattern, "%s/%s*.json", dir, prefix);
    h = FindFirstFileA(pattern, &fd);
    if (h == INVALID_HANDLE_VALUE)
      return;
    do {
      ULARGE_INTEGER ft;
      if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0)
        continue;
      if (!ctl_snap_name_ok(fd.cFileName, prefix))
        continue;
      ft.LowPart = fd.ftLastWriteTime.dwLowDateTime;
      ft.HighPart = fd.ftLastWriteTime.dwHighDateTime;
      ctl_snap_add(&arr, &n, &cap, fd.cFileName,
                   (unsigned long long)ft.QuadPart);
    } while (FindNextFileA(h, &fd));
    FindClose(h);
  }
#else
  {
    DIR *dh = opendir(dir);
    struct dirent *de;
    if (dh == NULL)
      return;
    while ((de = readdir(dh)) != NULL) {
      struct stat st;
      if (!ctl_snap_name_ok(de->d_name, prefix))
        continue;
      snprintf(path, sizeof path, "%s/%s", dir, de->d_name);
      if (stat(path, &st) != 0 || !S_ISREG(st.st_mode))
        continue;
      ctl_snap_add(&arr, &n, &cap, de->d_name,
                   (unsigned long long)st.st_mtime);
    }
    closedir(dh);
  }
#endif
  if (arr == NULL)
    return;
  total = n;
  remaining = n;
  if (remaining > limit) {
    qsort(arr, (size_t)total, sizeof *arr, ctl_snap_entry_cmp);
    for (i = 0; i < total && remaining > limit; i++) {
      if (keep != NULL && strcmp(arr[i].name, keep) == 0)
        continue;
      snprintf(path, sizeof path, "%s/%s", dir, arr[i].name);
      (void)remove(path);
      remaining--;
    }
  }
  free(arr);
}

int cvn_mem_snapshot_write(const char *label) {
  char path[1024];
  char fname[256];
  char slabel[96];
  char sts[40];
  const char *env;
  FILE *f = NULL;
  FILE *full = NULL;
  mem_agg agg;
  struct live_ctx lc;
  cvn_mem_totals totals;
  cvn_report_fiber fl[128];
  int nfl, i;
  int live_blocks;
  int sources = 0;
  char fullpath[1024];
  char tmppath[1040];
  int full_max = ctl_blocks_max();
  int keep_max = ctl_artifact_keep();
  int barrier_ok;

  memset(&agg, 0, sizeof agg);
  memset(&totals, 0, sizeof totals);
  /* Барьер stop-the-world: на время сборки снимка воркеры исполнителя стоят
     на точках безопасности, поэтому обход живых списков консистентен. Если
     барьер не собрался (таймаут или живые OS-потоки), честно пишем
     consistent=false. */
  barrier_ok = cvn_rt_barrier_begin(50);
  cvn_ctl_sanitize_label(label != NULL ? label : "", slabel, sizeof slabel);
  if (slabel[0] != '\0')
    snprintf(fname, sizeof fname, "cvn-mem-1.%s.json", slabel);
  else
    snprintf(fname, sizeof fname, "cvn-mem-1.json");
  cvn_ctl_report_path(path, sizeof path, fname);
  snprintf(tmppath, sizeof tmppath, "%s.tmp", path);

  env = getenv("CVN_SNAPSHOT_FULL");
  if (ctl_truthy(env)) {
    fullpath[0] = '\0';
    snprintf(fullpath, sizeof fullpath, "%s.full.tmp", path);
    full = fopen(fullpath, "wb");
  }

  lc.agg = &agg;
  lc.full = full;
  lc.full_max = full_max;
  lc.full_n = 0;
  lc.full_first = 1;
  lc.full_dropped = 0;
  live_blocks = cvn_dbg_live_visit(mem_live_cb, &lc, &totals);
  if (live_blocks > 0)
    sources = 1;
  {
    cvn_mem_totals ttr;
    memset(&ttr, 0, sizeof ttr);
    cvn_ctl_visit_allocators(CVN_CTL_REG_TRACKING, NULL, 0, NULL, NULL, &ttr);
    if (ttr.liveBlocks > 0 || ttr.totalBytes > 0)
      sources = 1;
    /* totals — debug-аллокатор плюс tracking (поле sources различает их). */
    totals.liveBlocks += ttr.liveBlocks;
    totals.liveBytes += ttr.liveBytes;
    totals.peakBytes += ttr.peakBytes;
    totals.totalBytes += ttr.totalBytes;
  }
  if (cvn_ctl_registry_count(CVN_CTL_REG_ARENA) > 0)
    sources = 1;

  f = fopen(tmppath, "wb");
  if (f == NULL) {
    if (full != NULL) {
      fclose(full);
      remove(fullpath);
    }
    cvn_rt_barrier_end();
    return -1;
  }
  ctl_iso_utc(sts, sizeof sts);
  fputs("{\n  \"schema\": \"cvn-mem-1\",\n  \"ts\": \"", f);
  fputs(sts, f);
  fputs("\",\n  \"phase\": ", f);
  cvn_ctl_json_str(f, g_phase);
  fputs(",\n  \"label\": ", f);
  cvn_ctl_json_str(f, slabel);
  fputs(barrier_ok ? ",\n  \"consistent\": true" : ",\n  \"consistent\": false",
        f);
  fprintf(f, ",\n  \"barrierPauseUs\": %d,\n  \"rssBytes\": ",
          barrier_ok ? cvn_rt_barrier_elapsed_us() : 0);
  fprintf(f, "%llu,\n", ctl_rss_bytes());
  fprintf(f,
          "  \"totals\": { \"liveBlocks\": %llu, \"liveBytes\": %llu, "
          "\"peakBytes\": %llu, \"totalBytes\": %llu },\n",
          totals.liveBlocks, totals.liveBytes, totals.peakBytes,
          totals.totalBytes);
  fputs("  \"byTag\": [", f);
  for (i = 0; i < agg.n_tag; i++) {
    fputs(i > 0 ? ",\n    { \"tag\": " : "\n    { \"tag\": ", f);
    cvn_ctl_json_str(f, agg.by_tag[i].tag);
    fprintf(f, ", \"count\": %llu, \"bytes\": %llu }", agg.by_tag[i].count,
            agg.by_tag[i].bytes);
  }
  if (agg.n_tag > 0)
    fputs("\n  ", f);
  fputs("],\n  \"bySite\": [", f);
  for (i = 0; i < agg.n_site; i++) {
    fputs(i > 0 ? ",\n    { \"where\": " : "\n    { \"where\": ", f);
    cvn_ctl_json_str(f, agg.by_site[i].where);
    fputs(", \"tag\": ", f);
    cvn_ctl_json_str(f, agg.by_site[i].tag);
    fprintf(f, ", \"count\": %llu, \"bytes\": %llu }", agg.by_site[i].count,
            agg.by_site[i].bytes);
  }
  if (agg.n_site > 0)
    fputs("\n  ", f);
  fputs("],\n  \"bySizeClass\": [", f);
  for (i = 0; i < agg.n_size; i++) {
    fputs(i > 0 ? ",\n    { \"tag\": " : "\n    { \"tag\": ", f);
    cvn_ctl_json_str(f, agg.by_size[i].tag);
    fputs(", \"class\": ", f);
    cvn_ctl_json_str(f, agg.by_size[i].cls);
    fprintf(f, ", \"count\": %llu, \"bytes\": %llu }", agg.by_size[i].count,
            agg.by_size[i].bytes);
  }
  if (agg.n_size > 0)
    fputs("\n  ", f);
  fputs("],\n  \"byAllocator\": [", f);
  {
    int first = 1;
    cvn_ctl_visit_allocators(CVN_CTL_REG_TRACKING, NULL, 1, f, &first, NULL);
    cvn_ctl_visit_allocators(CVN_CTL_REG_ARENA, NULL, 1, f, &first, NULL);
    cvn_ctl_visit_allocators(CVN_CTL_REG_FIXED, NULL, 1, f, &first, NULL);
    cvn_ctl_visit_allocators(CVN_CTL_REG_STACK, NULL, 1, f, &first, NULL);
    cvn_ctl_visit_allocators(CVN_CTL_REG_PAGE, NULL, 1, f, &first, NULL);
    cvn_ctl_visit_allocators(CVN_CTL_REG_LIMIT, NULL, 1, f, &first, NULL);
    if (!first)
      fputs("\n  ", f);
  }
  fputs("],\n  \"arenas\": [", f);
  {
    int first = 1;
    cvn_ctl_visit_allocators(CVN_CTL_REG_ARENA, NULL, 1, f, &first, NULL);
    if (!first)
      fputs("\n  ", f);
  }
  fputs("],\n  \"byFiber\": [", f);
  {
    int fib[64];
    unsigned long long fb[64], fby[64];
    int nf = cvn_dbg_live_by_fiber(fib, fb, fby, 64);
    for (i = 0; i < nf; i++) {
      fputs(i > 0 ? ",\n    { " : "\n    { ", f);
      if (fib[i] >= 0)
        fprintf(f, "\"fiber\": %d", fib[i]);
      else
        fputs("\"fiber\": null", f);
      fprintf(f, ", \"blocks\": %llu, \"bytes\": %llu }", fb[i], fby[i]);
    }
    if (nf > 0)
      fputs("\n  ", f);
  }
  fputs("],\n  \"byCallSite\": [", f);
  {
    struct cs_ctx cc;
    cc.f = f;
    cc.first = 1;
    if (cvn_dbg_alloc_sites(mem_callsite_cb, &cc) > 0 && !cc.first)
      fputs("\n  ", f);
  }
  fputs("],\n  \"fibers\": { ", f);
  nfl = cvn_report_fibers_snapshot(fl, 128);
  {
    long long stack_bytes = 0;
    for (i = 0; i < nfl; i++)
      if (fl[i].stack_used > 0)
        stack_bytes += fl[i].stack_used;
    fprintf(f, "\"count\": %d, \"stackBytes\": %lld },\n", nfl, stack_bytes);
  }
  fputs("  \"sources\": [", f);
  {
    static const char *names[] = {"debug", "tracking", "arena", "fiber",
                                  "process"};
    int n = 0, k;
    for (k = 0; k < 5; k++) {
      int on = 0;
      if (k == 0)
        on = sources || live_blocks > 0;
      else if (k == 1)
        on = cvn_ctl_registry_count(CVN_CTL_REG_TRACKING) > 0;
      else if (k == 2)
        on = cvn_ctl_registry_count(CVN_CTL_REG_ARENA) > 0;
      else if (k == 3)
        on = nfl > 0;
      else
        on = 1;
      if (on) {
        fputs(n > 0 ? ", " : "", f);
        cvn_ctl_json_str(f, names[k]);
        n++;
      }
    }
  }
  fputs("]", f);
  if (g_series_n > 0) {
    int n = g_series_n;
    int start = (g_series_head - n + CTL_SERIES_MAX) % CTL_SERIES_MAX;
    fputs(",\n  \"series\": [", f);
    for (i = 0; i < n; i++) {
      ctl_series_pt *p = &g_series_pts[(start + i) % CTL_SERIES_MAX];
      fprintf(f,
              "%s\n    { \"tMs\": %llu, \"liveBytes\": %llu, \"rssBytes\": %llu }",
              i > 0 ? "," : "", p->tMs, p->liveBytes, p->rssBytes);
    }
    if (n > 0)
      fputs("\n  ", f);
    fputs("]", f);
  }
  if (lc.full_dropped > 0)
    fprintf(f, ",\n  \"truncated\": { \"blocks\": %d }", lc.full_dropped);
  if (full != NULL) {
    fputs(",\n  \"blocks\": [", f);
    fflush(full);
    if (lc.full_n > 0) {
      fputs("\n", f);
      fclose(full);
      full = NULL;
      {
        char buf[4096];
        size_t got;
        FILE *in = fopen(fullpath, "rb");
        if (in != NULL) {
          while ((got = fread(buf, 1, sizeof buf, in)) > 0)
            (void)fwrite(buf, 1, got, f);
          fclose(in);
        }
        remove(fullpath);
      }
      fputs("\n  ", f);
    } else {
      fclose(full);
      full = NULL;
      remove(fullpath);
    }
    fputs("]", f);
  }
  fputs("\n}\n", f);
  fclose(f);
  cvn_rt_barrier_end();
  if (cvn_ctl_atomic_replace(tmppath, path) != 0) {
    remove(tmppath);
    free(agg.by_site);
    free(agg.by_tag);
    free(agg.by_size);
    return -1;
  }
  ctl_series_write_file();
  ctl_auto_diff(slabel, &agg);
  ctl_rotate_snapshots("cvn-mem-1", fname, keep_max);
  free(agg.by_site);
  free(agg.by_tag);
  free(agg.by_size);
  return 0;
}

int cvn_mem_snapshot(const char *label) { return cvn_mem_snapshot_write(label); }

/* ------------------------------------------------ контур управления ------- */

static atomic_int g_ctl_on = 0;
static atomic_int g_ctl_stop = 0;
static atomic_int g_ctl_sig_mem = 0;
static atomic_int g_ctl_sig_prof = 0;
static int g_ctl_started = 0;
#ifdef _WIN32
static HANDLE g_ctl_thread = NULL;
#else
static pthread_t g_ctl_thread;
static int g_ctl_thread_valid = 0;
#endif

static void ctl_write_pid(void) {
  char path[1024];
  FILE *f;
  cvn_ctl_report_path(path, sizeof path, "cvn-pid.txt");
  f = fopen(path, "wb");
  if (f == NULL)
    return;
  fprintf(f, "%ld\n", ctl_pid());
  fclose(f);
}

static int ctl_phase_wanted(const char *name) {
  const char *env = getenv("CVN_SNAPSHOT_PHASES");
  char tok[96];
  int n = 0;
  const char *p;
  if (env == NULL || env[0] == '\0' || name == NULL || name[0] == '\0')
    return 0;
  for (p = env;; p++) {
    if (*p == ',' || *p == '\0') {
      tok[n] = '\0';
      if (n > 0 && strcmp(tok, name) == 0)
        return 1;
      n = 0;
      if (*p == '\0')
        break;
    } else if (n + 1 < (int)sizeof tok) {
      tok[n++] = *p;
    }
  }
  return 0;
}

void cvn_diag_phase_mark(const char *name) {
  if (name == NULL)
    return;
  snprintf(g_phase, sizeof g_phase, "%s", name);
  if (ctl_phase_wanted(name)) {
    char label[96];
    cvn_ctl_sanitize_label(name, label, sizeof label);
    (void)cvn_mem_snapshot_write(label);
  }
}

void cvn_diag_snapshot_mem(const char *label) {
  if (!atomic_load_explicit(&g_ctl_on, memory_order_relaxed)) {
    const char *v = getenv("CVN_SNAPSHOT_ENABLE");
    if (!ctl_truthy(v))
      return;
  }
  (void)cvn_mem_snapshot_write(label);
}

void cvn_diag_snapshot_prof(const char *label) {
  if (!atomic_load_explicit(&g_ctl_on, memory_order_relaxed)) {
    const char *v = getenv("CVN_SNAPSHOT_ENABLE");
    if (!ctl_truthy(v))
      return;
  }
  (void)cvn_prof_dump(label, 0);
}

static int ctl_json_find_str(const char *buf, const char *key, char *out,
                             size_t cap) {
  char pat[64];
  const char *p;
  const char *e;
  size_t n = 0;
  snprintf(pat, sizeof pat, "\"%s\"", key);
  p = strstr(buf, pat);
  if (p == NULL)
    return 0;
  p += strlen(pat);
  while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
    p++;
  if (*p != ':')
    return 0;
  p++;
  while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
    p++;
  if (*p != '"')
    return 0;
  p++;
  e = p;
  while (*e != '\0' && *e != '"' && n + 1 < cap) {
    if (*e == '\\' && e[1] != '\0')
      e++;
    out[n++] = *e++;
  }
  out[n] = '\0';
  return *e == '"';
}

static int ctl_json_bool(const char *buf, const char *key, int dflt) {
  char pat[64];
  const char *p;
  snprintf(pat, sizeof pat, "\"%s\"", key);
  p = strstr(buf, pat);
  if (p == NULL)
    return dflt;
  p += strlen(pat);
  while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
    p++;
  if (*p != ':')
    return dflt;
  p++;
  while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
    p++;
  if (strncmp(p, "true", 4) == 0)
    return 1;
  if (strncmp(p, "false", 5) == 0)
    return 0;
  return dflt;
}

static long ctl_file_size(const char *path) {
  FILE *f = fopen(path, "rb");
  long n;
  if (f == NULL)
    return -1;
  fseek(f, 0, SEEK_END);
  n = ftell(f);
  fclose(f);
  return n;
}

static void ctl_stats_snapshot(const char *label) {
  char fname[256], path[1024], tmppath[1040], slabel[96], ts[40];
  const char *names[24];
  unsigned long long vals[24];
  int n, i;
  FILE *f;
  cvn_ctl_sanitize_label(label != NULL ? label : "", slabel, sizeof slabel);
  if (slabel[0] != '\0')
    snprintf(fname, sizeof fname, "cvn-stats-1.%s.json", slabel);
  else
    snprintf(fname, sizeof fname, "cvn-stats-1.json");
  cvn_ctl_report_path(path, sizeof path, fname);
  snprintf(tmppath, sizeof tmppath, "%s.tmp", path);
  f = fopen(tmppath, "wb");
  if (f == NULL)
    return;
  ctl_iso_utc(ts, sizeof ts);
  n = cvn_report_stats_snapshot(names, vals, 24);
  fputs("{\n  \"schema\": \"cvn-stats-1\",\n  \"ts\": \"", f);
  fputs(ts, f);
  fputs("\",\n  \"phase\": ", f);
  cvn_ctl_json_str(f, g_phase);
  fputs(",\n  \"label\": ", f);
  cvn_ctl_json_str(f, slabel);
  fputs(",\n  \"counters\": {", f);
  for (i = 0; i < n; i++) {
    fputs(i > 0 ? ", " : " ", f);
    cvn_ctl_json_str(f, names[i]);
    fprintf(f, ": %llu", vals[i]);
  }
  if (n > 0)
    fputs(" ", f);
  fputs("},\n  \"hypotheses\": []\n}\n", f);
  fclose(f);
  if (cvn_ctl_atomic_replace(tmppath, path) != 0)
    remove(tmppath);
}

static void ctl_run_command(const char *cmd, const char *label, int reset) {
  if (cmd == NULL || cmd[0] == '\0')
    return;
  if (strcmp(cmd, "mem") == 0) {
    (void)cvn_mem_snapshot_write(label);
  } else if (strcmp(cmd, "prof") == 0) {
    (void)cvn_prof_dump(label, reset);
  } else if (strcmp(cmd, "stats") == 0) {
    ctl_stats_snapshot(label);
  } else if (strcmp(cmd, "sample") == 0) {
    (void)cvn_sample_dump(label);
  }
  /* sample обрабатывается семплирующим профайлером (cvnrt_sample.c), если он
     слинкован; здесь неизвестная команда просто игнорируется. */
}

static void ctl_poll_once(void) {
  char dir[512];
  char src[1024], done[1024];
  long sz;
  FILE *f;
  char buf[4096];
  size_t got;
  char cmd[32], label[96];
  int reset;
  ctl_report_dir(dir, sizeof dir);
  (void)dir;
  cvn_ctl_report_path(src, sizeof src, "cvnctl.json");
  sz = ctl_file_size(src);
  if (sz <= 0 || sz > 4096)
    return;
  cvn_ctl_report_path(done, sizeof done, "cvnctl.done");
  remove(done);
  if (rename(src, done) != 0)
    return;
  f = fopen(done, "rb");
  if (f == NULL)
    return;
  got = fread(buf, 1, sizeof buf - 1, f);
  fclose(f);
  buf[got] = '\0';
  cmd[0] = '\0';
  label[0] = '\0';
  if (!ctl_json_find_str(buf, "cmd", cmd, sizeof cmd)) {
    fprintf(stderr, "[cvn-ctl] cvnctl.json: missing cmd\n");
    return;
  }
  (void)ctl_json_find_str(buf, "label", label, sizeof label);
  reset = ctl_json_bool(buf, "reset", 0);
  if (strcmp(cmd, "mem") != 0 && strcmp(cmd, "prof") != 0 &&
      strcmp(cmd, "sample") != 0 && strcmp(cmd, "stats") != 0) {
    fprintf(stderr, "[cvn-ctl] cvnctl.json: unknown cmd %s\n", cmd);
    return;
  }
  ctl_run_command(cmd, label, reset);
}

#ifdef _WIN32
static DWORD WINAPI ctl_thread_proc(LPVOID p) {
  (void)p;
#else
static void *ctl_thread_proc(void *p) {
  (void)p;
#endif
  while (!atomic_load_explicit(&g_ctl_stop, memory_order_acquire)) {
    if (atomic_exchange_explicit(&g_ctl_sig_mem, 0, memory_order_acq_rel))
      (void)cvn_mem_snapshot_write("");
    if (atomic_exchange_explicit(&g_ctl_sig_prof, 0, memory_order_acq_rel))
      (void)cvn_prof_dump("", 0);
    if (cvn_sample_enabled())
      cvn_sample_tick();
    if (g_series_on)
      ctl_series_sample();
    ctl_poll_once();
    ctl_sleep_ms(200);
  }
  return 0;
}

#ifndef _WIN32
static void ctl_posix_sig(int sig) {
  if (sig == SIGUSR1)
    atomic_store_explicit(&g_ctl_sig_mem, 1, memory_order_relaxed);
  if (sig == SIGUSR2)
    atomic_store_explicit(&g_ctl_sig_prof, 1, memory_order_relaxed);
}
#endif

static void ctl_signal_setup(void) {
#ifndef _WIN32
  const char *v = getenv("CVN_SNAPSHOT_SIGNAL");
  struct sigaction sa;
  char tok[64];
  int n = 0;
  const char *p;
  if (v == NULL || v[0] == '\0')
    return;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = ctl_posix_sig;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESTART;
  for (p = v;; p++) {
    if (*p == ',' || *p == '\0') {
      tok[n] = '\0';
      if (strcmp(tok, "usr1") == 0 || strcmp(tok, "SIGUSR1") == 0)
        (void)sigaction(SIGUSR1, &sa, NULL);
      else if (strcmp(tok, "usr2") == 0 || strcmp(tok, "SIGUSR2") == 0)
        (void)sigaction(SIGUSR2, &sa, NULL);
      n = 0;
      if (*p == '\0')
        break;
    } else if (n + 1 < (int)sizeof tok) {
      tok[n++] = *p;
    }
  }
#endif
}

static int g_exit_snapshot_installed = 0;

static void ctl_exit_snapshot(void) {
  if (g_ctl_started)
    (void)cvn_mem_snapshot_write("exit");
}

/* Регистрируется в cvn_rt_init до инициализации debug-аллокатора, чтобы
 * atexit-обработчик снимка при выходе выполнялся после отчёта об утечках
 * (atexit вызывает обработчики в обратном порядке регистрации). */
void cvn_rt_observe_atexit_init(void) {
  const char *v;
  if (g_exit_snapshot_installed)
    return;
  v = getenv("CVN_SNAPSHOT_ENABLE");
  if (!ctl_truthy(v))
    return;
  g_exit_snapshot_installed = 1;
  atexit(ctl_exit_snapshot);
}

void cvn_rt_observe_init(void) {
  const char *v;
  if (g_ctl_started)
    return;
  v = getenv("CVN_SNAPSHOT_ENABLE");
  if (!ctl_truthy(v))
    return;
  g_ctl_started = 1;
  cvn_sample_init();
  g_series_on = ctl_truthy(getenv("CVN_MEM_SERIES"));
  g_series_start_ms = ctl_now_ms();
  atomic_store_explicit(&g_ctl_on, 1, memory_order_relaxed);
  atomic_store_explicit(&g_ctl_stop, 0, memory_order_relaxed);
  atomic_store_explicit(&g_ctl_sig_mem, 0, memory_order_relaxed);
  atomic_store_explicit(&g_ctl_sig_prof, 0, memory_order_relaxed);
  ctl_write_pid();
  ctl_signal_setup();
#ifdef _WIN32
  g_ctl_thread = CreateThread(NULL, 0, ctl_thread_proc, NULL, 0, NULL);
#else
  if (pthread_create(&g_ctl_thread, NULL, ctl_thread_proc, NULL) == 0)
    g_ctl_thread_valid = 1;
#endif
}
