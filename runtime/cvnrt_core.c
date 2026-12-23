/* Core runtime: errors, init/report, assert/panic. */
#include "cvnrt_internal.h"
#include "cvnrt_report.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

_Static_assert(sizeof(cvn_allocator) == 16, "allocator ABI");
_Static_assert(sizeof(cvn_string) == 40, "string ABI");
_Static_assert(sizeof(cvn_error) == 8, "error ABI");
_Static_assert(offsetof(cvn_error, code) == 0, "error ABI: code");
_Static_assert(offsetof(cvn_error, origin) == 2, "error ABI: origin");
_Static_assert(offsetof(cvn_error, detail) == 4, "error ABI: detail");

/* Таблица происхождения: генерируется компилятором и регистрируется при
   старте (main либо cvn_lib_init). Ноль означает «не зарегистрирована». */
static const cvn_errdiag *g_diag = NULL;
static int g_diag_count = 0;

void cvn_rt_set_diag_table(const cvn_errdiag *table, int count) {
  g_diag = table;
  g_diag_count = count > 0 ? count : 0;
}

cvn_error cvn_error_make_at(int32_t code, uint16_t origin) {
  cvn_error e;
  e.code = (uint16_t)code;
  e.origin = origin;
  e.detail = 0;
  return e;
}

cvn_error cvn_error_make(int32_t code) {
  return cvn_error_make_at(code, 0);
}

const char *cvn_error_origin_text(cvn_error e) {
  if (e.origin == 0 || g_diag == NULL || (int)e.origin >= g_diag_count)
    return NULL;
  return g_diag[e.origin].origin;
}

const char *cvn_error_text(cvn_error e) {
  if (e.origin != 0 && g_diag != NULL && (int)e.origin < g_diag_count &&
      g_diag[e.origin].message != NULL)
    return g_diag[e.origin].message;
  return cvn_error_message((int32_t)e.code);
}

void cvn_rt_init(void) {
  cvn_rt_observe_atexit_init();
#ifdef CVN_DEBUG_ALLOC
  cvn_debug_global_init();
#endif
  cvn_rt_observe_init();
  cvn_sample_init();
#ifdef _WIN32
  _setmode(_fileno(stdout), _O_BINARY);
  _setmode(_fileno(stderr), _O_BINARY);
#endif
  /* Перехват SIGSEGV/SIGABRT (cvn-report.json) ставится при старте программы:
     cvn_rt_init вызывается из сгенерированного main всегда, поэтому
     cvnrt_report.c попадает в сборку и в release. */
  cvn_report_signal_install();
}

const char *cvn_error_message(int32_t code) {
  switch (code) {
    case CVN_OK: return "ok";
    case CVN_ERR_OOM: return "out of memory";
    case CVN_ERR_NO_ALLOC: return "no allocator";
    case CVN_ERR_INVALID: return "invalid argument";
    case CVN_ERR_BAD_ALIGN: return "bad alignment";
    case CVN_ERR_BOUNDS: return "out of bounds";
    case CVN_ERR_IO: return "i/o error";
    case CVN_ERR_EOF: return "end of file";
    case CVN_ERR_CANCELLED: return "cancelled";
    case CVN_ERR_TASK: return "task failed";
    case CVN_ERR_CLOSED: return "closed";
    case CVN_ERR_WOULD_BLOCK: return "would block";
    case CVN_ERR_TIMEOUT: return "timeout";
    case CVN_ERR_PANIC: return "panic";
    default: return "error";
  }
}

/* Имя кода для диагностики: `error[Io]`, а не `error[6]`. */
static const char *cvn_err_name(int32_t code) {
  switch (code) {
    case CVN_OK: return "Ok";
    case CVN_ERR_OOM: return "OutOfMemory";
    case CVN_ERR_NO_ALLOC: return "NoAllocator";
    case CVN_ERR_INVALID: return "Invalid";
    case CVN_ERR_BAD_ALIGN: return "BadAlignment";
    case CVN_ERR_BOUNDS: return "Bounds";
    case CVN_ERR_IO: return "Io";
    case CVN_ERR_EOF: return "Eof";
    case CVN_ERR_CANCELLED: return "Cancelled";
    case CVN_ERR_TASK: return "Task";
    case CVN_ERR_CLOSED: return "Closed";
    case CVN_ERR_WOULD_BLOCK: return "WouldBlock";
    case CVN_ERR_TIMEOUT: return "Timeout";
    case CVN_ERR_PANIC: return "Panic";
    default: return "Custom";
  }
}

/* `error[Io] at file:line: сообщение` либо `error[Io]: сообщение`. */
static void format_error(char *buf, size_t n, cvn_error e) {
  const char *origin = cvn_error_origin_text(e);
  if (origin != NULL)
    snprintf(buf, n, "error[%s] at %s: %s", cvn_err_name((int32_t)e.code),
             origin, cvn_error_text(e));
  else
    snprintf(buf, n, "error[%s]: %s", cvn_err_name((int32_t)e.code),
             cvn_error_text(e));
}

void cvn_rt_report_error(cvn_error e) {
  char msg[1024];
  format_error(msg, sizeof msg, e);
  fprintf(stderr, "%s\n", msg);
  if (e.detail != 0)
    fprintf(stderr, "  detail: %d\n", (int)e.detail);
  fflush(stderr);
}

void cvn_cleanup_failed(cvn_error original, cvn_error cleanup) {
  /* Политика Н15: исходная ошибка всегда побеждает на ошибочном выходе,
     поэтому очистка сообщает о себе только этим каналом. */
  char cmsg[1024];
  format_error(cmsg, sizeof cmsg, cleanup);
  if (original.code != 0) {
    char omsg[1024];
    format_error(omsg, sizeof omsg, original);
    fprintf(stderr, "cleanup failed: %s (original: %s)\n", cmsg, omsg);
  } else {
    fprintf(stderr, "cleanup failed: %s\n", cmsg);
  }
  fflush(stderr);
}

cvn_result_i64 cvn_error_i64(int32_t code) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}
