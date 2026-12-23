/* Счётчики fiber-исполнителя (см. cvnrt_stats.h). */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_stats.h"
#include "cvnrt.h"
#include "cvnrt_report.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <direct.h>
#else
#include <sys/stat.h>
#endif

int cvn_stats_enabled = 0;

static int g_stats_json = 0;
static _Atomic uint64_t g_counters[CVN_ST_COUNT];

/* Снимок hot-allocations из debug-аллокатора: символ определён в
   cvnrt_debug.c; в сборке без него — NULL (hotAllocations пуст). Weak, чтобы
   cvnrt_stats.c не тянул cvnrt_debug.c и наоборот. */
#if defined(__GNUC__) || defined(__clang__)
extern int cvn_dbg_hot_snapshot(cvn_stats_hot_alloc *out, int max)
    __attribute__((weak));
extern void cvn_dbg_hot_stats(int *total, int *dropped)
    __attribute__((weak));
#endif

static void stats_json_str(FILE *f, const char *s) {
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

static int stats_truthy(const char *v) {
  if (v == NULL || v[0] == '\0')
    return 0;
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0 || strcmp(v, "off") == 0)
    return 0;
  return 1;
}

static uint64_t stats_get(int counter);

static int report_stats_fill(const char **names, unsigned long long *vals,
                             int max) {
  static const struct {
    const char *name;
    int counter;
  } map[] = {
      {"spawns", CVN_ST_SPAWNS},
      {"tasksDone", CVN_ST_TASKS_DONE},
      {"parks", CVN_ST_PARKS},
      {"contextSwitches", CVN_ST_CONTEXT_SWITCHES},
      {"steals", CVN_ST_STEALS},
      {"fdWaits", CVN_ST_FD_WAITS},
      {"fdConflicts", CVN_ST_FD_CONFLICTS},
      {"watchdogHits", CVN_ST_WATCHDOG_HITS},
  };
  int i;
  int n = (int)(sizeof map / sizeof map[0]);
  if (n > max)
    n = max;
  for (i = 0; i < n; i++) {
    names[i] = map[i].name;
    vals[i] = (unsigned long long)stats_get(map[i].counter);
  }
  return n;
}

void cvn_stats_init(void) {
  const char *v;
  int i;
  for (i = 0; i < CVN_ST_COUNT; i++)
    atomic_init(&g_counters[i], 0);
  v = getenv("CVN_STATS");
  cvn_stats_enabled = stats_truthy(v);
  g_stats_json = (v != NULL && strcmp(v, "json") == 0) ? 1 : 0;
  cvn_report_set_stats_fn(report_stats_fill);
}

void cvn_stats_bump(int counter) {
  if (counter < 0 || counter >= CVN_ST_COUNT)
    return;
  (void)atomic_fetch_add_explicit(&g_counters[counter], 1u,
                                  memory_order_relaxed);
}

static uint64_t stats_get(int counter) {
  if (counter < 0 || counter >= CVN_ST_COUNT)
    return 0;
  return (uint64_t)atomic_load_explicit(&g_counters[counter],
                                        memory_order_relaxed);
}

