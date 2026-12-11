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
      return make_error(CVN_ERR_IO, (int32_t)errno);
  }
  if (fputc('\n', out) == EOF)
    return make_error(CVN_ERR_IO, (int32_t)errno);
  if (fflush(out) != 0)
    return make_error(CVN_ERR_IO, (int32_t)errno);
  return make_error(CVN_OK, 0);
}

cvn_error cvn_io_println(cvn_string s) { return write_line(stdout, s); }

cvn_error cvn_io_eprintln(cvn_string s) { return write_line(stderr, s); }

cvn_print_part cvn_pp_text(const char *p, int64_t n) {
  cvn_print_part r;
  r.kind = 0;
  r.i = 0;
  r.ptr = p;
  r.len = n;
  return r;
}

cvn_print_part cvn_pp_int(int64_t v) {
  cvn_print_part r;
  r.kind = 1;
  r.i = v;
  r.ptr = NULL;
  r.len = 0;
  return r;
}

cvn_print_part cvn_pp_bool(bool v) {
  cvn_print_part r;
  r.kind = 2;
  r.i = v ? 1 : 0;
  r.ptr = NULL;
  r.len = 0;
  return r;
}

cvn_print_part cvn_pp_str(cvn_string s) {
  cvn_print_part r;
  r.kind = 3;
  r.i = 0;
  r.ptr = s.ptr;
  r.len = s.len;
  return r;
}

cvn_error cvn_io_print_parts(const cvn_print_part *parts, int64_t n) {
  for (int64_t k = 0; k < n; k++) {
    const cvn_print_part *p = &parts[k];
    switch (p->kind) {
    case 0:
    case 3:
      if (p->len > 0) {
        size_t want = (size_t)p->len;
        if (fwrite(p->ptr, 1, want, stdout) != want)
          return make_error(CVN_ERR_IO, (int32_t)errno);
      }
      break;
    case 1: {
      char buf[32];
      int m = snprintf(buf, sizeof buf, "%lld", (long long)p->i);
      if (m < 0)
        return make_error(CVN_ERR_IO, (int32_t)errno);
      if (m > 0 && fwrite(buf, 1, (size_t)m, stdout) != (size_t)m)
        return make_error(CVN_ERR_IO, (int32_t)errno);
      break;
    }
    case 2: {
      const char *text = p->i != 0 ? "true" : "false";
      size_t want = p->i != 0 ? 4u : 5u;
      if (fwrite(text, 1, want, stdout) != want)
        return make_error(CVN_ERR_IO, (int32_t)errno);
      break;
    }
    default:
      return make_error(CVN_ERR_INVALID, 0);
    }
  }
  if (fputc('\n', stdout) == EOF)
    return make_error(CVN_ERR_IO, (int32_t)errno);
  if (fflush(stdout) != 0)
    return make_error(CVN_ERR_IO, (int32_t)errno);
  return make_error(CVN_OK, 0);
}
