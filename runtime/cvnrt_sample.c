/* Семплирующий профайлер (CVN_SAMPLE=1, CVN_SAMPLE_MS=10):
 * cvn-sample-1 и folded-стеки. Работает в release-сборках (не зависит от
 * debug-аллокатора); по умолчанию выключен. Семплы воркеров снимаются через
 * backtrace/CaptureStackBackTrace из общего API cvnrt_report.c с расшифровкой
 * по встроенной карте процедур. */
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
#include <windows.h>
#else
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#define SAMPLE_MAX_STACKS 4096
#define SAMPLE_MAX_PROCS 256
#define SAMPLE_FOLDED 4096

typedef struct {
  char folded[512];
  unsigned long long count;
} sample_stack;

typedef struct {
  char name[96];
  char file[256];
  int line;
  unsigned long long self;
  unsigned long long total;
} sample_proc;

static int g_sample_on = 0;
static int g_sample_checked = 0;
static int g_sample_ms = 10;
/* Периодичность: снимает стек не чаще раза в CVN_SAMPLE_MS на воркера; слоты
   последнего семпла — по номеру воркера. Прореживание вызовов (каждый 64-й)
   делает вызывающий воркер своим локальным счётчиком, чтобы в горячем пути
   не было атомика. */
#define SAMPLE_MAX_WORKERS 256
static _Atomic unsigned long long g_last_worker_us[SAMPLE_MAX_WORKERS];
static unsigned long long g_samples = 0;
static unsigned long long g_self_total = 0;
static sample_stack g_stacks[SAMPLE_MAX_STACKS];
static int g_stack_n = 0;
static sample_proc g_procs[SAMPLE_MAX_PROCS];
static int g_proc_n = 0;
static char g_folded[SAMPLE_FOLDED][256];
static int g_folded_n = 0;
static unsigned long long g_folded_counts[SAMPLE_FOLDED];
static unsigned long long g_drop_stacks = 0;
static unsigned long long g_drop_procs = 0;
static unsigned long long g_drop_folded = 0;
static int g_max_stacks = SAMPLE_MAX_STACKS;
static int g_max_procs = SAMPLE_MAX_PROCS;
static int g_max_folded = 64;
#define SAMPLE_MAX_TASKS 64
#define SAMPLE_BUCKETS 512
typedef struct { char mark[96]; unsigned long long samples; } sample_task;
static sample_task g_tasks[SAMPLE_MAX_TASKS];
static int g_task_n = 0;
static unsigned long long g_buckets[SAMPLE_BUCKETS];
static unsigned long long g_sample_start_us = 0;
static char g_sample_label[96];
static int g_sample_atexit = 0;

static int sample_truthy(const char *v) {
  if (v == NULL || v[0] == '\0')
    return 0;
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0 || strcmp(v, "off") == 0)
    return 0;
  return 1;
}

static void sample_iso_utc(char *out, size_t cap) {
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

static int sample_json_str(FILE *f, const char *s) {
  const unsigned char *p = (const unsigned char *)(s != NULL ? s : "");
  int n = 0;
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
    n++;
  }
  fputc('"', f);
  return n;
}

static void sample_map_lookup(const char *cname, char *file, size_t fcap,
                              int *line) {
  int n = 0;
  const cvn_map_proc *mp;
  while ((mp = cvn_rt_map_proc(n)) != NULL) {
    if (mp->cname != NULL && strcmp(mp->cname, cname) == 0) {
      snprintf(file, fcap, "%s", mp->file != NULL ? mp->file : "");
      *line = mp->line;
      return;
    }
    n++;
  }
}

static sample_proc *sample_proc_for(const char *name, const char *file,
                                    int line) {
  int i;
  for (i = 0; i < g_proc_n; i++) {
    if (strcmp(g_procs[i].name, name) == 0)
      return &g_procs[i];
  }
  if (g_proc_n >= g_max_procs) {
    g_drop_procs++;
    return NULL;
  }
  {
    sample_proc *p = &g_procs[g_proc_n++];
    memset(p, 0, sizeof *p);
    snprintf(p->name, sizeof p->name, "%s", name);
    if (file != NULL && file[0] != '\0') {
      snprintf(p->file, sizeof p->file, "%s", file);
      p->line = line;
    } else {
      sample_map_lookup(name, p->file, sizeof p->file, &p->line);
    }
    return p;
  }
}

