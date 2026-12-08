/* C-юнит протокола парковки: spawn/await, вложенные await и yield
   прогоняются десятками тысяч раз, чтобы гонка в окне «разбудили, пока задача
   ещё исполняется» имела шанс проявиться.

   Задачи порождаются с no_lock = 1, то есть исполняются на воркерах 1..N-1:
   именно там await вызывается не с serial lane. Инварианты рантайма
   («enqueue non-ready task», «double enqueue», «stale pending on resume»)
   при любом нарушении протокола завершают процесс кодом 3 — поэтому падение
   здесь означает гонку, а не просто неверную сумму. */
#include "cvnrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

/* Сколько циклов каждого вида. Объём подобран так, чтобы прогон занимал
   единицы секунд: тест живёт внутри общего набора, а не отдельным бенчмарком.
   Суммарно это ~100 000 циклов парковки/пробуждения за один прогон.
   ВНИМАНИЕ: sleep(1) на Windows стоит ~16 мс (гранулярность таймера
   condition variable ~15.6 мс), поэтому таких циклов мало. */
#ifndef FLAT_ROUNDS
#define FLAT_ROUNDS 70000
#endif
#ifndef NESTED_ROUNDS
#define NESTED_ROUNDS 14000
#endif
#ifndef SLEEP0_ROUNDS
#define SLEEP0_ROUNDS 3000
#endif
#ifndef SLEEP1_ROUNDS
#define SLEEP1_ROUNDS 16
#endif
#ifndef YIELD_ROUNDS
#define YIELD_ROUNDS 4000
#endif

/* ---------- плоский цикл: spawn → await ---------- */

typedef struct {
  int64_t x;
} leaf_env;

