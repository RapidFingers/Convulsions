/* Часы: wall clock snapshot и monotonic-миллисекунды. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_time.h"

#include <stdint.h>
#include <time.h>

#ifdef _WIN32
#include <windows.h>
#endif

static _Thread_local int64_t g_sec = 0;
static _Thread_local int64_t g_nsec = 0;

void cvn_time_snapshot(void) {
#ifdef _WIN32
  FILETIME ft;
  ULARGE_INTEGER u;
  int64_t ticks;
  GetSystemTimeAsFileTime(&ft);
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  /* 100-нс тики с 1601-01-01 → секунды/наносекунды с 1970-01-01. */
  ticks = (int64_t)(u.QuadPart - 116444736000000000ULL);
  g_sec = ticks / 10000000;
  g_nsec = (ticks % 10000000) * 100;
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
    g_sec = (int64_t)ts.tv_sec;
    g_nsec = (int64_t)ts.tv_nsec;
  } else {
    g_sec = (int64_t)time(NULL);
    g_nsec = 0;
  }
#endif
}

int64_t cvn_time_snapshot_sec(void) {
  return g_sec;
}

int64_t cvn_time_snapshot_nsec(void) {
  return g_nsec;
}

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