static unsigned long long sample_now_us(void);
static void sample_note_stack(const char *stack, unsigned long long depth,
                              const char *self_name, const char *mark) {
  int i;
  int si = -1;
  unsigned long long total_after = 0;
  unsigned long long now;
  char buf[512];
  char *p;
  sample_proc *seen[32];
  int seen_n = 0;
  (void)depth;
  if (stack == NULL || stack[0] == '\0')
    return;
  now = sample_now_us();
  if (g_sample_start_us == 0)
    g_sample_start_us = now;
  {
    unsigned long long bslot = (now - g_sample_start_us) / 100000ULL;
    if (bslot >= SAMPLE_BUCKETS)
      bslot = SAMPLE_BUCKETS - 1;
    g_buckets[bslot]++;
  }
  if (mark != NULL && mark[0] != '\0') {
    int ti;
    for (ti = 0; ti < g_task_n; ti++) {
      if (strcmp(g_tasks[ti].mark, mark) == 0) {
        g_tasks[ti].samples++;
        break;
      }
    }
    if (ti == g_task_n && g_task_n < SAMPLE_MAX_TASKS) {
      snprintf(g_tasks[g_task_n].mark, sizeof g_tasks[g_task_n].mark, "%s", mark);
      g_tasks[g_task_n].samples = 1;
      g_task_n++;
    }
  }
  for (i = 0; i < g_stack_n; i++) {
    if (g_stacks[i].folded[0] != '\0' &&
        strcmp(g_stacks[i].folded, stack) == 0) {
      si = i;
      break;
    }
  }
  if (si < 0 && g_stack_n < g_max_stacks) {
    si = g_stack_n++;
    memset(&g_stacks[si], 0, sizeof g_stacks[si]);
    snprintf(g_stacks[si].folded, sizeof g_stacks[si].folded, "%s", stack);
  } else if (si < 0) {
    g_drop_stacks++;
  }
  if (si >= 0)
    g_stacks[si].count++;
  /* folded-строка (процедура;процедура;...); храним до 64 записей */
  for (i = 0; i < (int)g_folded_n; i++) {
    if (strcmp(g_folded[i], stack) == 0) {
      g_folded_counts[i]++;
      total_after = 1;
      break;
    }
  }
  if (!total_after) {
    if (g_folded_n < g_max_folded) {
      snprintf(g_folded[g_folded_n], sizeof g_folded[g_folded_n], "%s", stack);
      g_folded_counts[g_folded_n] = 1;
      g_folded_n++;
    } else {
      g_drop_folded++;
    }
  }
  /* Кадры стека для hotProcs: total — доля стеков, где процедура есть
     (один раз на стек); self — внутренний расшифрованный кадр (self_name).
     «external» в hotProcs не попадает. */
  snprintf(buf, sizeof buf, "%s", stack);
  p = buf;
  while (*p != '\0') {
    char *e = strchr(p, ';');
    if (e != NULL)
      *e = '\0';
    if (p[0] != '\0' && strcmp(p, "external") != 0) {
      sample_proc *sp = sample_proc_for(p, "", 0);
      if (sp != NULL) {
        int dup = 0;
        for (i = 0; i < seen_n; i++) {
          if (seen[i] == sp) {
            dup = 1;
            break;
          }
        }
        if (!dup) {
          if (seen_n < 32)
            seen[seen_n++] = sp;
          sp->total++;
        }
        if (self_name != NULL && self_name[0] != '\0' &&
            strcmp(sp->name, self_name) == 0)
          sp->self++;
      }
    }
    if (e == NULL)
      break;
    p = e + 1;
  }
}

/* Точка вызова из хоста: внешние асинхронные потоки (OS threads) снимают
   сэмплы через public API. Для воркеров фиберного исполнителя текущий стек
   подставляет провайдер cvnrt_fiber.c через cvn_sample_worker_frame. */
void cvn_sample_note(const char *folded, const char *self_name) {
  if (!g_sample_on)
    return;
  g_samples++;
  sample_note_stack(folded, 1, self_name, NULL);
}

/* Провайдер стеков воркеров регистрируется исполнителем (файл cvnrt_fiber.c):
   на Windows/Rust без встроенного карт-резолвера он возвращает 0 и семплер
   просто не получает кадры, но статистика семплов и counters остаются. */
typedef int (*cvn_sample_worker_provider_fn)(char *folded, size_t cap,
                                             char *self_name, size_t self_cap);
