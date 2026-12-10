/* C-юнит threads-синхронизации: mutex, cond, once, sem (THREAD_PLAN.md §4.3).
 *
 * Все объекты — на ОС-примитивах, без fiber-исполнителя: нужны
 * cvnrt_thread_sync.c, cvnrt_thread.c (вспомогательные потоки) и cvnrt_panic.c
 * (once с паникой). Таймауты проверяются кодом error.Timeout и нижней
 * границей длительности, а не точным значением. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_panic.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                     \
  do {                                                                       \
    if (!(cond)) {                                                           \
      fprintf(stderr, "FAIL: %s\n", msg);                                    \
      failures++;                                                            \
    }                                                                        \
  } while (0)

/* Ошибка для тестового тела: detail — наследник payload (ABI 0.31). */
static cvn_error err_make(int32_t code, int32_t detail) {
  cvn_error e = cvn_error_make_at(code, 0);
  e.detail = detail;
  return e;
}

static cvn_error err_ok(void) { return err_make(CVN_OK, 0); }

static cvn_string lit(const char *s) {
  cvn_string r;
  memset(&r, 0, sizeof r);
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  return r;
}

static int64_t mono_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
    return 0;
  return (int64_t)ts.tv_sec * 1000 + (int64_t)ts.tv_nsec / 1000000;
#endif
}

/* ------------------------------------------------------------ сценарии --- */

typedef struct {
  void *mutex;
  atomic_int acquired;
} lock_env;

static cvn_error lock_body(void *ctx) {
  lock_env *e = (lock_env *)ctx;
  cvn_error r = cvn_mutex_lock(e->mutex);
  if (r.code == CVN_OK) {
    atomic_store(&e->acquired, 1);
    (void)cvn_mutex_unlock(e->mutex);
  }
  return err_ok();
}

typedef struct {
  void *mutex;
  void *cond;
  int ready;
  atomic_int waiting;
} cond_env;

static cvn_error cond_body(void *ctx) {
  cond_env *e = (cond_env *)ctx;
  cvn_error r = cvn_mutex_lock(e->mutex);
  if (r.code != CVN_OK)
    return r;
  atomic_store(&e->waiting, 1);
  while (!e->ready) {
    r = cvn_cond_wait(e->cond, e->mutex);
    if (r.code != CVN_OK) {
      (void)cvn_mutex_unlock(e->mutex);
      return r;
    }
  }
  (void)cvn_mutex_unlock(e->mutex);
  return err_ok();
}

typedef struct {
  void *once;
  atomic_int runs;
  atomic_int panics;
  atomic_int bad_msg;
} once_env;

static cvn_error once_body(void *ctx) {
  once_env *e = (once_env *)ctx;
  atomic_fetch_add(&e->runs, 1);
  cvn_thread_sleep_ms(10);
  return err_ok();
}

static cvn_error once_panic_body(void *ctx) {
  once_env *e = (once_env *)ctx;
  atomic_fetch_add(&e->runs, 1);
  cvn_thread_sleep_ms(10);
  cvn_panic(lit("once-boom"));
  return err_ok();
}

static cvn_error once_caller(void *ctx) {
  once_env *e = (once_env *)ctx;
  cvn_error r = cvn_once_call(e->once, once_body, e);
  if (r.code != CVN_OK)
    atomic_fetch_add(&e->bad_msg, 1);
  return err_ok();
}

static cvn_error once_panic_caller(void *ctx) {
  once_env *e = (once_env *)ctx;
  cvn_error r = cvn_once_call(e->once, once_panic_body, e);
  if (r.code == CVN_ERR_PANIC)
    atomic_fetch_add(&e->panics, 1);
  if (strcmp(cvn_last_panic(), "once-boom") != 0)
    atomic_fetch_add(&e->bad_msg, 1);
  return err_ok();
}

