/* HTTP Date. */
#include "cvnrt_internal.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <time.h>

typedef struct cvn_http_tls {
  char buf[64];
  time_t cached;
  int have;
} cvn_http_tls;

static cvn_http_tls *http_tls(void) {
#ifdef _WIN32
  return (cvn_http_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_HTTP,
                                       sizeof(cvn_http_tls));
#else
  static _Thread_local cvn_http_tls t;
  return &t;
#endif
}

cvn_string cvn_http_date(void) {
  cvn_http_tls *t = http_tls();
  time_t now = time(NULL);
  struct tm tmv;
  cvn_string out;
  if (!t->have || now != t->cached) {
#ifdef _WIN32
    if (gmtime_s(&tmv, &now) != 0)
      return cvn_str_empty;
#else
    if (gmtime_r(&now, &tmv) == NULL)
      return cvn_str_empty;
#endif
    if (strftime(t->buf, sizeof t->buf, "%a, %d %b %Y %H:%M:%S GMT",
                 &tmv) == 0)
      return cvn_str_empty;
    t->cached = now;
    t->have = 1;
  }
  memset(&out, 0, sizeof out);
  out.ptr = t->buf;
  out.len = (int64_t)strlen(t->buf);
  out.cap = (int64_t)sizeof t->buf;
  out.alloc.vtable = NULL;
  out.alloc.state = NULL;
  return out;
}