static cvn_sample_worker_provider_fn g_worker_provider = NULL;

void cvn_sample_set_worker_provider(cvn_sample_worker_provider_fn fn) {
  if (fn != NULL)
    g_worker_provider = fn;
}

static void sample_record_worker(const char *mark);
static int sample_default_provider(char *folded, size_t cap, char *self_name,
                                   size_t self_cap);

static unsigned long long sample_now_us(void) {
#ifdef _WIN32
  LARGE_INTEGER freq;
  LARGE_INTEGER ctr;
  QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&ctr);
  return (unsigned long long)((ctr.QuadPart / freq.QuadPart) * 1000000LL +
                              ((ctr.QuadPart % freq.QuadPart) * 1000000LL) /
                                  freq.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (unsigned long long)ts.tv_sec * 1000000ULL +
         (unsigned long long)(ts.tv_nsec / 1000);
#endif
}

/* Вызывается из worker_loop и switch_to_sched (только каждая 64-я задача/парковка
   воркера) при включённом CVN_SAMPLE: проверяет период CVN_SAMPLE_MS для этого
   воркера и по его истечении снимает семпл и учитывает метку задачи. */
void cvn_sample_worker_tick(int worker_id, const char *mark) {
  unsigned long long now, period_us, last;
  if (!g_sample_on)
    return;
  now = sample_now_us();
  period_us = (unsigned long long)g_sample_ms * 1000ULL;
  if (worker_id < 0 || worker_id >= SAMPLE_MAX_WORKERS) {
    sample_record_worker(mark);
  } else {
    last = atomic_load_explicit(&g_last_worker_us[worker_id],
                                memory_order_relaxed);
    if (last != 0 && now - last < period_us)
      return;
    atomic_store_explicit(&g_last_worker_us[worker_id], now,
                          memory_order_relaxed);
    sample_record_worker(mark);
  }
}

static void sample_record_worker(const char *mark) {
  char folded[512];
  char self[96];
  folded[0] = '\0';
  self[0] = '\0';
  if (g_worker_provider != NULL &&
      g_worker_provider(folded, sizeof folded, self, sizeof self)) {
    g_samples++;
    sample_note_stack(folded, 1, self, mark);
  } else {
    g_samples++;
    sample_note_stack("external", 1, "", mark);
  }
}

