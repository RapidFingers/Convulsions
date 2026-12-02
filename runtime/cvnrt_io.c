/* stdout/stderr println. */
#include "cvnrt_internal.h"

#include <errno.h>
#include <stdio.h>

static cvn_error write_line(FILE *out, cvn_string s) {
  if (s.len < 0)
    return make_error(CVN_ERR_INVALID, 0);
  if (s.len > 0) {
    size_t want = (size_t)s.len;
    if (fwrite(s.ptr, 1, want, out) != want)
      return make_error(CVN_ERR_IO, (uintptr_t)errno);
  }
  if (fputc('\n', out) == EOF)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  if (fflush(out) != 0)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  return make_error(CVN_OK, 0);
}

cvn_error cvn_io_println(cvn_string s) { return write_line(stdout, s); }

cvn_error cvn_io_eprintln(cvn_string s) { return write_line(stderr, s); }
