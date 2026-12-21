/* Потоки ОС: без fiber-исполнителя (этап 2 THREAD_PLAN).
 *
 * В {.threads: threads.} планировщика нет: поток создаёт ОС, парковки и каналов
 * тоже нет — синхронизация только примитивами ОС (cvnrt_thread_sync.c). Поэтому
 * здесь нельзя опираться ни на один символ cvnrt_fiber.c: threads-сборка не должна
 * линковать исполнитель (проверяется tests/tester.nim по --verbose).
 *
 * Хендл линеен: у записи две ссылки (хендл и рабочий поток), запись
 * освобождает последний, кто их отпустил. Паника тела перехватывается
 * cvn_recover_call и возвращается из join кодом CVN_ERR_PANIC; текст паники
 * копируется в запись, потому что cvn_last_panic — thread-local, а читает его
 * уже поток-джойнер. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"
#include "cvnrt_internal.h"
#include "cvnrt_panic.h"
#include "cvnrt_thread_tls.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <limits.h>
#include <pthread.h>
#include <time.h>
#endif

/* Живые пользовательские OS-потоки: по счётчику барьер снимка памяти
   понимает, что остановить их нельзя, и помечает снимок consistent=false. */
static _Atomic int g_os_threads_live = 0;

int cvn_rt_os_threads_live(void) {
  return atomic_load_explicit(&g_os_threads_live, memory_order_acquire);
}

typedef struct cvn_thread_rec {
  cvn_thread_fn fn;
  void *ctx;
  cvn_allocator a;
  atomic_int refs;     /* 2 — хендл и рабочий поток; 0 — запись свободна */
  atomic_int detached; /* 1 — join запрещён, освободит сам поток */
  cvn_error result;    /* CVN_OK, пока тело не вернулось */
  char panic_msg[CVN_PANIC_MSG_MAX];
  int64_t panic_len;
#ifdef _WIN32
  HANDLE handle;
#else
  pthread_t tid;
#endif
} cvn_thread_rec;

static cvn_result_ptr thread_ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr thread_ptr_err(cvn_error e) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

/* Отпустить ссылку; последний освобождающий берёт аллокатор из записи до
   вызова free (после free читать уже нечего). */
static void rec_release(cvn_thread_rec *t) {
  if (atomic_fetch_sub_explicit(&t->refs, 1, memory_order_acq_rel) == 1) {
    cvn_allocator a = t->a;
    if (a.vtable != NULL && a.vtable->free != NULL)
      a.vtable->free(a.state, t, sizeof *t);
  }
}

static void thread_body(cvn_thread_rec *t) {
  cvn_error res = cvn_recover_call(t->fn, t->ctx);
  t->result = res;
  if (res.code == CVN_ERR_PANIC) {
    const char *msg = cvn_last_panic();
    int64_t len = cvn_last_panic_len();
    if (msg == NULL || len <= 0) {
      t->panic_msg[0] = '\0';
      t->panic_len = 0;
    } else {
      int64_t n = len < CVN_PANIC_MSG_MAX - 1 ? len : CVN_PANIC_MSG_MAX - 1;
      memcpy(t->panic_msg, msg, (size_t)n);
      t->panic_msg[n] = '\0';
      t->panic_len = n;
    }
    /* Отсоединённый поток никто не ждёт: текст паники — единственный след. */
    if (atomic_load_explicit(&t->detached, memory_order_acquire) != 0) {
      fputs("panic in detached thread: ", stderr);
      fwrite(t->panic_msg, 1, (size_t)t->panic_len, stderr);
      fputc('\n', stderr);
      fflush(stderr);
    }
  }
  atomic_fetch_sub_explicit(&g_os_threads_live, 1, memory_order_acq_rel);
  /* Отпускаем ссылку потока последней: после неё записи может уже не быть. */
  rec_release(t);
}

#ifdef _WIN32
static DWORD WINAPI thread_tramp(LPVOID arg) {
  thread_body((cvn_thread_rec *)arg);
  cvn_thread_tls_cleanup();
  return 0;
}
#else
static void *thread_tramp(void *arg) {
  thread_body((cvn_thread_rec *)arg);
  cvn_thread_tls_cleanup();
  return NULL;
}
#endif