void cvn_stats_print(FILE *f, int workers, int stack_kb) {
  if (f == NULL || !cvn_stats_enabled)
    return;
  fprintf(f,
          "cvn-stats v=1 workers=%d stack_kb=%d spawns=%llu "
          "spawned_serial=%llu spawned_parallel=%llu "
          "tasks_run_serial=%llu tasks_run_parallel=%llu tasks_done=%llu "
          "parks=%llu switches=%llu loop_rounds=%llu wake_writes=%llu "
          "waiter_wakes=%llu steals=%llu fibers_created=%llu "
          "fibers_reused=%llu tasks_freed=%llu idle_wakes=%llu "
          "fd_waits=%llu fd_regs=%llu fd_lookups=%llu fd_probes=%llu "
          "fd_conflicts=%llu io_polls=%llu loop_cmds=%llu "
          "pools=%d pool_cross=%llu watchdog_hits=%llu pool_depth_total=%llu\n",
          workers, stack_kb,
          (unsigned long long)stats_get(CVN_ST_SPAWNS),
          (unsigned long long)stats_get(CVN_ST_SPAWNED_SERIAL),
          (unsigned long long)stats_get(CVN_ST_SPAWNED_PARALLEL),
          (unsigned long long)stats_get(CVN_ST_TASKS_RUN_SERIAL),
          (unsigned long long)stats_get(CVN_ST_TASKS_RUN_PARALLEL),
          (unsigned long long)stats_get(CVN_ST_TASKS_DONE),
          (unsigned long long)stats_get(CVN_ST_PARKS),
          (unsigned long long)stats_get(CVN_ST_CONTEXT_SWITCHES),
          (unsigned long long)stats_get(CVN_ST_LOOP_ROUNDS),
          (unsigned long long)stats_get(CVN_ST_WAKE_WRITES),
          (unsigned long long)stats_get(CVN_ST_WAITER_WAKES),
          (unsigned long long)stats_get(CVN_ST_STEALS),
          (unsigned long long)stats_get(CVN_ST_FIBERS_CREATED),
          (unsigned long long)stats_get(CVN_ST_FIBERS_REUSED),
          (unsigned long long)stats_get(CVN_ST_TASKS_FREED),
          (unsigned long long)stats_get(CVN_ST_IDLE_WAKES),
          (unsigned long long)stats_get(CVN_ST_FD_WAITS),
          (unsigned long long)stats_get(CVN_ST_FD_REGS),
          (unsigned long long)stats_get(CVN_ST_FD_LOOKUPS),
          (unsigned long long)stats_get(CVN_ST_FD_PROBES),
          (unsigned long long)stats_get(CVN_ST_FD_CONFLICTS),
          (unsigned long long)stats_get(CVN_ST_IO_POLLS),
          (unsigned long long)stats_get(CVN_ST_LOOP_CMDS),
          cvn_pool_count(),
          (unsigned long long)stats_get(CVN_ST_POOL_CROSS),
          (unsigned long long)stats_get(CVN_ST_WATCHDOG_HITS),
          (unsigned long long)cvn_pool_depth_total());
  fflush(f);
}

/* CVN_STATS=json: cvn-stats.json (схема cvn-stats-1) — опись счётчиков и
   готовые гипотезы по подозрительным паттернам. Каталог: CVN_REPORT_DIR
   (по умолчанию build/). */