static void leaf_task(void *p) {
  leaf_env *e = (leaf_env *)p;
  int64_t r = e->x + 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* ---------- вложенный цикл: задача, которая сама спавнит и ждёт ---------- */

typedef struct {
  int64_t x;
  int *observed_outer;
  int *observed_inner;
} outer_env;

static void inner_task(void *p) {
  outer_env *e = (outer_env *)p;
  int64_t r;
  /* Воркер записывает сам исполнитель, а не спавнящий: иначе проверка
     «вложенный await произошёл вне лейна» тавтологична. */
  if (e->observed_inner != NULL)
    *e->observed_inner = cvn_worker_id();
  r = e->x * 2;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static void outer_task(void *p) {
  outer_env *e = (outer_env *)p;
  cvn_task *inner;
  int64_t *got;
  int64_t r;
  if (e->observed_outer != NULL)
    *e->observed_outer = cvn_worker_id();
  inner = cvn_task_spawn_ex(inner_task, e, (int64_t)sizeof *e,
                            (int64_t)sizeof(int64_t), 1);
  if (inner == NULL) {
    r = -1;
    cvn_task_finish_current(&r, (int64_t)sizeof r);
    return;
  }
  got = (int64_t *)cvn_task_await(inner);
  r = (got != NULL) ? *got + 1 : -1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* ---------- уступка (yield) внутри задачи ----------
   С этапа 4 это не круг через event loop, а самопостановка в хвост локальной
   очереди; счётчики парковок при этом растут. */

typedef struct {
  int rounds;
} yield_env;

static void yield_task(void *p) {
  yield_env *e = (yield_env *)p;
  int i;
  int64_t r;
  for (i = 0; i < e->rounds; i++)
    cvn_task_yield();
  r = e->rounds;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* ---------- yield и таймер внутри задачи ---------- */

typedef struct {
  int64_t ms;
} sleep_env;

static void sleep_task(void *p) {
  sleep_env *e = (sleep_env *)p;
  int64_t r = 0;
  cvn_sleep_ms(e->ms);
  r = e->ms + 1;
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

static int g_workers = 8;

static cvn_error run_tests(void) {
  cvn_error err;
  int64_t i;
  int observed_outer = -1;
  int observed_inner = -1;

  memset(&err, 0, sizeof err);
  CHECK(cvn_worker_id() == 0, "root on worker 0");

  /* 1. Плоский spawn+await: каждая пара — парковка и пробуждение. */
  for (i = 0; i < FLAT_ROUNDS; i++) {
    leaf_env e;
    cvn_task *t;
    int64_t *got;
    e.x = i;
    t = cvn_task_spawn_ex(leaf_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "flat spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    {
      int bad = (got == NULL) || (*got != i + 1);
      cvn_task_release(t); /* хендл линеен: результат уже прочитан */
      if (bad) {
        CHECK(0, "flat await result");
        break;
      }
    }
  }

  /* 2. Вложенность: await вызывается с воркера != 0, то есть не с лейна.
     С этапа 5 воркер 0 берёт своего нефибрового ребёнка из слота runnext,
     поэтому «просто spawn outer» исполнился бы на лейне. Чтобы проверять
     именно ожидание вне лейна, перед outer ставится serial-блокиратор: он
     занимает runnext лейна, outer уходит в общую очередь и исполняется на
     параллельном воркере, а блокиратор отрабатывает на лейне, пока корень
     припаркован в await. Проверка детерминированная, без опоры на тайминги. */
  for (i = 0; i < NESTED_ROUNDS; i++) {
    outer_env e;
    leaf_env be;
    cvn_task *t;
    cvn_task *blocker = NULL;
    int64_t *got;
    memset(&e, 0, sizeof e);
    e.x = i;
    e.observed_outer = &observed_outer;
    e.observed_inner = &observed_inner;
    if (g_workers > 1) {
      be.x = i;
      /* no_lock = 0: impure-задача привязана к лейну и попадает в его слот. */
      blocker = cvn_task_spawn_ex(leaf_task, &be, (int64_t)sizeof be,
                                  (int64_t)sizeof(int64_t), 0);
      if (blocker == NULL) {
        CHECK(0, "nested blocker spawn");
        break;
      }
    }
    t = cvn_task_spawn_ex(outer_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      if (blocker != NULL)
        cvn_task_release(blocker);
      CHECK(0, "nested spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    {
      int bad = (got == NULL) || (*got != i * 2 + 1);
      cvn_task_release(t);
      if (bad) {
        if (blocker != NULL)
          cvn_task_release(blocker);
        CHECK(0, "nested await result");
        break;
      }
    }
    if (blocker != NULL) {
      int64_t *bgot = (int64_t *)cvn_task_await(blocker);
      int bad = (bgot == NULL) || (*bgot != i + 1);
      cvn_task_release(blocker);
      if (bad) {
        CHECK(0, "nested blocker result");
        break;
      }
    }
  }
  if (NESTED_ROUNDS > 0) {
    /* Блокиратор держал слот лейна, поэтому outer обязан был исполниться вне
       его, а inner — на воркере-исполнителе outer. Раньше здесь стояло
       условие, которое проходило при любых значениях (тавтология). */
    CHECK(observed_outer >= 0, "nested outer ran");
    if (g_workers > 1) {
      CHECK(observed_outer != 0, "nested await happened off the serial lane");
      CHECK(observed_inner != 0, "nested inner ran off the serial lane");
    }
  }

  /* 3. yield (sleep 0) и таймер внутри задачи. */
  for (i = 0; i < SLEEP0_ROUNDS; i++) {
    sleep_env e;
    cvn_task *t;
    int64_t *got;
    e.ms = 0;
    t = cvn_task_spawn_ex(sleep_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "sleep0 spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    {
      int bad = (got == NULL) || (*got != 1);
      cvn_task_release(t);
      if (bad) {
        CHECK(0, "sleep0 result");
        break;
      }
    }
  }
  for (i = 0; i < SLEEP1_ROUNDS; i++) {
    sleep_env e;
    cvn_task *t;
    int64_t *got;
    e.ms = 1;
    t = cvn_task_spawn_ex(sleep_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "sleep1 spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    {
      int bad = (got == NULL) || (*got != 2);
      cvn_task_release(t);
      if (bad) {
        CHECK(0, "sleep1 result");
        break;
      }
    }
  }

  /* 4. Уступка: задача несколько раз отдаёт управление и завершается. */
  for (i = 0; i < YIELD_ROUNDS; i++) {
    yield_env e;
    cvn_task *t;
    int64_t *got;
    e.rounds = 3;
    t = cvn_task_spawn_ex(yield_task, &e, (int64_t)sizeof e,
                          (int64_t)sizeof(int64_t), 1);
    if (t == NULL) {
      CHECK(0, "yield spawn");
      break;
    }
    got = (int64_t *)cvn_task_await(t);
    {
      int bad = (got == NULL) || (*got != 3);
      cvn_task_release(t);
      if (bad) {
        CHECK(0, "yield result");
        break;
      }
    }
  }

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
  printf("c-park-ok\n");
  return 0;
}
