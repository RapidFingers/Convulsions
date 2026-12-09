/* Переносимая синхронизация для raw-потоков (этап 2 THREAD_PLAN).
 *
 * Только ОС-примитивы, без fiber-исполнителя и без парковки:
 *   mutex  — pthread_mutex_t / SRWLOCK (не рекурсивный!);
 *   cond   — pthread_cond_t / CONDITION_VARIABLE с ожиданием по дедлайну;
 *   once   — машина состояний 0/1/2 на собственных mutex+cond;
 *   sem    — счётчик на собственных mutex+cond (без sem_t/CreateSemaphore).
 *
 * once и sem не используют pthread_once/sem_t специально: тело once
 * вызывается через cvn_recover_call, а longjmp обязан разворачивать только
 * наш код — через внутренности pthread_once он не пройдёт.
 *
 * Все объекты аллоцируются сохранённым аллокатором, sizeof записи лежит в
 * самом вызове free, поэтому владелец обязан освобождать объект тем же
 * аллокатором, которым создавал. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_internal.h"
#include "cvnrt_panic.h"

#include <errno.h>
#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#include <time.h>
#endif

typedef struct cvn_raw_mutex {
  cvn_allocator a;
#ifdef _WIN32
  SRWLOCK lock;
#else
  pthread_mutex_t lock;
#endif
} cvn_raw_mutex;

typedef struct cvn_raw_cond {
  cvn_allocator a;
#ifdef _WIN32
  CONDITION_VARIABLE cv;
#else
  pthread_cond_t cv;
#endif
} cvn_raw_cond;

typedef struct cvn_raw_once {
  cvn_allocator a;
  cvn_raw_mutex m;
  cvn_raw_cond c;
  int state; /* 0 — не запускалось, 1 — выполняется, 2 — выполнено */
  cvn_error result;
  char panic_msg[CVN_PANIC_MSG_MAX];
  int64_t panic_len;
} cvn_raw_once;

typedef struct cvn_raw_sem {
  cvn_allocator a;
  cvn_raw_mutex m;
  cvn_raw_cond c;
  int64_t count;
} cvn_raw_sem;

/* ------------------------------------------------------------ helpers --- */

static cvn_error ok_error(void) { return cvn_error_make(CVN_OK); }

static cvn_error invalid_error(void) { return cvn_error_make(CVN_ERR_INVALID); }

static cvn_result_ptr sync_ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr sync_ptr_err(cvn_error e) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

#ifndef _WIN32
static cvn_error posix_error(int rc) {
  if (rc == EINVAL || rc == EPERM || rc == EDEADLK)
    return cvn_make_error_payload(CVN_ERR_INVALID, (uintptr_t)rc);
  return cvn_make_error_payload(CVN_ERR_TASK, (uintptr_t)rc);
}
#endif

/* Монотонные миллисекунды — база для дедлайнов timedwait. */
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

/* Абсолютный дедлайн в мс; ms < 0 — ждать бесконечно. Огромные значения
 * (больше ~10 лет) тоже трактуем как «бесконечно»: так арифметика дедлайна и
 * пересчёт в absolute timespec не переполняются. */
#define CVN_WAIT_MAX_MS 315360000000LL

static int64_t deadline_from_ms(int64_t ms) {
  if (ms < 0 || ms > CVN_WAIT_MAX_MS)
    return -1;
  return mono_ms() + ms;
}

#ifndef _WIN32
static int64_t realtime_ns(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) != 0)
    return 0;
  return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
}
#endif

/* ----------------------------------------------- mutex / cond: платформа --- */

#ifdef _WIN32

static cvn_error raw_mutex_init(cvn_raw_mutex *m) {
  InitializeSRWLock(&m->lock);
  return ok_error();
}

static void raw_mutex_destroy(cvn_raw_mutex *m) { (void)m; }

static cvn_error raw_mutex_lock(cvn_raw_mutex *m) {
  AcquireSRWLockExclusive(&m->lock);
  return ok_error();
}