void cvn_stats_write_json(int workers, int stack_kb) {
  static const struct {
    const char *name;
    int counter;
  } map[] = {
      {"spawns", CVN_ST_SPAWNS},
      {"spawnedSerial", CVN_ST_SPAWNED_SERIAL},
      {"spawnedParallel", CVN_ST_SPAWNED_PARALLEL},
      {"tasksRunSerial", CVN_ST_TASKS_RUN_SERIAL},
      {"tasksRunParallel", CVN_ST_TASKS_RUN_PARALLEL},
      {"tasksDone", CVN_ST_TASKS_DONE},
      {"parks", CVN_ST_PARKS},
      {"contextSwitches", CVN_ST_CONTEXT_SWITCHES},
      {"loopRounds", CVN_ST_LOOP_ROUNDS},
      {"wakeWrites", CVN_ST_WAKE_WRITES},
      {"waiterWakes", CVN_ST_WAITER_WAKES},
      {"steals", CVN_ST_STEALS},
      {"fibersCreated", CVN_ST_FIBERS_CREATED},
      {"fibersReused", CVN_ST_FIBERS_REUSED},
      {"tasksFreed", CVN_ST_TASKS_FREED},
      {"idleWakes", CVN_ST_IDLE_WAKES},
      {"fdWaits", CVN_ST_FD_WAITS},
      {"fdRegs", CVN_ST_FD_REGS},
      {"fdLookups", CVN_ST_FD_LOOKUPS},
      {"fdProbes", CVN_ST_FD_PROBES},
      {"fdConflicts", CVN_ST_FD_CONFLICTS},
      {"ioPolls", CVN_ST_IO_POLLS},
      {"loopCmds", CVN_ST_LOOP_CMDS},
      {"poolCross", CVN_ST_POOL_CROSS},
      {"watchdogHits", CVN_ST_WATCHDOG_HITS},
  };
  char path[1024];
  const char *dir;
  FILE *f;
  size_t i, n;
  unsigned long long fd_conf, steals, par, wd;
  int any = 0;
  if (!cvn_stats_enabled || !g_stats_json)
    return;
  dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  snprintf(path, sizeof path, "%s/cvn-stats.json", dir);
  f = fopen(path, "wb");
  if (f == NULL) {
#ifdef _WIN32
    (void)_mkdir(dir);
#else
    (void)mkdir(dir, 0755);
#endif
    f = fopen(path, "wb");
  }
  if (f == NULL)
    return;
  fprintf(f,
          "{\n  \"schema\": \"cvn-stats-1\",\n  \"workers\": %d,\n"
          "  \"stackKb\": %d,\n  \"pools\": %d,\n  \"poolDepthTotal\": %llu,\n"
          "  \"counters\": {\n",
          workers, stack_kb, cvn_pool_count(),
          (unsigned long long)cvn_pool_depth_total());
  n = sizeof map / sizeof map[0];
  for (i = 0; i < n; i++) {
    fprintf(f, "    \"%s\": %llu%s\n", map[i].name,
            (unsigned long long)stats_get(map[i].counter),
            i + 1 < n ? "," : "");
  }
  fputs("  },\n  \"hotAllocations\": [", f);
  {
    cvn_stats_hot_alloc hot[16];
    int hn = 0, hi;
    int trunc_hot = 0;
    int hot_total = 0, hot_dropped = 0;
    if (cvn_dbg_hot_snapshot != NULL)
      hn = cvn_dbg_hot_snapshot(hot, 16);
    if (hn > 16)
      hn = 16;
#if defined(__GNUC__) || defined(__clang__)
    if (cvn_dbg_hot_stats != NULL)
      cvn_dbg_hot_stats(&hot_total, &hot_dropped);
#endif
    if (hot_total > hn)
      trunc_hot += hot_total - hn;
    trunc_hot += hot_dropped;
    for (hi = 0; hi < hn; hi++) {
      fputs(hi > 0 ? ",\n    " : "\n    ", f);
      fputs("{ \"site\": ", f);
      stats_json_str(f, hot[hi].site);
      fputs(", \"tag\": ", f);
      stats_json_str(f, hot[hi].tag);
      fprintf(f, ", \"count\": %llu, \"bytes\": %llu }",
              hot[hi].count, hot[hi].bytes);
    }
    if (hn > 0)
      fputs("\n  ", f);
    fputs("]", f);
    if (trunc_hot > 0)
      fprintf(f, ",\n  \"truncated\": { \"hotAllocations\": %d }", trunc_hot);
  }
  fputs(",\n  \"hypotheses\": [", f);
  fd_conf = (unsigned long long)stats_get(CVN_ST_FD_CONFLICTS);
  steals = (unsigned long long)stats_get(CVN_ST_STEALS);
  par = (unsigned long long)stats_get(CVN_ST_SPAWNED_PARALLEL);
  wd = (unsigned long long)stats_get(CVN_ST_WATCHDOG_HITS);
  if (fd_conf > 0) {
    fputs(any ? ",\n    " : "\n    ", f);
    fprintf(f,
            "{ \"id\": \"fd-conflicts\", \"text\": \"fdConflicts=%llu: "
            "несколько задач ждут один дескриптор — проверьте один цикл "
            "ожидания (event loop) вместо отдельных ожиданий\" }",
            fd_conf);
    any = 1;
  }
  if (steals == 0 && par > 0) {
    fputs(any ? ",\n    " : "\n    ", f);
    fprintf(f,
            "{ \"id\": \"steals-zero\", \"text\": \"steals=0 при "
            "spawnedParallel=%llu: воркеры не крадут работу с чужих дек — "
            "проверьте размер пула и миграцию задач\" }",
            par);
    any = 1;
  }
  if (wd > 0) {
    fputs(any ? ",\n    " : "\n    ", f);
    fprintf(f,
            "{ \"id\": \"watchdog-hits\", \"text\": \"watchdogHits=%llu: "
            "задача держала воркер дольше порога — смотрите cvn-report.json "
            "(reason watchdog) и поле fibers\" }",
            wd);
    any = 1;
  }
  if (any)
    fputs("\n  ", f);
  fputs("]\n}\n", f);
  fclose(f);
}
