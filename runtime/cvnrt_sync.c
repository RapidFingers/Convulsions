/* WaitGroup/Cancel: atomics + cooperative sleep polling. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_sync.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

struct cvn_waitgroup {
  atomic_int count;
};

struct cvn_cancel {
  atomic_int requested;
};

static void sync_pause(void) {
  if (cvn_task_current() != NULL) {
    cvn_sleep_ms(1);
    return;
  }
#ifdef _WIN32
  Sleep(1);
#else
  {
    struct timespec ts;
    ts.tv_sec = 0;
    ts.tv_nsec = 1000000;
    (void)nanosleep(&ts, NULL);
  }
#endif
}

static int64_t sync_now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

cvn_waitgroup *cvn_waitgroup_new(void) {
  cvn_waitgroup *wg = (cvn_waitgroup *)calloc(1, sizeof *wg);
  if (wg == NULL)
    return NULL;
  atomic_init(&wg->count, 0);
  return wg;
}

void cvn_waitgroup_free(cvn_waitgroup *wg) { free(wg); }

void cvn_waitgroup_add(cvn_waitgroup *wg, int32_t n) {
  if (wg == NULL || n <= 0)
    return;
  atomic_fetch_add(&wg->count, n);
}

void cvn_waitgroup_done(cvn_waitgroup *wg) {
  if (wg == NULL)
    return;
  atomic_fetch_sub(&wg->count, 1);
}

int32_t cvn_waitgroup_count(cvn_waitgroup *wg) {
  if (wg == NULL)
    return 0;
  return atomic_load(&wg->count);
}

bool cvn_waitgroup_wait(cvn_waitgroup *wg, int64_t ms) {
  int64_t deadline;
  if (wg == NULL)
    return true;
  if (atomic_load(&wg->count) <= 0)
    return true;
  deadline = ms < 0 ? 0 : sync_now_ms() + ms;
  for (;;) {
    if (atomic_load(&wg->count) <= 0)
      return true;
    if (ms >= 0 && sync_now_ms() >= deadline)
      return atomic_load(&wg->count) <= 0;
    sync_pause();
  }
}

cvn_cancel *cvn_cancel_new(void) {
  cvn_cancel *c = (cvn_cancel *)calloc(1, sizeof *c);
  if (c == NULL)
    return NULL;
  atomic_init(&c->requested, 0);
  return c;
}

void cvn_cancel_free(cvn_cancel *c) { free(c); }

void cvn_cancel_request(cvn_cancel *c) {
  if (c != NULL)
    atomic_store(&c->requested, 1);
}

bool cvn_cancel_requested(cvn_cancel *c) {
  return c != NULL && atomic_load(&c->requested) != 0;
}
