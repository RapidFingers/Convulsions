/* C-юнит p4-2: несколько serial-лейнов через конфигурацию доменов.
 *
 * Три домена (main, db, net) получают собственные воркеры и собственный
 * serial-lane. Impure-задачи db и net обязаны исполняться одновременно на
 * разных лейнах: если бы лейн был один на процесс, первая задача заблокировала
 * бы вторую до таймаута.
 */
#include "cvnrt.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;

#define CHECK(cond, msg)                                                     \
  do {                                                                       \
    if (!(cond)) {                                                           \
      fprintf(stderr, "FAIL: %s\n", msg);                                    \
      failures++;                                                            \
    }                                                                        \
  } while (0)

static const cvn_pool_spec g_lanes_specs[] = {
    {"main", 0}, {"db", 1}, {"net", 1}};
#define LANE_MAIN 0
#define LANE_DB 1
#define LANE_NET 2

static _Atomic int g_db_started;
static _Atomic int g_net_started;
static _Atomic int g_overlap;
static int g_main_worker = -1;
static int g_db_worker = -1;
static int g_net_worker = -1;

static void lane_spin_until(_Atomic int *flag) {
  long limit = 50000000L;
  while (!atomic_load_explicit(flag, memory_order_acquire) && limit > 0)
    limit--;
}

static void db_lane_task(void *p) {
  int64_t r = 0;
  (void)p;
  atomic_store_explicit(&g_db_started, 1, memory_order_release);
  lane_spin_until(&g_net_started);
  g_db_worker = cvn_worker_id();
  if (atomic_load_explicit(&g_net_started, memory_order_acquire))
    atomic_store_explicit(&g_overlap, 1, memory_order_release);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void net_lane_task(void *p) {
  int64_t r = 0;
  (void)p;
  atomic_store_explicit(&g_net_started, 1, memory_order_release);
  lane_spin_until(&g_db_started);
  g_net_worker = cvn_worker_id();
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static cvn_error run_tests(void) {
  cvn_task *db;
  cvn_task *net;
  g_main_worker = cvn_worker_id();
  atomic_store_explicit(&g_db_started, 0, memory_order_relaxed);
  atomic_store_explicit(&g_net_started, 0, memory_order_relaxed);
  atomic_store_explicit(&g_overlap, 0, memory_order_relaxed);

  CHECK(cvn_pool_count() == 3, "three domains configured");
  CHECK(cvn_pool_size(LANE_MAIN) == 2, "main got residual workers");
  CHECK(cvn_pool_size(LANE_DB) == 1, "db got one worker");
  CHECK(cvn_pool_size(LANE_NET) == 1, "net got one worker");

  db = cvn_task_spawn_typed(db_lane_task, NULL, 0, (int64_t)sizeof(int),
                            0, CVN_RESULT_OPAQUE_KIND, 0, 0, LANE_DB);
  net = cvn_task_spawn_typed(net_lane_task, NULL, 0, (int64_t)sizeof(int),
                             0, CVN_RESULT_OPAQUE_KIND, 0, 0, LANE_NET);
  CHECK(db != NULL && net != NULL, "spawn impure tasks on two lanes");
  if (db != NULL) {
    (void)cvn_task_await(db);
    cvn_task_release(db);
  }
  if (net != NULL) {
    (void)cvn_task_await(net);
    cvn_task_release(net);
  }
  CHECK(g_main_worker == 0, "main root stays on main lane");
  CHECK(g_db_worker == 2, "db impure task runs on db lane worker 2");
  CHECK(g_net_worker == 3, "net impure task runs on net lane worker 3");
  CHECK(atomic_load(&g_overlap) == 1,
        "db and net impure tasks overlap on separate lanes");
  printf("multi_lanes_main=%d db=%d net=%d overlap=%d\n",
         g_main_worker, g_db_worker, g_net_worker,
         atomic_load(&g_overlap));
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  int workers = 4;
  cvn_error e;
  if (argc > 1 && atoi(argv[1]) >= 4)
    workers = atoi(argv[1]);
  e = cvn_exec_run_pools(CVN_THREADS_FIBER, run_tests, workers, 64,
                         g_lanes_specs, 3);
  if (e.code != 0 || failures != 0)
    return 1;
  CHECK(cvn_pool_count() == 0 && cvn_pool_id() == -1,
        "pools released after executor");
  printf("c-multi-lanes-ok\n");
  return 0;
}
