/* Core runtime: errors, init/report, assert/panic. */
#include "cvnrt_internal.h"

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
_Static_assert(sizeof(cvn_error) == 24, "error ABI");

cvn_error cvn_error_make(int32_t code) {
  return cvn_make_error_payload(code, 0);
}

void cvn_rt_init(void) {
#ifdef CVN_DEBUG_ALLOC
  cvn_debug_global_init();
#endif
#ifdef _WIN32
  _setmode(_fileno(stdout), _O_BINARY);
  _setmode(_fileno(stderr), _O_BINARY);
#endif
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

void cvn_rt_report_error(cvn_error e) {
  fprintf(stderr, "error[%d]: %s\n", (int)e.code, cvn_error_message(e.code));
  if (e.code == CVN_ERR_IO && e.payload != 0)
    fprintf(stderr, "  errno: %d\n", (int)e.payload);
  fflush(stderr);
}

/* Имя кода для диагностики очисток: `error[Io]`, а не `error[6]`.
   Этап 3 (происхождение) расширит отчёт тем же именем. */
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

void cvn_cleanup_failed(cvn_error original, cvn_error cleanup) {
  /* Политика Н15: исходная ошибка всегда побеждает на ошибочном выходе,
     поэтому очистка сообщает о себе только этим каналом. */
  if (original.code != 0)
    fprintf(stderr, "cleanup failed: error[%s] %s (original: error[%s] %s)\n",
            cvn_err_name(cleanup.code), cvn_error_message(cleanup.code),
            cvn_err_name(original.code), cvn_error_message(original.code));
  else
    fprintf(stderr, "cleanup failed: error[%s] %s\n",
            cvn_err_name(cleanup.code), cvn_error_message(cleanup.code));
  fflush(stderr);
}
cvn_result_i64 cvn_error_i64(int32_t code) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}