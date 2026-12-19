/* Panic/assert recovery: setjmp-рамка вокруг вызова, longjmp из cvn_panic. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_panic.h"
#include "cvnrt_report.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct cvn_panic_frame {
  jmp_buf jb;
  struct cvn_panic_frame *prev;
  char msg[CVN_PANIC_MSG_MAX];
} cvn_panic_frame;

/* Состояние паники потока. На POSIX — _Thread_local-структура, на Windows —
   блок в TLS-слое (cvnrt_thread_tls.c): это убирает emutls и libwinpthread. */
typedef struct cvn_panic_tls {
  cvn_panic_frame *top;
  char last[CVN_PANIC_MSG_MAX];
  int64_t last_len;
  /* Сайт паники: последняя метка cvn_task_mark текущего потока (вызывает
     cvn_task_mark). Хранится здесь, чтобы cvnrt_panic.c не ссылался на
     cvnrt_fiber.c: иначе fiber-рантайм попадал бы в каждую сборку. */
  const char *site;
} cvn_panic_tls;

static cvn_panic_tls *panic_tls(void) {
#ifdef _WIN32
  return (cvn_panic_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_PANIC,
                                        sizeof(cvn_panic_tls));
#else
  static _Thread_local cvn_panic_tls t;
  return &t;
#endif
}
/* Провайдер контекста фибры (пул/воркер): регистрирует исполнитель, если
   он слинкован; в release-сборках без fiber.c остаётся NULL. */
static cvn_panic_info_fn g_info_fn = NULL;

void cvn_panic_note_mark(const char *where) { panic_tls()->site = where; }

void cvn_panic_set_info_fn(cvn_panic_info_fn fn) { g_info_fn = fn; }

void cvn_panic_get_info(cvn_panic_info *out) {
  if (out == NULL)
    return;
  out->pool = NULL;
  out->worker = -1;
  {
    cvn_panic_tls *t = NULL;
#ifdef _WIN32
    t = (cvn_panic_tls *)cvn_thread_tls_peek(CVN_TLS_SLOT_PANIC);
#else
    t = panic_tls();
#endif
    out->mark = t != NULL ? t->site : NULL;
  }
  if (g_info_fn != NULL)
    g_info_fn(out);
}

void *cvn_panic_top_take(void) {
  cvn_panic_tls *t = panic_tls();
  void *p = (void *)t->top;
  t->top = NULL;
  return p;
}

void cvn_panic_top_restore(void *p) {
  panic_tls()->top = (cvn_panic_frame *)p;
}

static void copy_msg(cvn_panic_frame *f, const char *msg, int64_t len) {
  int64_t n;
  if (msg == NULL || len <= 0) {
    f->msg[0] = '\0';
    return;
  }
  n = len < CVN_PANIC_MSG_MAX - 1 ? len : CVN_PANIC_MSG_MAX - 1;
  memcpy(f->msg, msg, (size_t)n);
  f->msg[n] = '\0';
}

static CVN_NORETURN void panic_raise(const char *msg, int64_t len) {
  cvn_panic_tls *t = panic_tls();
  cvn_panic_frame *f = t->top;
  if (f == NULL) {
    char mbuf[CVN_PANIC_MSG_MAX];
    int64_t mlen = msg != NULL && len > 0 ? len : 0;
    cvn_panic_info info;
    if (mlen > CVN_PANIC_MSG_MAX - 1)
      mlen = CVN_PANIC_MSG_MAX - 1;
    if (mlen > 0 && msg != NULL)
      memcpy(mbuf, msg, (size_t)mlen);
    mbuf[mlen] = '\0';
    fputs("panic: ", stderr);
    fputs(mbuf, stderr);
    fputc('\n', stderr);
    /* Сайт паники (метка cvn_task_mark) и контекст фибры, если исполнитель
       слинкован и зарегистрировал провайдера. В release метки не эмитятся —
       строки не печатаются. */
    cvn_panic_get_info(&info);
    if (info.mark != NULL && info.mark[0] != '\0')
      fprintf(stderr, "  at %s\n", info.mark);
    if (info.worker >= 0 || info.pool != NULL)
      fprintf(stderr, "  fiber: pool=%s worker=%d\n",
              info.pool != NULL ? info.pool : "main", info.worker);
    /* Единый машинный отчёт об инциденте (схема cvn-report-1). */
    (void)cvn_report_write("panic", 2, mbuf, info.mark, &info);
    fflush(stderr);
    exit(2);
  }
  copy_msg(f, msg, len);
  t->top = f->prev;
  longjmp(f->jb, 1);
}

void cvn_panic(cvn_string msg) {
  panic_raise(msg.ptr, msg.len);
}

CVN_NORETURN void cvn_panic_cstr(const char *msg) {
  panic_raise(msg, msg != NULL ? (int64_t)strlen(msg) : 0);
}

void cvn_rt_assert_fail(const char *where, const char *msg) {
  char buf[CVN_PANIC_MSG_MAX];
  int n;
  n = snprintf(buf, sizeof buf, "assertion failed: %s%s%s",
               where != NULL ? where : "?",
               (msg != NULL && msg[0] != '\0') ? ": " : "",
               (msg != NULL && msg[0] != '\0') ? msg : "");
  if (n < 0)
    n = 0;
  if (n > (int)sizeof buf - 1)
    n = (int)sizeof buf - 1;
  panic_raise(buf, (int64_t)n);
}

cvn_error cvn_recover_call(cvn_panic_handler fn, void *ctx) {
  cvn_panic_frame f;
  cvn_panic_tls *t;
  cvn_error e;
  if (fn == NULL) {
    e.code = CVN_ERR_INVALID;
    e.origin = 0;
    e.detail = 0;
    return e;
  }
  t = panic_tls();
  f.prev = t->top;
  f.msg[0] = '\0';
  t->top = &f;
  if (setjmp(f.jb) == 0) {
    e = fn(ctx);
    t->top = f.prev;
    return e;
  }
  /* panic longjmp: cvn_panic уже снял рамку. */
  t->top = f.prev;
  t->last_len = (int64_t)strlen(f.msg);
  if (t->last_len >= CVN_PANIC_MSG_MAX)
    t->last_len = CVN_PANIC_MSG_MAX - 1;
  memcpy(t->last, f.msg, (size_t)t->last_len);
  t->last[t->last_len] = '\0';
  e.code = CVN_ERR_PANIC;
  e.origin = 0;
  e.detail = 0;
  return e;
}

const char *cvn_last_panic(void) {
  cvn_panic_tls *t = panic_tls();
  return t != NULL ? t->last : "";
}

int64_t cvn_last_panic_len(void) {
  cvn_panic_tls *t = panic_tls();
  return t != NULL ? t->last_len : 0;
}

void cvn_panic_set_last(const char *msg, int64_t len) {
  cvn_panic_tls *t = panic_tls();
  int64_t n;
  if (msg == NULL || len <= 0) {
    t->last[0] = '\0';
    t->last_len = 0;
    return;
  }
  n = len < CVN_PANIC_MSG_MAX - 1 ? len : CVN_PANIC_MSG_MAX - 1;
  memcpy(t->last, msg, (size_t)n);
  t->last[n] = '\0';
  t->last_len = n;
}
