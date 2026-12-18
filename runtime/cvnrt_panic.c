/* Panic/assert recovery: setjmp-рамка вокруг вызова, longjmp из cvn_panic. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_panic.h"
#include "cvnrt_report.h"

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct cvn_panic_frame {
  jmp_buf jb;
  struct cvn_panic_frame *prev;
  char msg[CVN_PANIC_MSG_MAX];
} cvn_panic_frame;

static _Thread_local cvn_panic_frame *g_top;
static _Thread_local char g_last[CVN_PANIC_MSG_MAX];
static _Thread_local int64_t g_last_len;
/* Сайт паники: последняя метка cvn_task_mark текущего потока (вызывает
   cvn_task_mark). Хранится здесь, чтобы cvnrt_panic.c не ссылался на
   cvnrt_fiber.c: иначе fiber-рантайм попадал бы в каждую сборку. */
static _Thread_local const char *g_site = NULL;
/* Провайдер контекста фибры (пул/воркер): регистрирует исполнитель, если
   он слинкован; в release-сборках без fiber.c остаётся NULL. */
static cvn_panic_info_fn g_info_fn = NULL;

void cvn_panic_note_mark(const char *where) { g_site = where; }

void cvn_panic_set_info_fn(cvn_panic_info_fn fn) { g_info_fn = fn; }

void cvn_panic_get_info(cvn_panic_info *out) {
  if (out == NULL)
    return;
  out->pool = NULL;
  out->worker = -1;
  out->mark = g_site;
  if (g_info_fn != NULL)
    g_info_fn(out);
}

void *cvn_panic_top_take(void) {
  void *p = (void *)g_top;
  g_top = NULL;
  return p;
}

void cvn_panic_top_restore(void *p) { g_top = (cvn_panic_frame *)p; }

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
  cvn_panic_frame *f = g_top;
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
  g_top = f->prev;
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
  cvn_error e;
  if (fn == NULL) {
    e.code = CVN_ERR_INVALID;
    e.origin = 0;
    e.detail = 0;
    return e;
  }
  f.prev = g_top;
  f.msg[0] = '\0';
  g_top = &f;
  if (setjmp(f.jb) == 0) {
    e = fn(ctx);
    g_top = f.prev;
    return e;
  }
  /* panic longjmp: cvn_panic уже снял рамку. */
  g_top = f.prev;
  g_last_len = (int64_t)strlen(f.msg);
  if (g_last_len >= CVN_PANIC_MSG_MAX)
    g_last_len = CVN_PANIC_MSG_MAX - 1;
  memcpy(g_last, f.msg, (size_t)g_last_len);
  g_last[g_last_len] = '\0';
  e.code = CVN_ERR_PANIC;
  e.origin = 0;
  e.detail = 0;
  return e;
}

const char *cvn_last_panic(void) { return g_last; }

int64_t cvn_last_panic_len(void) { return g_last_len; }

void cvn_panic_set_last(const char *msg, int64_t len) {
  int64_t n;
  if (msg == NULL || len <= 0) {
    g_last[0] = '\0';
    g_last_len = 0;
    return;
  }
  n = len < CVN_PANIC_MSG_MAX - 1 ? len : CVN_PANIC_MSG_MAX - 1;
  memcpy(g_last, msg, (size_t)n);
  g_last[n] = '\0';
  g_last_len = n;
}
