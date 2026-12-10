/* C-юнит threads-потоков: start/join/detach, ошибки тела, паника, sleep/self_id.
 *
 * Потоки создаются самим рантаймом (cvn_thread_start), fiber-исполнитель не
 * участвует: нужны cvnrt_thread.c, cvnrt_thread_sync.c (мьютекс/семафор) и
 * cvnrt_panic.c. Проверяется контракт из THREAD_PLAN.md §4.2. */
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
  int64_t counter;
  int iters;
} counter_env;

static cvn_error counter_body(void *ctx) {
  counter_env *e = (counter_env *)ctx;
  int i;
  for (i = 0; i < e->iters; i++) {
    if (cvn_mutex_lock(e->mutex).code != CVN_OK)
      return err_make(CVN_ERR_TASK, 0);
    e->counter++;
    if (cvn_mutex_unlock(e->mutex).code != CVN_OK)
      return err_make(CVN_ERR_TASK, 0);
  }
  return err_ok();
}

static cvn_error fail_body(void *ctx) {
  (void)ctx;
  return err_make(CVN_ERR_IO, 42);
}

static cvn_error panic_body(void *ctx) {
  (void)ctx;
  cvn_panic(lit("thread-boom"));
  return err_ok();
}

static cvn_error detached_panic_body(void *ctx) {
  (void)ctx;
  cvn_panic(lit("detached-boom"));
  return err_ok();
}

typedef struct {
  void *sem;
  int64_t id;
} det_env;

static cvn_error det_body(void *ctx) {
  det_env *e = (det_env *)ctx;
  e->id = cvn_thread_self_id();
  cvn_sem_post(e->sem);
  return err_make(CVN_ERR_IO, 7);
}

typedef struct {
  void *go;
  void *done;
} hold_env;

static cvn_error hold_body(void *ctx) {
  hold_env *e = (hold_env *)ctx;
  (void)cvn_sem_wait(e->go);
  cvn_sem_post(e->done);
  return err_ok();
}

typedef struct {
  int64_t id;
} id_env;

static cvn_error id_body(void *ctx) {
  id_env *e = (id_env *)ctx;
  e->id = cvn_thread_self_id();
  return err_ok();
}