static void sample_write_json(const char *label, int live) {
  char path[1024];
  char tmppath[1040];
  char ts[40];
  const char *dir;
  const char *ph;
  FILE *f = NULL;
  int i;
  unsigned long long total_self = 0, total = 0;
  if (!g_sample_on)
    return;
  dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  sample_iso_utc(ts, sizeof ts);
  if (label == NULL)
    label = "";
  if (label[0] != '\0')
    snprintf(path, sizeof path, "%s/cvn-sample-1.%s.json", dir, label);
  else
    snprintf(path, sizeof path, "%s/cvn-sample-1.json", dir);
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
  if (f == NULL)
    return;
  for (i = 0; i < g_proc_n; i++)
    total_self += g_procs[i].self;
  for (i = 0; i < g_stack_n; i++)
    total += g_stacks[i].count;
  fputs("{\n  \"schema\": \"cvn-sample-1\",\n  \"ts\": \"", f);
  fputs(ts, f);
  fputs("\",\n  \"phase\": ", f);
  ph = cvn_ctl_phase();
  sample_json_str(f, ph != NULL ? ph : "");
  fputs(",\n  \"label\": ", f);
  sample_json_str(f, label);
  fprintf(f,
          ",\n  \"periodMs\": %d,\n  \"samples\": %llu,\n"
          "  \"hotProcs\": [",
          g_sample_ms, g_samples);
  for (i = 0; i < g_proc_n; i++) {
    double self_pct = g_samples > 0
                          ? (double)g_procs[i].self / (double)g_samples * 100.0
                          : 0.0;
    double total_pct = g_samples > 0
                           ? (double)g_procs[i].total / (double)g_samples *
                                 100.0
                           : 0.0;
    fputs(i > 0 ? ",\n    " : "\n    ", f);
    fputs("{ \"name\": ", f);
    sample_json_str(f, g_procs[i].name);
    fputs(", \"file\": ", f);
    sample_json_str(f, g_procs[i].file);
    fprintf(f,
            ", \"line\": %d, \"selfPct\": %.1f, \"totalPct\": %.1f }",
            g_procs[i].line, self_pct, total_pct);
  }
  if (g_proc_n > 0)
    fputs("\n  ", f);
  fputs("],\n  \"stacks\": [", f);
  for (i = 0; i < g_stack_n; i++) {
    double share = g_samples > 0
                       ? (double)g_stacks[i].count / (double)g_samples * 100.0
                       : 0.0;
    fputs(i > 0 ? ",\n    " : "\n    ", f);
    fputs("{ \"frames\": [", f);
    {
      const char *s = g_stacks[i].folded;
      int first = 1;
      while (*s != '\0') {
        const char *e = strchr(s, ';');
        size_t len = e != NULL ? (size_t)(e - s) : strlen(s);
        char tok[128];
        size_t l = len < sizeof tok - 1 ? len : sizeof tok - 1;
        memcpy(tok, s, l);
        tok[l] = '\0';
        if (!first)
          fputs(", ", f);
        first = 0;
        sample_json_str(f, tok);
        if (e == NULL)
          break;
        s = e + 1;
      }
    }
    fputs("], ", f);
    fprintf(f, "\"count\": %llu, \"share\": %.1f }", g_stacks[i].count, share);
  }
  if (g_stack_n > 0)
    fputs("\n  ", f);
  fputs("],\n  \"folded\": [", f);
  for (i = 0; i < (int)g_folded_n; i++) {
    fputs(i > 0 ? ",\n    " : "\n    ", f);
    fputs("{ \"stack\": ", f);
    sample_json_str(f, g_folded[i]);
    fprintf(f, ", \"count\": %llu }", g_folded_counts[i]);
  }
  if (g_folded_n > 0)
    fputs("\n  ", f);
  fputs("]", f);
  if (g_drop_stacks > 0 || g_drop_procs > 0 || g_drop_folded > 0)
    fprintf(f,
            ",\n  \"truncated\": { \"stacks\": %llu, \"procs\": %llu, "
            "\"folded\": %llu }",
            g_drop_stacks, g_drop_procs, g_drop_folded);
  fputs(",\n  \"byTask\": [", f);
  for (i = 0; i < g_task_n; i++) {
    fputs(i > 0 ? ",\n    " : "\n    ", f);
    fputs("{ \"mark\": ", f);
    sample_json_str(f, g_tasks[i].mark);
    fprintf(f, ", \"samples\": %llu }", g_tasks[i].samples);
  }
  if (g_task_n > 0)
    fputs("\n  ", f);
  fputs("],\n  \"timeBuckets\": [", f);
  {
    int firstb = 1;
    for (i = 0; i < SAMPLE_BUCKETS; i++) {
      if (g_buckets[i] == 0)
        continue;
      fputs(firstb ? "\n    " : ",\n    ", f);
      firstb = 0;
      fprintf(f, "{ \"tMs\": %d, \"samples\": %llu }", i * 100,
              g_buckets[i]);
    }
    if (!firstb)
      fputs("\n  ", f);
  }
  fputs("],\n  \"counters\": {", f);
  {
    const char *names[16];
    unsigned long long vals[16];
    int n = cvn_report_stats_snapshot(names, vals, 16);
    int k;
    for (k = 0; k < n; k++) {
      fputs(k > 0 ? ", " : " ", f);
      sample_json_str(f, names[k]);
      fprintf(f, ": %llu", vals[k]);
    }
    if (n > 0)
      fputs(" ", f);
  }
  fputs("} }\n", f);
  fclose(f);
  if (cvn_ctl_atomic_replace(tmppath, path) != 0)
    remove(tmppath);
  (void)total_self;
  (void)total;
  if (live) {
    char fpath[1024];
    FILE *ff;
    if (label[0] != '\0')
      snprintf(fpath, sizeof fpath, "%s/cvn-sample-1.%s.folded", dir, label);
    else
      snprintf(fpath, sizeof fpath, "%s/cvn-sample-1.folded", dir);
    ff = fopen(fpath, "wb");
    if (ff != NULL) {
      for (i = 0; i < (int)g_folded_n; i++)
        fprintf(ff, "%s %llu\n", g_folded[i], g_folded_counts[i]);
      fclose(ff);
    }
  }
}

int cvn_sample_dump(const char *label) {
  if (!g_sample_checked)
    cvn_sample_init();
  if (!g_sample_on)
    return -1;
  if (label != NULL)
    snprintf(g_sample_label, sizeof g_sample_label, "%s", label);
  sample_write_json(label != NULL ? label : "", 1);
  return 0;
}

