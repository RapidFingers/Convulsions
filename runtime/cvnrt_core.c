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

void cvn_rt_assert_fail(const char *where, const char *msg) {
  fprintf(stderr, "assertion failed: %s", where != NULL ? where : "?");
  if (msg != NULL && msg[0] != '\0')
    fprintf(stderr, ": %s", msg);
  fputc('\n', stderr);
  fflush(stderr);
  exit(2);
}

void cvn_panic(cvn_string msg) {
  fprintf(stderr, "panic: ");
  if (msg.ptr != NULL && msg.len > 0)
    fwrite(msg.ptr, 1, (size_t)msg.len, stderr);
  fputc('\n', stderr);
  fflush(stderr);
  exit(2);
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
    default: return "error";
  }
}

void cvn_rt_report_error(cvn_error e) {
  fprintf(stderr, "error[%d]: %s\n", (int)e.code, cvn_error_message(e.code));
  if (e.code == CVN_ERR_IO && e.payload != 0)
    fprintf(stderr, "  errno: %d\n", (int)e.payload);
  fflush(stderr);
}
cvn_result_i64 cvn_error_i64(int32_t code) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}