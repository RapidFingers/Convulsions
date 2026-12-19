/* Часы: wall clock snapshot и monotonic-миллисекунды. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_time.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <stdint.h>
#include <time.h>

#ifdef _WIN32
#include <windows.h>
#endif

typedef struct cvn_time_tls {
  int64_t sec;
  int64_t nsec;
} cvn_time_tls;

static cvn_time_tls *time_tls(void) {
#ifdef _WIN32
  return (cvn_time_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_TIME,
                                       sizeof(cvn_time_tls));
#else
  static _Thread_local cvn_time_tls t;
  return &t;
#endif
}

void cvn_time_snapshot(void) {
  cvn_time_tls *t = time_tls();
#ifdef _WIN32
  FILETIME ft;
  ULARGE_INTEGER u;
  int64_t ticks;
  GetSystemTimeAsFileTime(&ft);
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  /* 100-нс тики с 1601-01-01 → секунды/наносекунды с 1970-01-01. */
  ticks = (int64_t)(u.QuadPart - 116444736000000000ULL);
  t->sec = ticks / 10000000;
  t->nsec = (ticks % 10000000) * 100;
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
    t->sec = (int64_t)ts.tv_sec;
    t->nsec = (int64_t)ts.tv_nsec;
  } else {
    t->sec = (int64_t)time(NULL);
    t->nsec = 0;
  }
#endif
}

int64_t cvn_time_snapshot_sec(void) { return time_tls()->sec; }

int64_t cvn_time_snapshot_nsec(void) { return time_tls()->nsec; }

cvn_result_string cvn_time_str_from_bytes(cvn_allocator a, const uint8_t *p,
                                          int64_t n) {
  return cvn_str_from_bytes_len(a, (const char *)p, n);
}

int64_t cvn_time_monotonic_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
    return 0;
  return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
#endif
}
