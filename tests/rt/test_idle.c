/* C-юнит этапа 5: простой воркеров не жжёт процессор.
 *
 * До этапа 5 каждый воркер просыпался из condvar 100 раз в секунду (таймаут
 * 10 мс), даже когда работы не было. Теперь ожидание — до пробуждения от
 * постановки задачи, со страховочным таймаутом 5000 мс, поэтому за 300 мс
 * простоя не должно быть почти ничего.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

#ifndef IDLE_SLEEP_MS
#define IDLE_SLEEP_MS 300
#endif
/* Порог с запасом: на загруженной машине измерение шумное, а интересует
   порядок — сотни миллисекунд против десятков. */
#ifndef IDLE_CPU_BUDGET_MS
#define IDLE_CPU_BUDGET_MS 30
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static int64_t cpu_ms(void) {
#ifdef _WIN32
  FILETIME c, e, k, u;
  ULARGE_INTEGER kk, uu;
  if (!GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u))
    return -1;
  kk.LowPart = k.dwLowDateTime;
  kk.HighPart = k.dwHighDateTime;
  uu.LowPart = u.dwLowDateTime;
  uu.HighPart = u.dwHighDateTime;
  return (int64_t)((kk.QuadPart + uu.QuadPart) / 10000);
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) != 0)
    return -1;
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

static int g_workers = 12;

static cvn_error run_tests(void) {
  int64_t c0;
  int64_t c1;
  int64_t used;
  c0 = cpu_ms();
  cvn_sleep_ms(IDLE_SLEEP_MS);
  c1 = cpu_ms();
  used = (c0 >= 0 && c1 >= 0) ? (c1 - c0) : -1;
  printf("idle_cpu_ms=%lld workers=%d\n", (long long)used, g_workers);
  if (used >= 0)
    CHECK(used < IDLE_CPU_BUDGET_MS, "idle workers do not burn CPU");
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  cvn_error e;
  if (argc > 1) {
    g_workers = atoi(argv[1]);
    if (g_workers < 1)
      g_workers = 1;
    if (g_workers > 16)
      g_workers = 16;
  }
  e = cvn_exec_run_mode(CVN_THREADS_FIBER_SYNC, run_tests, g_workers, 64);
  if (e.code != 0) {
    fprintf(stderr, "exec error: %d\n", (int)e.code);
    return 2;
  }
  if (failures != 0)
    return 1;
  printf("c-idle-ok\n");
  return 0;
}