static void sample_atexit(void) { sample_write_json("", 0); }

void cvn_sample_init(void) {
  const char *v;
  if (g_sample_checked)
    return;
  g_sample_checked = 1;
  v = getenv("CVN_SAMPLE");
  if (!sample_truthy(v))
    return;
  {
    const char *ms = getenv("CVN_SAMPLE_MS");
    int n;
    if (ms != NULL && ms[0] != '\0') {
      n = atoi(ms);
      if (n > 0)
        g_sample_ms = n;
    }
    n = 0;
    if (getenv("CVN_SAMPLE_MAX_STACKS") != NULL)
      n = atoi(getenv("CVN_SAMPLE_MAX_STACKS"));
    if (n > 0 && n <= SAMPLE_MAX_STACKS) g_max_stacks = n;
    n = 0;
    if (getenv("CVN_SAMPLE_MAX_PROCS") != NULL)
      n = atoi(getenv("CVN_SAMPLE_MAX_PROCS"));
    if (n > 0 && n <= SAMPLE_MAX_PROCS) g_max_procs = n;
    n = 0;
    if (getenv("CVN_SAMPLE_FOLDED") != NULL)
      n = atoi(getenv("CVN_SAMPLE_FOLDED"));
    if (n > 0 && n <= SAMPLE_FOLDED) g_max_folded = n;
  }
  g_sample_on = 1;
  if (!g_sample_atexit) {
    atexit(sample_atexit);
    g_sample_atexit = 1;
  }
}

int cvn_sample_enabled(void) {
  if (!g_sample_checked)
    cvn_sample_init();
  return g_sample_on;
}

int cvn_sample_period_ms(void) { return g_sample_ms; }

void cvn_sample_tick(void) {
  if (!g_sample_on)
    return;
  sample_record_worker(NULL);
}

/* Встроенный провайдер по умолчанию: снимает стек текущего потока (main или
   OS-поток) и расшифровывает кадры по встроенной карте процедур. Воркеры
   фиберного исполнителя подменяют его своим провайдером из cvnrt_fiber.c. */
static int sample_default_provider(char *folded, size_t cap, char *self_name,
                                   size_t self_cap) {
  void *frames[16];
  int n = cvn_report_backtrace(frames, 16);
  int i;
  size_t used = 0;
  const cvn_map_proc *self_mp = NULL;
  if (n <= 0 || folded == NULL || cap == 0)
    return 0;
  folded[0] = '\0';
  for (i = 0; i < n && used + 1 < cap; i++) {
    const cvn_map_proc *mp = NULL;
    unsigned long long a = (unsigned long long)(uintptr_t)frames[i];
    const char *name = "external";
    size_t len;
    if (cvn_report_resolve(a, &mp) && mp != NULL && mp->cname != NULL) {
      name = mp->cname;
      if (self_mp == NULL)
        self_mp = mp;
    }
    len = strlen(name);
    if (used > 0 && used + 1 < cap)
      folded[used++] = ';';
    if (used + len >= cap)
      len = cap - used - 1;
    memcpy(folded + used, name, len);
    used += len;
    folded[used] = '\0';
  }
  if (self_mp != NULL && self_name != NULL && self_cap > 0) {
    size_t l = strlen(self_mp->cname);
    if (l >= self_cap)
      l = self_cap - 1;
    memcpy(self_name, self_mp->cname, l);
    self_name[l] = '\0';
  } else if (self_name != NULL && self_cap > 0) {
    self_name[0] = '\0';
  }
  return used > 0;
}

/* Публичная точка для воркеров/хоста: отметить один семпл и вернуть
   динамический стек по умолчанию, если провайдер не задан. */
void cvn_sample_host_tick(void) {
  if (!g_sample_on)
    return;
  sample_record_worker(NULL);
}

void cvn_sample_add_self(const char *self_name) {
  sample_proc *sp;
  if (self_name == NULL || self_name[0] == '\0')
    return;
  sp = sample_proc_for(self_name, "", 0);
  if (sp != NULL) {
    sp->self++;
    g_self_total++;
  }
}

unsigned long long cvn_sample_self_total(void) { return g_self_total; }

__attribute__((constructor)) static void sample_ctor(void) {
  if (g_worker_provider == NULL)
    g_worker_provider = sample_default_provider;
}