static cvn_error raw_mutex_unlock(cvn_raw_mutex *m) {
  ReleaseSRWLockExclusive(&m->lock);
  return ok_error();
}

static bool raw_mutex_try(cvn_raw_mutex *m) {
  return TryAcquireSRWLockExclusive(&m->lock) != 0;
}

static cvn_error raw_cond_init(cvn_raw_cond *c) {
  InitializeConditionVariable(&c->cv);
  return ok_error();
}

static void raw_cond_destroy(cvn_raw_cond *c) { (void)c; }

static void raw_cond_signal(cvn_raw_cond *c) { WakeConditionVariable(&c->cv); }

static void raw_cond_broadcast(cvn_raw_cond *c) {
  WakeAllConditionVariable(&c->cv);
}

static cvn_error raw_cond_wait_until(cvn_raw_cond *c, cvn_raw_mutex *m,
                                     int64_t deadline_ms) {
  DWORD wait_ms = INFINITE;
  if (deadline_ms >= 0) {
    int64_t rem = deadline_ms - mono_ms();
    if (rem <= 0)
      return cvn_error_make(CVN_ERR_TIMEOUT);
    wait_ms = rem > (int64_t)0xFFFFFFFE ? (DWORD)0xFFFFFFFE : (DWORD)rem;
  }
  if (SleepConditionVariableSRW(&c->cv, &m->lock, wait_ms, 0))
    return ok_error();
  {
    DWORD err = GetLastError();
    if (err == ERROR_TIMEOUT)
      return cvn_error_make(CVN_ERR_TIMEOUT);
    return cvn_make_error_payload(CVN_ERR_TASK, (uintptr_t)err);
  }
}

#else /* POSIX */

static cvn_error raw_mutex_init(cvn_raw_mutex *m) {
  int rc = pthread_mutex_init(&m->lock, NULL);
  return rc == 0 ? ok_error() : posix_error(rc);
}

static void raw_mutex_destroy(cvn_raw_mutex *m) {
  (void)pthread_mutex_destroy(&m->lock);
}

static cvn_error raw_mutex_lock(cvn_raw_mutex *m) {
  int rc = pthread_mutex_lock(&m->lock);
  return rc == 0 ? ok_error() : posix_error(rc);
}

static cvn_error raw_mutex_unlock(cvn_raw_mutex *m) {
  int rc = pthread_mutex_unlock(&m->lock);
  return rc == 0 ? ok_error() : posix_error(rc);
}

static bool raw_mutex_try(cvn_raw_mutex *m) {
  return pthread_mutex_trylock(&m->lock) == 0;
}

static cvn_error raw_cond_init(cvn_raw_cond *c) {
  int rc = pthread_cond_init(&c->cv, NULL);
  return rc == 0 ? ok_error() : posix_error(rc);
}

static void raw_cond_destroy(cvn_raw_cond *c) {
  (void)pthread_cond_destroy(&c->cv);
}

static void raw_cond_signal(cvn_raw_cond *c) {
  (void)pthread_cond_signal(&c->cv);
}

static void raw_cond_broadcast(cvn_raw_cond *c) {
  (void)pthread_cond_broadcast(&c->cv);
}

/* Ожидание по CLOCK_REALTIME с пересчётом остатка на каждом витке: EINTR
 * (и пробуждение без сигнала) не должны «съедать» дедлайн. */
static cvn_error raw_cond_wait_until(cvn_raw_cond *c, cvn_raw_mutex *m,
                                     int64_t deadline_ms) {
  if (deadline_ms < 0) {
    int rc = pthread_cond_wait(&c->cv, &m->lock);
    return rc == 0 ? ok_error() : posix_error(rc);
  }
  for (;;) {
    int64_t rem = deadline_ms - mono_ms();
    struct timespec ts;
    int64_t abs_ns;
    int rc;
    if (rem <= 0)
      return cvn_error_make(CVN_ERR_TIMEOUT);
    abs_ns = realtime_ns() + rem * 1000000;
    ts.tv_sec = (time_t)(abs_ns / 1000000000);
    ts.tv_nsec = (long)(abs_ns % 1000000000);
    rc = pthread_cond_timedwait(&c->cv, &m->lock, &ts);
    if (rc == 0)
      return ok_error();
    if (rc == ETIMEDOUT)
      return cvn_error_make(CVN_ERR_TIMEOUT);
    if (rc == EINTR)
      continue;
    return posix_error(rc);
  }
}