cvn_result_ptr cvn_thread_start(cvn_allocator a, cvn_thread_fn fn, void *ctx,
                                int64_t stack_bytes) {
  cvn_result_ptr cr;
  cvn_thread_rec *t;
  if (fn == NULL)
    return thread_ptr_err(cvn_error_make(CVN_ERR_INVALID));
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_thread_rec),
                         (int64_t)_Alignof(cvn_thread_rec));
  if (cr.tag != 0u)
    return thread_ptr_err(cr.u.err);
  t = (cvn_thread_rec *)cr.u.ok;
  memset(t, 0, sizeof *t);
  t->fn = fn;
  t->ctx = ctx;
  t->a = a;
  t->result = cvn_error_make(CVN_OK);
  atomic_init(&t->refs, 2);
  atomic_init(&t->detached, 0);
  atomic_fetch_add_explicit(&g_os_threads_live, 1, memory_order_acq_rel);
#ifdef _WIN32
  t->handle = CreateThread(NULL, stack_bytes > 0 ? (SIZE_T)stack_bytes : 0,
                           thread_tramp, t, 0, NULL);
  if (t->handle == NULL) {
    DWORD err = GetLastError();
    atomic_fetch_sub_explicit(&g_os_threads_live, 1, memory_order_acq_rel);
    cvn_free_bytes(a, t, (int64_t)sizeof *t);
    return thread_ptr_err(
        cvn_make_error_payload(CVN_ERR_TASK, (int32_t)err));
  }
#else
  {
    pthread_attr_t attr;
    pthread_attr_t *attrp = NULL;
    int rc;
    if (pthread_attr_init(&attr) == 0) {
      attrp = &attr;
      if (stack_bytes > 0) {
        size_t want = (size_t)stack_bytes;
        if (want < (size_t)PTHREAD_STACK_MIN)
          want = (size_t)PTHREAD_STACK_MIN;
        /* Сбой установки не фатален: поток создастся со стеком по умолчанию. */
        (void)pthread_attr_setstacksize(&attr, want);
      }
    }
    rc = pthread_create(&t->tid, attrp, thread_tramp, t);
    if (attrp != NULL)
      (void)pthread_attr_destroy(&attr);
    if (rc != 0) {
      atomic_fetch_sub_explicit(&g_os_threads_live, 1, memory_order_acq_rel);
      cvn_free_bytes(a, t, (int64_t)sizeof *t);
      return thread_ptr_err(
          cvn_make_error_payload(CVN_ERR_TASK, (int32_t)rc));
    }
  }
#endif
  return thread_ptr_ok(t);
}

cvn_error cvn_thread_join(void *tp) {
  cvn_thread_rec *t = (cvn_thread_rec *)tp;
  cvn_error out;
  if (t == NULL)
    return cvn_error_make(CVN_ERR_INVALID);
  if (atomic_load_explicit(&t->detached, memory_order_acquire) != 0)
    return cvn_error_make(CVN_ERR_INVALID);
#ifdef _WIN32
  {
    DWORD rc = WaitForSingleObject(t->handle, INFINITE);
    if (rc != WAIT_OBJECT_0) {
      /* Поток мог не завершиться: запись не трогаем — её освободит он сам. */
      DWORD err = GetLastError();
      (void)CloseHandle(t->handle);
      return cvn_make_error_payload(CVN_ERR_TASK, (int32_t)err);
    }
    (void)CloseHandle(t->handle);
  }
#else
  {
    int rc = pthread_join(t->tid, NULL);
    if (rc != 0)
      return cvn_make_error_payload(CVN_ERR_TASK, (int32_t)rc);
  }
#endif
  out = t->result;
  if (out.code == CVN_ERR_PANIC)
    cvn_panic_set_last(t->panic_msg, t->panic_len);
  rec_release(t);
  return out;
}

void cvn_thread_detach(void *tp) {
  cvn_thread_rec *t = (cvn_thread_rec *)tp;
  if (t == NULL)
    return;
  /* Повторный detach — no-op: второй вызов уже ничего не владеет. */
  if (atomic_exchange_explicit(&t->detached, 1, memory_order_acq_rel) != 0)
    return;
#ifdef _WIN32
  (void)CloseHandle(t->handle);
#else
  (void)pthread_detach(t->tid);
#endif
  rec_release(t);
}

int64_t cvn_thread_self_id(void) {
#ifdef _WIN32
  return (int64_t)GetCurrentThreadId();
#else
  return (int64_t)(uintptr_t)pthread_self();
#endif
}

void cvn_thread_sleep_ms(int64_t ms) {
  if (ms <= 0)
    return;
#ifdef _WIN32
  Sleep(ms > (int64_t)0xFFFFFFFE ? (DWORD)0xFFFFFFFE : (DWORD)ms);
#else
  {
    struct timespec ts;
    ts.tv_sec = (time_t)(ms / 1000);
    ts.tv_nsec = (long)((ms % 1000) * 1000000);
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
  }
#endif
}
