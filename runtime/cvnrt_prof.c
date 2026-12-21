/* Процедурные таймеры (CVN_PROF=1, только debug): см. cvnrt.h.
   Coarse-инструментация для ИИ-агента, не замена семплированию: каждая
   процедура измеряется целиком (inclusive) и без дочерних (exclusive).
   Память не выделяется: таблица и теневой стек фиксированного размера.
   Пулы берутся из провайдера контекста фибры (cvn_panic_get_info), поэтому
   cvnrt_prof.c не ссылается на cvnrt_fiber.c. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_ctl.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#include <direct.h>
#include <windows.h>
#else
#include <sys/stat.h>
#include <time.h>
#endif

#define PROF_MAX CVN_PROF_TABLE_SIZE
#define PROF_DEPTH CVN_PROF_STACK_DEPTH
#define PROF_POOLS 16
#define PROF_MODULES 128
#define PROF_TOP 10

typedef struct {
  unsigned long long calls;
  unsigned long long incl;
  unsigned long long excl;
} prof_stat;

typedef struct {
  int id;
  unsigned long long t0;
  unsigned long long child;
  const char *pool;
} prof_frame;

typedef struct {
  const char *name;
  unsigned long long calls;
  unsigned long long incl;
  unsigned long long excl;
} prof_bucket;

static int g_on = 0;
static int g_checked = 0;
static int g_limit = PROF_MAX; /* CVN_PROF_MAX: активная часть таблицы */
static prof_stat g_procs[PROF_MAX];
/* Снимок счётчиков на момент предыдущего live-дампа (поле since="last"). */
static prof_stat g_prev_procs[PROF_MAX];
static prof_bucket g_pools[PROF_POOLS];
static int g_pool_count = 0;
static prof_bucket g_modules[PROF_MODULES];
static int g_module_count = 0;
static unsigned long long g_overflow_calls = 0;
static unsigned long long g_overflow_incl = 0;
static unsigned long long g_overflow_excl = 0;
static unsigned long long g_stack_overflow = 0;
static unsigned long long g_unmatched = 0;
static int g_max_depth = 0;
typedef struct cvn_prof_tls {
  prof_frame stack[PROF_DEPTH];
  int depth;
} cvn_prof_tls;

static cvn_prof_tls *prof_tls(void) {
#ifdef _WIN32
  return (cvn_prof_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_PROF,
                                       sizeof(cvn_prof_tls));
#else
  static _Thread_local cvn_prof_tls t;
  return &t;
#endif
}
#ifdef _WIN32
static long long g_qpc_freq = 0;
#endif

static int prof_truthy(const char *v) {
  if (v == NULL || v[0] == '\0')
    return 0;
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0 || strcmp(v, "off") == 0)
    return 0;
  return 1;
}

#ifdef _WIN32
static int prof_clock_init(void) {
  LARGE_INTEGER fr;
  if (!QueryPerformanceFrequency(&fr) || fr.QuadPart <= 0)
    return 0;
  g_qpc_freq = (long long)fr.QuadPart;
  return 1;
}
#endif

static unsigned long long prof_now(void) {
#ifdef _WIN32
  LARGE_INTEGER c;
  if (g_qpc_freq <= 0)
    return 0;
  QueryPerformanceCounter(&c);
  return (unsigned long long)(c.QuadPart / g_qpc_freq) * 1000000ULL +
         (unsigned long long)(c.QuadPart % g_qpc_freq) * 1000000ULL /
             (unsigned long long)g_qpc_freq;
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
    return 0;
  return (unsigned long long)ts.tv_sec * 1000000ULL +
         (unsigned long long)ts.tv_nsec / 1000ULL;
#endif
}

/* --- сборка: пулы, модули, топ --------------------------------------------- */

static void prof_pool_add(const char *pool, unsigned long long dt,
                          unsigned long long excl) {
  int i;
  if (pool == NULL)
    pool = "main";
  for (i = 0; i < g_pool_count; i++) {
    if (g_pools[i].name == pool || strcmp(g_pools[i].name, pool) == 0)
      break;
  }
  if (i == g_pool_count) {
    if (g_pool_count >= PROF_POOLS)
      return;
    g_pools[g_pool_count].name = pool;
    g_pools[g_pool_count].calls = 0;
    g_pools[g_pool_count].incl = 0;
    g_pools[g_pool_count].excl = 0;
    g_pool_count++;
  }
  g_pools[i].calls++;
  g_pools[i].incl += dt;
  g_pools[i].excl += excl;
}