#endif /* _WIN32 */

/* ------------------------------------------------------------- mutex --- */

cvn_result_ptr cvn_mutex_new(cvn_allocator a) {
  cvn_result_ptr cr;
  cvn_raw_mutex *m;
  cvn_error ie;
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_raw_mutex),
                         (int64_t)_Alignof(cvn_raw_mutex));
  if (cr.tag != 0u)
    return sync_ptr_err(cr.u.err);
  m = (cvn_raw_mutex *)cr.u.ok;
  memset(m, 0, sizeof *m);
  m->a = a;
  ie = raw_mutex_init(m);
  if (ie.code != CVN_OK) {
    cvn_free_bytes(a, m, (int64_t)sizeof *m);
    return sync_ptr_err(ie);
  }
  return sync_ptr_ok(m);
}

void cvn_mutex_free(void *mp) {
  cvn_raw_mutex *m = (cvn_raw_mutex *)mp;
  cvn_allocator a;
  if (m == NULL)
    return;
  a = m->a;
  raw_mutex_destroy(m);
  cvn_free_bytes(a, m, (int64_t)sizeof *m);
}

cvn_error cvn_mutex_lock(void *mp) {
  cvn_raw_mutex *m = (cvn_raw_mutex *)mp;
  if (m == NULL)
    return invalid_error();
  return raw_mutex_lock(m);
}

cvn_error cvn_mutex_unlock(void *mp) {
  cvn_raw_mutex *m = (cvn_raw_mutex *)mp;
  if (m == NULL)
    return invalid_error();
  return raw_mutex_unlock(m);
}

bool cvn_mutex_trylock(void *mp) {
  cvn_raw_mutex *m = (cvn_raw_mutex *)mp;
  if (m == NULL)
    return false;
  return raw_mutex_try(m);
}

/* -------------------------------------------------------------- cond --- */

cvn_result_ptr cvn_cond_new(cvn_allocator a) {
  cvn_result_ptr cr;
  cvn_raw_cond *c;
  cvn_error ie;
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_raw_cond),
                         (int64_t)_Alignof(cvn_raw_cond));
  if (cr.tag != 0u)
    return sync_ptr_err(cr.u.err);
  c = (cvn_raw_cond *)cr.u.ok;
  memset(c, 0, sizeof *c);
  c->a = a;
  ie = raw_cond_init(c);
  if (ie.code != CVN_OK) {
    cvn_free_bytes(a, c, (int64_t)sizeof *c);
    return sync_ptr_err(ie);
  }
  return sync_ptr_ok(c);
}

void cvn_cond_free(void *cp) {
  cvn_raw_cond *c = (cvn_raw_cond *)cp;
  cvn_allocator a;
  if (c == NULL)
    return;
  a = c->a;
  raw_cond_destroy(c);
  cvn_free_bytes(a, c, (int64_t)sizeof *c);
}

cvn_error cvn_cond_wait(void *cp, void *mp) {
  return cvn_cond_timedwait(cp, mp, -1);
}

cvn_error cvn_cond_timedwait(void *cp, void *mp, int64_t ms) {
  cvn_raw_cond *c = (cvn_raw_cond *)cp;
  cvn_raw_mutex *m = (cvn_raw_mutex *)mp;
  if (c == NULL || m == NULL)
    return invalid_error();
  return raw_cond_wait_until(c, m, deadline_from_ms(ms));
}

void cvn_cond_signal(void *cp) {
  cvn_raw_cond *c = (cvn_raw_cond *)cp;
  if (c == NULL)
    return;
  raw_cond_signal(c);
}