int main(void) {
  cvn_allocator a;
  cvn_result_ptr mr;
  cvn_result_ptr cr;
  cvn_result_ptr orr;
  cvn_result_ptr sr;
  void *mutex;
  void *cond;
  int i;

  cvn_rt_init();
  a = cvn_c_allocator();

  /* 1. mutex: trylock занятого/свободного замка. */
  mr = cvn_mutex_new(a);
  CHECK(mr.tag == 0u, "mutex_new");
  if (mr.tag != 0u)
    return 1;
  mutex = mr.u.ok;
  CHECK(cvn_mutex_lock(mutex).code == CVN_OK, "mutex lock");
  CHECK(!cvn_mutex_trylock(mutex), "trylock занятого = false");
  CHECK(cvn_mutex_unlock(mutex).code == CVN_OK, "mutex unlock");
  CHECK(cvn_mutex_trylock(mutex), "trylock свободного = true");
  CHECK(cvn_mutex_unlock(mutex).code == CVN_OK, "unlock после trylock");

  /* 2. Блокирующийся lock обязан ждать, пока замок у main. */
  {
    lock_env le;
    void *t = NULL;
    le.mutex = mutex;
    atomic_init(&le.acquired, 0);
    CHECK(cvn_mutex_lock(mutex).code == CVN_OK, "hold mutex");
    {
      cvn_result_ptr r = cvn_thread_start(a, lock_body, &le, 0);
      CHECK(r.tag == 0u, "blocked lock: start");
      if (r.tag == 0u)
        t = r.u.ok;
    }
    cvn_thread_sleep_ms(30);
    CHECK(atomic_load(&le.acquired) == 0, "замок не взят, пока main держит");
    CHECK(cvn_mutex_unlock(mutex).code == CVN_OK, "release mutex");
    if (t != NULL)
      CHECK(cvn_thread_join(t).code == CVN_OK, "blocked lock: join");
    CHECK(atomic_load(&le.acquired) == 1, "замок взят после release");
  }

  /* 3. cond: ожидание под мьютексом и сигнал из main. */
  cr = cvn_cond_new(a);
  CHECK(cr.tag == 0u, "cond_new");
  if (cr.tag == 0u) {
    cond_env ce;
    void *t = NULL;
    cond = cr.u.ok;
    memset(&ce, 0, sizeof ce);
    ce.mutex = mutex;
    ce.cond = cond;
    atomic_init(&ce.waiting, 0);
    {
      cvn_result_ptr r = cvn_thread_start(a, cond_body, &ce, 0);
      CHECK(r.tag == 0u, "cond: start waiter");
      if (r.tag == 0u)
        t = r.u.ok;
    }
    while (atomic_load(&ce.waiting) == 0)
      cvn_thread_sleep_ms(1);
    CHECK(cvn_mutex_lock(mutex).code == CVN_OK, "lock для сигнала");
    ce.ready = 1;
    cvn_cond_signal(cond);
    CHECK(cvn_mutex_unlock(mutex).code == CVN_OK, "unlock после сигнала");
    if (t != NULL)
      CHECK(cvn_thread_join(t).code == CVN_OK, "cond: join waiter");

    /* 4. cond timedwait без сигнала: Timeout и нижняя граница ожидания. */
    {
      cvn_error we;
      int64_t t0;
      int64_t dt;
      CHECK(cvn_mutex_lock(mutex).code == CVN_OK, "lock для timedwait");
      t0 = mono_ms();
      we = cvn_cond_timedwait(cond, mutex, 20);
      dt = mono_ms() - t0;
      CHECK(we.code == CVN_ERR_TIMEOUT, "cond timedwait → Timeout");
      CHECK(dt >= 10, "cond timedwait действительно ждал");
      CHECK(cvn_mutex_unlock(mutex).code == CVN_OK, "unlock после timedwait");
    }
    cvn_cond_free(cond);
  }

  /* 5. once: тело ровно один раз из четырёх потоков. */
  orr = cvn_once_new(a);
  CHECK(orr.tag == 0u, "once_new");
  if (orr.tag == 0u) {
    once_env oe;
    void *ts[4];
    memset(&oe, 0, sizeof oe);
    oe.once = orr.u.ok;
    atomic_init(&oe.runs, 0);
    atomic_init(&oe.bad_msg, 0);
    for (i = 0; i < 4; i++) {
      cvn_result_ptr r = cvn_thread_start(a, once_caller, &oe, 0);
      CHECK(r.tag == 0u, "once: start caller");
      ts[i] = r.tag == 0u ? r.u.ok : NULL;
    }
    for (i = 0; i < 4; i++)
      if (ts[i] != NULL)
        CHECK(cvn_thread_join(ts[i]).code == CVN_OK, "once: join caller");
    CHECK(atomic_load(&oe.runs) == 1, "once: тело исполнилось один раз");
    CHECK(atomic_load(&oe.bad_msg) == 0, "once: результат общий");
    cvn_once_free(oe.once);
  }

  /* 6. once с паникой: все вызывающие получают Panic и его текст. */
  orr = cvn_once_new(a);
  CHECK(orr.tag == 0u, "once_new (panic)");
  if (orr.tag == 0u) {
    once_env oe;
    void *ts[3];
    memset(&oe, 0, sizeof oe);
    oe.once = orr.u.ok;
    atomic_init(&oe.runs, 0);
    atomic_init(&oe.panics, 0);
    atomic_init(&oe.bad_msg, 0);
    for (i = 0; i < 3; i++) {
      cvn_result_ptr r = cvn_thread_start(a, once_panic_caller, &oe, 0);
      CHECK(r.tag == 0u, "once panic: start caller");
      ts[i] = r.tag == 0u ? r.u.ok : NULL;
    }
    for (i = 0; i < 3; i++)
      if (ts[i] != NULL)
        CHECK(cvn_thread_join(ts[i]).code == CVN_OK,
              "once panic: join caller");
    CHECK(atomic_load(&oe.runs) == 1, "once panic: тело один раз");
    CHECK(atomic_load(&oe.panics) == 3, "once panic: Panic у всех");
    CHECK(atomic_load(&oe.bad_msg) == 0, "once panic: текст у всех");
    cvn_once_free(oe.once);
  }

  /* 7. sem: wait/timedwait/trywait/post/count. */
  sr = cvn_sem_new(a, 0);
  CHECK(sr.tag == 0u, "sem_new");
  if (sr.tag == 0u) {
    void *sem = sr.u.ok;
    CHECK(cvn_sem_count(sem) == 0, "sem: count 0");
    CHECK(cvn_sem_timedwait(sem, 20).code == CVN_ERR_TIMEOUT,
          "sem timedwait → Timeout");
    CHECK(!cvn_sem_trywait(sem), "sem trywait пустого = false");
    cvn_sem_post(sem);
    CHECK(cvn_sem_count(sem) == 1, "sem: count 1");
    CHECK(cvn_sem_wait(sem).code == CVN_OK, "sem wait");
    CHECK(cvn_sem_count(sem) == 0, "sem: пусто после wait");
    cvn_sem_post(sem);
    cvn_sem_post(sem);
    CHECK(cvn_sem_count(sem) == 2, "sem: count 2");
    CHECK(cvn_sem_trywait(sem), "sem trywait = true");
    CHECK(cvn_sem_count(sem) == 1, "sem: count 1 после trywait");
    CHECK(cvn_sem_timedwait(sem, 100).code == CVN_OK,
          "sem timedwait с токеном");
    cvn_sem_free(sem);
  }
  sr = cvn_sem_new(a, -1);
  CHECK(sr.tag == 1u && sr.u.err.code == CVN_ERR_INVALID, "sem_new(-1)");

  /* 8. Null-аргументы. */
  CHECK(cvn_mutex_lock(NULL).code == CVN_ERR_INVALID, "mutex_lock(NULL)");
  CHECK(cvn_mutex_unlock(NULL).code == CVN_ERR_INVALID, "mutex_unlock(NULL)");
  CHECK(!cvn_mutex_trylock(NULL), "mutex_trylock(NULL)");
  cvn_mutex_free(NULL);
  CHECK(cvn_cond_wait(NULL, NULL).code == CVN_ERR_INVALID, "cond_wait(NULL)");
  CHECK(cvn_cond_timedwait(NULL, NULL, 1).code == CVN_ERR_INVALID,
        "cond_timedwait(NULL)");
  cvn_cond_signal(NULL);
  cvn_cond_broadcast(NULL);
  cvn_cond_free(NULL);
  CHECK(cvn_once_call(NULL, once_body, NULL).code == CVN_ERR_INVALID,
        "once_call(NULL)");
  cvn_once_free(NULL);
  CHECK(cvn_sem_wait(NULL).code == CVN_ERR_INVALID, "sem_wait(NULL)");
  CHECK(cvn_sem_timedwait(NULL, 1).code == CVN_ERR_INVALID,
        "sem_timedwait(NULL)");
  cvn_sem_post(NULL);
  CHECK(cvn_sem_count(NULL) == 0, "sem_count(NULL)");
  cvn_sem_free(NULL);

  cvn_mutex_free(mutex);

  if (failures != 0) {
    fprintf(stderr, "c-thread-sync-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-thread-sync-ok\n");
  return 0;
}