int main(void) {
  cvn_allocator a;
  cvn_result_ptr mr;
  cvn_result_ptr sr;
  cvn_result_ptr r;
  void *mutex;
  int i;

  cvn_rt_init();
  a = cvn_c_allocator();

  /* 1. start/join: счётчик под мьютексом из четырёх потоков. */
  mr = cvn_mutex_new(a);
  CHECK(mr.tag == 0u, "counter: mutex_new");
  if (mr.tag == 0u) {
    counter_env ce;
    void *threads[4];
    mutex = mr.u.ok;
    memset(&ce, 0, sizeof ce);
    ce.mutex = mutex;
    ce.iters = 500;
    for (i = 0; i < 4; i++) {
      r = cvn_thread_start(a, counter_body, &ce, 0);
      CHECK(r.tag == 0u, "counter: start");
      threads[i] = r.tag == 0u ? r.u.ok : NULL;
    }
    for (i = 0; i < 4; i++) {
      if (threads[i] != NULL)
        CHECK(cvn_thread_join(threads[i]).code == CVN_OK, "counter: join");
    }
    CHECK(ce.counter == 2000, "counter == 2000 под мьютексом");
    cvn_mutex_free(mutex);
  }

  /* 2. Ошибка тела возвращается из join вместе с payload. */
  r = cvn_thread_start(a, fail_body, NULL, 0);
  CHECK(r.tag == 0u, "fail body: start");
  if (r.tag == 0u) {
    cvn_error je = cvn_thread_join(r.u.ok);
    CHECK(je.code == CVN_ERR_IO, "join возвращает ошибку тела");
    CHECK(je.detail == 42, "join сохраняет detail");
  }

  /* 3. Паника тела: join → Panic, текст попадает в TLS джойнера. */
  cvn_panic_set_last("stale", 5);
  r = cvn_thread_start(a, panic_body, NULL, 0);
  CHECK(r.tag == 0u, "panic body: start");
  if (r.tag == 0u) {
    cvn_error je = cvn_thread_join(r.u.ok);
    CHECK(je.code == CVN_ERR_PANIC, "join возвращает panic");
    CHECK(strcmp(cvn_last_panic(), "thread-boom") == 0,
          "panicMessage в джойнере");
    CHECK(cvn_last_panic_len() == 11, "длина текста паники");
  }

  /* 4. self_id уникален среди живых потоков; sleep действительно спит. */
  {
    id_env ie;
    int64_t main_id = cvn_thread_self_id();
    int64_t t0;
    int64_t dt;
    ie.id = 0;
    r = cvn_thread_start(a, id_body, &ie, 0);
    CHECK(r.tag == 0u, "id body: start");
    if (r.tag == 0u)
      CHECK(cvn_thread_join(r.u.ok).code == CVN_OK, "id body: join");
    CHECK(main_id != 0, "self_id main != 0");
    CHECK(ie.id != 0, "self_id потока != 0");
    CHECK(ie.id != main_id, "self_id потока != self_id main");
    t0 = mono_ms();
    cvn_thread_sleep_ms(15);
    dt = mono_ms() - t0;
    CHECK(dt >= 10, "sleep_ms реально спит");
    cvn_thread_sleep_ms(0);
    cvn_thread_sleep_ms(-5);
  }

  /* 5. detach: поток сигналит семафором, join не нужен. */
  sr = cvn_sem_new(a, 0);
  CHECK(sr.tag == 0u, "detach: sem_new");
  if (sr.tag == 0u) {
    det_env de;
    de.sem = sr.u.ok;
    de.id = 0;
    r = cvn_thread_start(a, det_body, &de, 64 * 1024);
    CHECK(r.tag == 0u, "detach: start");
    if (r.tag == 0u) {
      cvn_thread_detach(r.u.ok);
      CHECK(cvn_sem_timedwait(de.sem, 4000).code == CVN_OK,
            "detached-поток сигналит семафором");
    }
    CHECK(de.id != 0, "detached-поток исполнился");
    cvn_sem_free(sr.u.ok);
  }

  /* 6. join отсоединённого: пока запись жива — Invalid.
     Поток держится на «go», отпускается «done»: освобождение семафоров
     упорядочено ожиданием done, без гонки «освободил раньше, чем поток
     закончил». */
  {
    cvn_result_ptr go = cvn_sem_new(a, 0);
    cvn_result_ptr done = cvn_sem_new(a, 0);
    CHECK(go.tag == 0u, "join detached: sem_new go");
    CHECK(done.tag == 0u, "join detached: sem_new done");
    if (go.tag == 0u && done.tag == 0u) {
      hold_env he;
      he.go = go.u.ok;
      he.done = done.u.ok;
      r = cvn_thread_start(a, hold_body, &he, 0);
      CHECK(r.tag == 0u, "join detached: start");
      if (r.tag == 0u) {
        cvn_thread_detach(r.u.ok);
        CHECK(cvn_thread_join(r.u.ok).code == CVN_ERR_INVALID,
              "join отсоединённого → Invalid");
        cvn_sem_post(he.go);
        CHECK(cvn_sem_timedwait(he.done, 4000).code == CVN_OK,
              "detached-поток закончил");
      }
    }
    if (go.tag == 0u)
      cvn_sem_free(go.u.ok);
    if (done.tag == 0u)
      cvn_sem_free(done.u.ok);
  }

  /* 7. Паника в detached-потоке печатается, процесс жив. */
  r = cvn_thread_start(a, detached_panic_body, NULL, 0);
  CHECK(r.tag == 0u, "detached panic: start");
  if (r.tag == 0u) {
    cvn_thread_detach(r.u.ok);
    cvn_thread_sleep_ms(100);
  }

  /* 8. Неверные аргументы. */
  r = cvn_thread_start(a, NULL, NULL, 0);
  CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_INVALID, "start(NULL) → Invalid");
  CHECK(cvn_thread_join(NULL).code == CVN_ERR_INVALID, "join(NULL) → Invalid");
  cvn_thread_detach(NULL);
  r = cvn_thread_start(cvn_null_allocator(), counter_body, NULL, 0);
  CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_NO_ALLOC,
        "start(nullAllocator) → NoAllocator");

  if (failures != 0) {
    fprintf(stderr, "c-thread-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-thread-ok\n");
  return 0;
}
