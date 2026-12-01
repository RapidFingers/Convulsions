/* stdout println. */
#include "cvnrt_internal.h"

#include <errno.h>
#include <stdio.h>

cvn_error cvn_io_println(cvn_string s) {
  if (s.len < 0)
    return make_error(CVN_ERR_INVALID, 0);
  if (s.len > 0) {
    size_t want = (size_t)s.len;
    if (fwrite(s.ptr, 1, want, stdout) != want)
      return make_error(CVN_ERR_IO, (uintptr_t)errno);
  }
  if (fputc('\n', stdout) == EOF)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  if (fflush(stdout) != 0)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  return make_error(CVN_OK, 0);
}