void cvn_cond_broadcast(void *cp) {
  cvn_raw_cond *c = (cvn_raw_cond *)cp;
  if (c == NULL)
    return;
  raw_cond_broadcast(c);
}

/* -------------------------------------------------------------- once --- */

/* Результат отдаётся всем вызывающим, поэтому текст паники копируется в
 * объект: у ожидающих «свой» TLS-слот, recover шёл в чужом потоке. */
static cvn_error once_take_result(cvn_raw_once *o) {
  cvn_error out = o->result;
  if (out.code == CVN_ERR_PANIC)
    cvn_panic_set_last(o->panic_msg, o->panic_len);
  return out;
}

cvn_result_ptr cvn_once_new(cvn_allocator a) {
  cvn_result_ptr cr;
  cvn_raw_once *o;
  cvn_error ie;
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_raw_once),
                         (int64_t)_Alignof(cvn_raw_once));
  if (cr.tag != 0u)
    return sync_ptr_err(cr.u.err);
  o = (cvn_raw_once *)cr.u.ok;
  memset(o, 0, sizeof *o);
  o->a = a;
  o->result = cvn_error_make(CVN_OK);
  ie = raw_mutex_init(&o->m);
  if (ie.code != CVN_OK) {
    cvn_free_bytes(a, o, (int64_t)sizeof *o);
    return sync_ptr_err(ie);
  }
  ie = raw_cond_init(&o->c);
  if (ie.code != CVN_OK) {
    raw_mutex_destroy(&o->m);
    cvn_free_bytes(a, o, (int64_t)sizeof *o);
    return sync_ptr_err(ie);
  }
  o->state = 0;
  return sync_ptr_ok(o);
}

void cvn_once_free(void *op) {
  cvn_raw_once *o = (cvn_raw_once *)op;
  cvn_allocator a;
  if (o == NULL)
    return;
  a = o->a;
  raw_cond_destroy(&o->c);
  raw_mutex_destroy(&o->m);
  cvn_free_bytes(a, o, (int64_t)sizeof *o);
}

cvn_error cvn_once_call(void *op, cvn_thread_fn fn, void *ctx) {
  cvn_raw_once *o = (cvn_raw_once *)op;
  cvn_error we;
  if (o == NULL || fn == NULL)
    return invalid_error();
  we = raw_mutex_lock(&o->m);
  if (we.code != CVN_OK)
    return we;
  if (o->state == 2) {
    cvn_error out = once_take_result(o);
    (void)raw_mutex_unlock(&o->m);
    return out;
  }
  if (o->state == 1) {
    cvn_error out;
    /* Тело уже выполняется другим потоком: ждём только его завершения. */
    while (o->state != 2) {
      we = raw_cond_wait_until(&o->c, &o->m, -1);
      if (we.code != CVN_OK) {
        (void)raw_mutex_unlock(&o->m);
        return we;
      }
    }
    out = once_take_result(o);
    (void)raw_mutex_unlock(&o->m);
    return out;
  }
  /* state == 0 — этот вызов и есть исполнитель. */
  o->state = 1;
  (void)raw_mutex_unlock(&o->m);
  {
    /* Замок отпущен: longjmp из cvn_recover_call не должен проходить через
     * pthread_once или удерживаемый нами замок. */
    cvn_error res = cvn_recover_call(fn, ctx);
    we = raw_mutex_lock(&o->m);
    if (we.code == CVN_OK) {
      o->result = res;
      if (res.code == CVN_ERR_PANIC) {
        const char *msg = cvn_last_panic();
        int64_t len = cvn_last_panic_len();
        if (msg == NULL || len <= 0) {
          o->panic_msg[0] = '\0';
          o->panic_len = 0;
        } else {
          int64_t n = len < CVN_PANIC_MSG_MAX - 1 ? len : CVN_PANIC_MSG_MAX - 1;
          memcpy(o->panic_msg, msg, (size_t)n);
          o->panic_msg[n] = '\0';
          o->panic_len = n;
        }
      }
      o->state = 2;
      raw_cond_broadcast(&o->c);
      /* Текст паники берём из копии, а не из TLS: он тот же. */
      if (res.code == CVN_ERR_PANIC)
        cvn_panic_set_last(o->panic_msg, o->panic_len);
      (void)raw_mutex_unlock(&o->m);
    }
    return res;
  }
}

