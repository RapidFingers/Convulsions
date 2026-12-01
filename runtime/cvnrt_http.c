/* HTTP Date. */
#include "cvnrt_internal.h"

#include <time.h>

cvn_string cvn_http_date(void) {
  static _Thread_local char buf[64];
  static _Thread_local time_t cached = 0;
  static _Thread_local int have = 0;
  time_t now = time(NULL);
  struct tm tmv;
  cvn_string out;
  if (!have || now != cached) {
#ifdef _WIN32
    if (gmtime_s(&tmv, &now) != 0)
      return cvn_str_empty;
#else
    if (gmtime_r(&now, &tmv) == NULL)
      return cvn_str_empty;
#endif
    if (strftime(buf, sizeof buf, "%a, %d %b %Y %H:%M:%S GMT",
                 &tmv) == 0)
      return cvn_str_empty;
    cached = now;
    have = 1;
  }
  memset(&out, 0, sizeof out);
  out.ptr = buf;
  out.len = (int64_t)strlen(buf);
  out.cap = (int64_t)sizeof buf;
  out.alloc.vtable = NULL;
  out.alloc.state = NULL;
  return out;
}