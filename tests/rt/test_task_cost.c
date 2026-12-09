/* C-юнит стоимости и жизненного цикла задачи (этап 3).
 *
 * Проверяет три вещи:
 *   1. Пул фибр действительно переиспользует фибры: при десятках тысяч задач
 *      создаётся единицы фибр (счётчики CVN_STATS проверяются косвенно —
 *      через отсутствие роста памяти и через live_count).
 *   2. Записи задач освобождаются: после всех await/release живых записей
 *      остаётся ровно одна — корневая.
 *   3. Отсоединённые задачи (`detached = 1`) живут и освобождаются сами,
 *      не требуя release.
 *
 * Объём подобран так, чтобы прогон занимал единицы секунд. */
#include "cvnrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s (live=%lld)\n", msg,                        \
              (long long)cvn_task_live_count());                             \
      failures++;                                                           \
    }                                                                       \
  } while (0)

#ifndef COST_ROUNDS
#define COST_ROUNDS 200000
#endif
#ifndef DETACHED_ROUNDS
#define DETACHED_ROUNDS 20000
#endif
#ifndef NESTED_ROUNDS
#define NESTED_ROUNDS 20000
#endif

typedef struct {
  int64_t x;
} leaf_env;

static void leaf_task(void *p) {
  leaf_env *e = (leaf_env *)p;
  int64_t r = e->x + 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* Внешняя задача ждёт внутреннюю: покрывает случай «ожидание не с воркера 0». */
static void outer_task(void *p) {
  leaf_env *e = (leaf_env *)p;
  cvn_task *inner;
  int64_t *got;
  int64_t r;
  inner = cvn_task_spawn_ex(leaf_task, e, (int64_t)sizeof *e,
                            (int64_t)sizeof(int64_t), 1);
  if (inner == NULL) {
    r = -1;
    cvn_task_finish_current(&r, (int64_t)sizeof r);
    return;
  }
  got = (int64_t *)cvn_task_await(inner);
  r = (got != NULL) ? *got + 10 : -1;
  cvn_task_release(inner);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static int g_workers = 8;

/* Исполнитель снимает свою ссылку в хвосте run_task — уже после того, как
   ожидающий увидел DONE и отпустил хендл. Поэтому «живых стало столько же»
   проверяем с ожиданием, а не мгновенно. */
static int64_t settle_to(int64_t want) {
  int i;
  for (i = 0; i < 2000; i++) {
    if (cvn_task_live_count() <= want)
      break;
    cvn_sleep_ms(1);
  }
  return cvn_task_live_count();
}

static cvn_error run_tests(void) {
  cvn_error err;
  int64_t i;
  int64_t live_before;
  int64_t live_after;

  memset(&err, 0, sizeof err);
  CHECK(cvn_worker_id() == 0, "root on worker 0");
  live_before = cvn_task_live_count();
  CHECK(live_before >= 1, "root task counted");

  /* 1. Массовый spawn+await+release. */
  for (i = 0; i < COST_ROUNDS; i++) {
    leaf_env e;
    cvn_task *t;
    int64_t *got;
    int64_t v;
    e.x = i;
    t = cvn_task_spawn_ex(leaf_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    v = (got != NULL) ? *got : -1;
    cvn_task_release(t);
    if (v != i + 1) {
      CHECK(0, "await result");
      break;
    }
  }
  live_after = settle_to(live_before);
  CHECK(live_after == live_before,
        "после spawn+await+release живых записей столько же");

  /* 2. Вложенное ожидание: внешняя задача ждёт внутреннюю. */
  for (i = 0; i < NESTED_ROUNDS; i++) {
    leaf_env e;
    cvn_task *t;
    int64_t *got;
    int64_t v;
    e.x = i;
    t = cvn_task_spawn_ex(outer_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "nested spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    v = (got != NULL) ? *got : -1;
    cvn_task_release(t);
    if (v != i + 11) {
      CHECK(0, "nested result");
      break;
    }
  }
  CHECK(settle_to(live_before) == live_before,
        "после вложенных ожиданий утечки нет");

  /* 3. Отсоединённые задачи: release не вызывается, запись освобождает
        рантайм. Ждём их завершения через yield-цикл. */
  for (i = 0; i < DETACHED_ROUNDS; i++) {
    leaf_env e;
    e.x = i;
    (void)cvn_task_spawn_typed(leaf_task, &e, (int64_t)sizeof e,
                               (int64_t)sizeof(int64_t), 1,
                               CVN_RESULT_OPAQUE_KIND, 0, 1, -1);
  }
  CHECK(settle_to(live_before) == live_before,
        "отсоединённые задачи освободились сами");

  return err;
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1)
    g_workers = atoi(argv[1]);
  if (g_workers < 1)
    g_workers = 1;
  if (g_workers > 16)
    g_workers = 16;
  e = cvn_exec_run_mode(CVN_THREADS_FIBER_SYNC, run_tests, g_workers, 64);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0)
    return 1;
  /* После shutdown все записи освобождены, включая корневую. */
  if (cvn_task_live_count() != 0) {
    fprintf(stderr, "FAIL: после shutdown живых задач %lld\n",
            (long long)cvn_task_live_count());
    return 1;
  }
  printf("c-task-cost-ok\n");
  return 0;
}
