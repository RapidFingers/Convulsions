/* Счётчики fiber-исполнителя (см. cvnrt_stats.h). */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_stats.h"
#include "cvnrt.h"
#include "cvnrt_report.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

int cvn_stats_enabled = 0;

static _Atomic uint64_t g_counters[CVN_ST_COUNT];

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
