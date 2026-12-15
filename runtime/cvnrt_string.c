/* Strings: owning cvn_string. */
#include "cvnrt_internal.h"

#include <stdint.h>
#include <string.h>

static char cvn_empty_buf[1] = {0};
const cvn_string cvn_str_empty = {cvn_empty_buf, 0, 1, {NULL, NULL}};
cvn_result_string cvn_str_concat(cvn_allocator a, cvn_string x, cvn_string y) {
  int64_t total, cap;
  char *p;

  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return error_result(make_error(CVN_ERR_NO_ALLOC, 0));
  if (x.len < 0 || y.len < 0 || x.len > INT64_MAX - y.len - 1)
    return error_result(make_error(CVN_ERR_INVALID, 0));

  total = x.len + y.len;
  cap = total + 1;
  p = (char *)a.vtable->alloc(a.state, (size_t)cap, 1);
  if (p == NULL)
    return error_result(make_error(CVN_ERR_OOM, 0));

  if (x.len > 0)
    memcpy(p, x.ptr, (size_t)x.len);
  if (y.len > 0)
    memcpy(p + x.len, y.ptr, (size_t)y.len);
  p[total] = '\0';

  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok.ptr = p;
  r.u.ok.len = total;
  r.u.ok.cap = cap;
  r.u.ok.alloc = a;
  return r;
}

cvn_result_string cvn_str_from_bytes_len(cvn_allocator a, const char *p,
                                         int64_t n) {
  cvn_result_string r;
  char *out;
  if (n < 0 || (n > 0 && p == NULL))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return error_result(make_error(CVN_ERR_NO_ALLOC, 0));
  if (n > INT64_MAX - 1)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  out = (char *)a.vtable->alloc(a.state, (size_t)(n + 1), 1);
  if (out == NULL)
    return error_result(make_error(CVN_ERR_OOM, 0));
  if (n > 0)
    memcpy(out, p, (size_t)n);
  out[n] = '\0';
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok.ptr = out;
  r.u.ok.len = n;
  r.u.ok.cap = n + 1;
  r.u.ok.alloc = a;
  return r;
}

cvn_result_string cvn_str_from_byteptr(cvn_allocator a, const uint8_t *p,
                                       int64_t n) {
  return cvn_str_from_bytes_len(a, (const char *)p, n);
}

cvn_result_string cvn_str_from_cstr(cvn_allocator a, const char *p) {
  if (p == NULL)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  return cvn_str_from_bytes_len(a, p, (int64_t)strlen(p));
}

void *cvn_str_cstr(cvn_string s) {
  return (void *)s.ptr;
}

void cvn_str_destroy(cvn_string *s) {
  if (s == NULL)
    return;
  if (s->ptr == NULL)
    return;
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_begin((void *)s, (int64_t)sizeof *s, "string");
#endif
  if (s->alloc.vtable != NULL && s->alloc.vtable->free != NULL)
    s->alloc.vtable->free(s->alloc.state, s->ptr, (size_t)s->cap);
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_end((void *)s, (int64_t)sizeof *s, "string");
#endif
}

bool cvn_str_equal(cvn_string x, cvn_string y) {
  if (x.len != y.len)
    return false;
  if (x.len == 0)
    return true;
  if (x.ptr == NULL || y.ptr == NULL)
    return false;
  return memcmp(x.ptr, y.ptr, (size_t)x.len) == 0;
}