static const char *prof_current_pool(void) {
  cvn_panic_info info;
  cvn_panic_get_info(&info);
  return info.pool != NULL ? info.pool : "main";
}

/* --- JSON ------------------------------------------------------------------ */

static void prof_json_str(FILE *f, const char *s) {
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

static void prof_iso_utc(char *out, size_t cap) {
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

static void prof_write_proc(FILE *f, int id, int with_share,
                            unsigned long long total_excl,
                            unsigned long long *since_calls,
                            unsigned long long *since_incl,
                            unsigned long long *since_excl) {
  const cvn_map_proc *mp = cvn_rt_map_proc(id);
  const prof_stat *s = &g_procs[id];
  unsigned long long pv_calls = since_calls ? s->calls - g_prev_procs[id].calls : 0;
  unsigned long long pv_incl = since_incl ? s->incl - g_prev_procs[id].incl : 0;
  unsigned long long pv_excl = since_excl ? s->excl - g_prev_procs[id].excl : 0;
  fprintf(f, "    { \"id\": %d, \"name\": ", id);
  if (mp != NULL && mp->cname != NULL)
    prof_json_str(f, mp->cname);
  else
    fputs("null", f);
  fputs(", \"file\": ", f);
  if (mp != NULL && mp->file != NULL)
    prof_json_str(f, mp->file);
  else
    fputs("null", f);
  fprintf(f, ", \"line\": %d, \"calls\": %llu, \"inclusive\": %llu, "
             "\"exclusive\": %llu",
          mp != NULL ? mp->line : 0, s->calls, s->incl, s->excl);
  if (since_calls) {
    fprintf(f, ", \"since\": { \"calls\": %llu, \"inclusive\": %llu, "
               "\"exclusive\": %llu }",
            pv_calls, pv_incl, pv_excl);
  }
  if (with_share) {
    double share = total_excl > 0 ? (double)s->excl / (double)total_excl : 0.0;
    fprintf(f, ", \"exclusiveShare\": %.4f", share);
  }
  fputs(" }", f);
}

/* Пишет cvn-prof-1.<label>.json (пустая метка — cvn-prof-1.json).
 * live=1: добавляет ts, since ("start" — накопление от старта, "last" —
 * разница с предыдущим live-дампом), phase из phaseMark; live=0 — прежний
 * файл на выходе (cvn-prof.json без ts/since). */
static int prof_write_json_ex(const char *label, int live, int reset) {
  char path[1024];
  char tmppath[1040];
  char ts[40];
  const char *dir;
  const char *ph;
  FILE *f;
  int i, k;
  int chosen[PROF_TOP];
  int chosen_n = 0;
  unsigned long long total_calls = 0, total_incl = 0, total_excl = 0;
  if (!g_on)
    return -1;
  dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  if (label == NULL)
    label = "";
  if (label[0] != '\0')
    snprintf(path, sizeof path, "%s/cvn-prof-1.%s.json", dir, label);
  else
    snprintf(path, sizeof path, "%s/cvn-prof-1.json", dir);
  snprintf(tmppath, sizeof tmppath, "%s.tmp", path);
  f = fopen(tmppath, "wb");
  if (f == NULL) {
#ifdef _WIN32
    (void)_mkdir(dir);
#else
    (void)mkdir(dir, 0755);
#endif
    f = fopen(tmppath, "wb");
  }
  if (f == NULL) {
    fputs("[cvn-prof] cannot write cvn-prof.json\n", stderr);
    return -1;
  }
  prof_iso_utc(ts, sizeof ts);
  g_module_count = 0;
  for (i = 0; i < g_limit; i++) {
    const cvn_map_proc *mp;
    const char *name;
    if (g_procs[i].calls == 0)
      continue;
    total_calls += g_procs[i].calls;
    total_incl += g_procs[i].incl;
    total_excl += g_procs[i].excl;
    mp = cvn_rt_map_proc(i);
    name = (mp != NULL && mp->file != NULL) ? mp->file : "?";
    for (k = 0; k < g_module_count; k++) {
      if (strcmp(g_modules[k].name, name) == 0)
        break;
    }
    if (k == g_module_count) {
      if (g_module_count >= PROF_MODULES)
        continue;
      g_modules[g_module_count].name = name;
      g_modules[g_module_count].calls = 0;
      g_modules[g_module_count].incl = 0;
      g_modules[g_module_count].excl = 0;
      g_module_count++;
    }
    g_modules[k].calls += g_procs[i].calls;
    g_modules[k].incl += g_procs[i].incl;
    g_modules[k].excl += g_procs[i].excl;
  }
  fputs("{\n  \"schema\": \"cvn-prof-1\",\n  \"unit\": \"us\",\n"
        "  \"enabled\": true,\n",
        f);
  if (live) {
    fprintf(f, "  \"ts\": \"%s\",\n  \"since\": \"%s\",\n  \"phase\": ",
            ts, reset ? "last" : "start");
    ph = cvn_ctl_phase();
    prof_json_str(f, ph != NULL ? ph : "");
    fputs(",\n", f);
    if (label[0] != '\0') {
      fputs("  \"label\": ", f);
      prof_json_str(f, label);
      fputs(",\n", f);
    }
  }
  fprintf(f,
          "  \"tableSize\": %d,\n  \"tableLimit\": %d,\n  \"maxDepth\": %d,\n"
          "  \"overflow\": { \"calls\": %llu, \"inclusive\": %llu, "
          "\"exclusive\": %llu, \"stackOverflow\": %llu, "
          "\"unmatchedExits\": %llu },\n"
          "  \"totals\": { \"calls\": %llu, \"inclusive\": %llu, "
          "\"exclusive\": %llu },\n",
          PROF_MAX, g_limit, g_max_depth, g_overflow_calls, g_overflow_incl,
          g_overflow_excl, g_stack_overflow, g_unmatched, total_calls,
          total_incl, total_excl);
  fputs("  \"procs\": [", f);
  k = 0;
  for (i = 0; i < g_limit; i++) {
    if (g_procs[i].calls == 0)
      continue;
    fputs(k > 0 ? ",\n" : "\n", f);
    prof_write_proc(f, i, 0, total_excl, live ? &total_calls : NULL,
                    live ? &total_incl : NULL, live ? &total_excl : NULL);
    k++;
  }
  if (k > 0)
    fputs("\n  ", f);
  fputs("],\n  \"top\": [", f);
  for (k = 0; k < PROF_TOP; k++) {
    int best = -1, j;
    for (i = 0; i < g_limit; i++) {
      int skip = 0;
      if (g_procs[i].calls == 0)
        continue;
      for (j = 0; j < chosen_n; j++) {
        if (chosen[j] == i) {
          skip = 1;
          break;
        }
      }
      if (skip)
        continue;
      if (best < 0 || g_procs[i].excl > g_procs[best].excl)
        best = i;
    }
    if (best < 0)
      break;
    fputs(k > 0 ? ",\n" : "\n", f);
    prof_write_proc(f, best, 1, total_excl, live ? &total_calls : NULL,
                    live ? &total_incl : NULL, live ? &total_excl : NULL);
    chosen[chosen_n++] = best;
  }
  if (chosen_n > 0)
    fputs("\n  ", f);
  fputs("],\n  \"modules\": [", f);
  for (i = 0; i < g_module_count; i++) {
    fputs(i > 0 ? ",\n" : "\n", f);
    fputs("    { \"path\": ", f);
    prof_json_str(f, g_modules[i].name);
    fprintf(f, ", \"calls\": %llu, \"inclusive\": %llu, \"exclusive\": %llu }",
            g_modules[i].calls, g_modules[i].incl, g_modules[i].excl);
  }
  if (g_module_count > 0)
    fputs("\n  ", f);
  fputs("],\n  \"pools\": [", f);
  for (i = 0; i < g_pool_count; i++) {
    fputs(i > 0 ? ",\n" : "\n", f);
    fputs("    { \"name\": ", f);
    prof_json_str(f, g_pools[i].name);
    fprintf(f, ", \"calls\": %llu, \"inclusive\": %llu, \"exclusive\": %llu }",
            g_pools[i].calls, g_pools[i].incl, g_pools[i].excl);
  }
  if (g_pool_count > 0)
    fputs("\n  ", f);
  fputs("]\n}\n", f);
  if (fclose(f) != 0) {
    fputs("[cvn-prof] cannot write cvn-prof.json\n", stderr);
    remove(tmppath);
    return -1;
  }
  if (cvn_ctl_atomic_replace(tmppath, path) != 0) {
    fputs("[cvn-prof] cannot publish cvn-prof.json\n", stderr);
    remove(tmppath);
    return -1;
  }
  if (live) {
    /* since="last" фиксирует интервал до этого дампа; reset обнуляет итоги
       так, что следующий дамп показывает только следующий интервал. */
    if (reset) {
      for (i = 0; i < g_limit; i++) {
        g_procs[i].calls = 0;
        g_procs[i].incl = 0;
        g_procs[i].excl = 0;
        g_prev_procs[i].calls = 0;
        g_prev_procs[i].incl = 0;
        g_prev_procs[i].excl = 0;
      }
      g_overflow_calls = 0;
      g_overflow_incl = 0;
      g_overflow_excl = 0;
      g_pool_count = 0;
      g_module_count = 0;
    } else {
      for (i = 0; i < g_limit; i++)
        g_prev_procs[i] = g_procs[i];
    }
  }
  return 0;
}

static void prof_init(void);

int cvn_prof_dump(const char *label, int reset) {
  int rc;
  if (!g_on) {
    if (g_checked)
      return -1;
    prof_init();
    if (!g_on)
      return -1;
  }
  rc = prof_write_json_ex(label, 1, reset);
  return rc;
}

static void prof_atexit(void) { (void)prof_write_json_ex("", 0, 0); }

static void prof_init(void) {
  const char *v, *lim;
  g_checked = 1;
  v = getenv("CVN_PROF");
  if (!prof_truthy(v))
    return;
#ifdef _WIN32
  if (!prof_clock_init())
    return;
#endif
  lim = getenv("CVN_PROF_MAX");
  if (lim != NULL && lim[0] != '\0') {
    long n = strtol(lim, NULL, 10);
    if (n >= 1 && n <= PROF_MAX)
      g_limit = (int)n;
  }
  g_on = 1;
  atexit(prof_atexit);
}

/* --- точки входа, которые вызывает кодогенератор --------------------------- */

void cvn_prof_enter(int id) {
  prof_frame *fr;
  cvn_prof_tls *tls;
  if (!g_on) {
    if (g_checked)
      return;
    prof_init();
    if (!g_on)
      return;
  }
  tls = prof_tls();
  if (tls->depth >= PROF_DEPTH) {
    g_stack_overflow++;
    return;
  }
  if (tls->depth + 1 > g_max_depth)
    g_max_depth = tls->depth + 1;
  fr = &tls->stack[tls->depth++];
  fr->id = id;
  fr->t0 = prof_now();
  fr->child = 0;
  fr->pool = prof_current_pool();
}

void cvn_prof_exit(int id) {
  int k;
  unsigned long long now, dt, excl;
  const char *pool;
  cvn_prof_tls *tls;
  if (!g_on)
    return;
  tls = prof_tls();
  if (tls->depth <= 0) {
    g_unmatched++;
    return;
  }
  k = tls->depth - 1;
  while (k >= 0 && tls->stack[k].id != id)
    k--;
  if (k < 0) {
    /* Кадр не найден: enter не было (или longjmp паники уже снял кадр). */
    g_unmatched++;
    return;
  }
  /* Снимаем кадр k и «сирот» выше него (длинный прыжок паники). */
  tls->depth = k;
  now = prof_now();
  dt = now >= tls->stack[k].t0 ? now - tls->stack[k].t0 : 0;
  excl = dt >= tls->stack[k].child ? dt - tls->stack[k].child : 0;
  if (k > 0)
    tls->stack[k - 1].child += dt;
  pool = tls->stack[k].pool;
  if (id >= 0 && id < g_limit) {
    g_procs[id].calls++;
    g_procs[id].incl += dt;
    g_procs[id].excl += excl;
  } else {
    /* Счётный режим: времени и номеров для id сверх таблицы не держим. */
    g_overflow_calls++;
    g_overflow_incl += dt;
    g_overflow_excl += excl;
  }
  prof_pool_add(pool, dt, excl);
}