/* --------------------------------------------------------------- sem --- */

cvn_result_ptr cvn_sem_new(cvn_allocator a, int64_t initial) {
  cvn_result_ptr cr;
  cvn_raw_sem *s;
  cvn_error ie;
  if (initial < 0)
    return sync_ptr_err(invalid_error());
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_raw_sem),
                         (int64_t)_Alignof(cvn_raw_sem));
  if (cr.tag != 0u)
    return sync_ptr_err(cr.u.err);
  s = (cvn_raw_sem *)cr.u.ok;
  memset(s, 0, sizeof *s);
  s->a = a;
  s->count = initial;
  ie = raw_mutex_init(&s->m);
  if (ie.code != CVN_OK) {
    cvn_free_bytes(a, s, (int64_t)sizeof *s);
    return sync_ptr_err(ie);
  }
  ie = raw_cond_init(&s->c);
  if (ie.code != CVN_OK) {
    raw_mutex_destroy(&s->m);
    cvn_free_bytes(a, s, (int64_t)sizeof *s);
    return sync_ptr_err(ie);
  }
  return sync_ptr_ok(s);
}

void cvn_sem_free(void *sp) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  cvn_allocator a;
  if (s == NULL)
    return;
  a = s->a;
  raw_cond_destroy(&s->c);
  raw_mutex_destroy(&s->m);
  cvn_free_bytes(a, s, (int64_t)sizeof *s);
}

cvn_error cvn_sem_wait(void *sp) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  cvn_error we;
  if (s == NULL)
    return invalid_error();
  we = raw_mutex_lock(&s->m);
  if (we.code != CVN_OK)
    return we;
  while (s->count <= 0) {
    we = raw_cond_wait_until(&s->c, &s->m, -1);
    if (we.code != CVN_OK) {
      (void)raw_mutex_unlock(&s->m);
      return we;
    }
  }
  s->count--;
  (void)raw_mutex_unlock(&s->m);
  return ok_error();
}

cvn_error cvn_sem_timedwait(void *sp, int64_t ms) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  int64_t deadline = deadline_from_ms(ms);
  cvn_error we;
  if (s == NULL)
    return invalid_error();
  we = raw_mutex_lock(&s->m);
  if (we.code != CVN_OK)
    return we;
  while (s->count <= 0) {
    we = raw_cond_wait_until(&s->c, &s->m, deadline);
    if (we.code != CVN_OK) {
      (void)raw_mutex_unlock(&s->m);
      return we;
    }
  }
  s->count--;
  (void)raw_mutex_unlock(&s->m);
  return ok_error();
}

bool cvn_sem_trywait(void *sp) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  cvn_error we;
  if (s == NULL)
    return false;
  we = raw_mutex_lock(&s->m);
  if (we.code != CVN_OK)
    return false;
  if (s->count > 0) {
    s->count--;
    (void)raw_mutex_unlock(&s->m);
    return true;
  }
  (void)raw_mutex_unlock(&s->m);
  return false;
}

void cvn_sem_post(void *sp) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  if (s == NULL)
    return;
  if (raw_mutex_lock(&s->m).code != CVN_OK)
    return;
  s->count++;
  raw_cond_signal(&s->c);
  (void)raw_mutex_unlock(&s->m);
}

int64_t cvn_sem_count(void *sp) {
  cvn_raw_sem *s = (cvn_raw_sem *)sp;
  int64_t n;
  if (s == NULL)
    return 0;
  if (raw_mutex_lock(&s->m).code != CVN_OK)
    return 0;
  n = s->count;
  (void)raw_mutex_unlock(&s->m);
  return n;
}
