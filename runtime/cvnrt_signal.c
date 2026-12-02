/* Сигналы и graceful shutdown: обработчики + отложенная доставка в loop. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_signal.h"
#include "cvnrt_signal_internal.h"
#include "cvnrt_internal.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <signal.h>
#include <unistd.h>
#endif

#define CVN_SIGNAL_DEFAULT_GRACE_MS 5000

/* Флаг, который ставит обработчик: только он и ничего больше. */
#ifdef _WIN32
static volatile LONG g_pending = 0;
#else
static volatile sig_atomic_t g_pending = 0;
#endif

static atomic_int g_requested = 0;
static atomic_int g_number = 0;
static atomic_int g_count = 0;
static atomic_int g_hook_runs = 0;

static cvn_event *g_event = NULL;
static atomic_flag g_state_lock = ATOMIC_FLAG_INIT;
static int g_installed = 0;
static int g_grace_ms = CVN_SIGNAL_DEFAULT_GRACE_MS;

#ifndef _WIN32
static struct sigaction g_old_int;
static struct sigaction g_old_term;
#endif

static void state_lock(void) {
  while (atomic_flag_test_and_set(&g_state_lock)) {
  }
}

static void state_unlock(void) { atomic_flag_clear(&g_state_lock); }

static void ensure_state(void) {
  state_lock();
  if (g_event == NULL)
    g_event = cvn_event_new();
  state_unlock();
}

static int take_pending(void) {
#ifdef _WIN32
  return (int)InterlockedExchange(&g_pending, 0);
#else
  sig_atomic_t p = g_pending;
  g_pending = 0;
  return (int)p;
#endif
}

static void set_pending(int sig) {
#ifdef _WIN32
  (void)InterlockedExchange(&g_pending, (LONG)sig);
#else
  g_pending = (sig_atomic_t)sig;
#endif
}

/* Единая доставка: первый сигнал задаёт номер, остальные считаются. */
static void deliver(int sig) {
  int expected = 0;
  ensure_state();
  if (atomic_compare_exchange_strong(&g_requested, &expected, 1)) {
    atomic_store(&g_number, sig);
    atomic_store(&g_count, 1);
  } else {
    atomic_fetch_add(&g_count, 1);
  }
  if (g_event != NULL)
    cvn_event_set(g_event);
}

static void deliver_pending(void) {
  int p = take_pending();
  if (p != 0)
    deliver(p);
}

/* Вызывается в потоке loop'а на каждой итерации. */
static void signal_poll_hook(void) {
  atomic_fetch_add(&g_hook_runs, 1);
  deliver_pending();
}

#ifdef _WIN32
static BOOL WINAPI console_handler(DWORD type) {
  int sig;
  int closing = 0;
  switch (type) {
    case CTRL_C_EVENT:
      sig = CVN_SIGNAL_INT;
      break;
    case CTRL_BREAK_EVENT:
      sig = CVN_SIGNAL_BREAK;
      break;
    case CTRL_CLOSE_EVENT:
    case CTRL_LOGOFF_EVENT:
    case CTRL_SHUTDOWN_EVENT:
      sig = CVN_SIGNAL_TERM;
      closing = 1;
      break;
    default:
      return FALSE;
  }
  set_pending(sig);
  /* Обработчик консоли — отдельный поток ОС; будить loop можно безопасно. */
  cvn_loop_wake_async();
  if (closing) {
    /* ОС завершит процесс сама; даём программе время на уборку. */
    int waited = 0;
    while (waited < g_grace_ms) {
      Sleep(50);
      waited += 50;
    }
  }
  return TRUE;
}
#else
static void posix_handler(int sig) {
  set_pending(sig);
  /* Только async-signal-safe действия: флаг и write() в wake-pipe. */
  cvn_loop_wake_async();
}
#endif

static int grace_from_env(void) {
  const char *v = getenv("CVN_SHUTDOWN_GRACE_MS");
  long n;
  if (v == NULL || *v == '\0')
    return CVN_SIGNAL_DEFAULT_GRACE_MS;
  n = strtol(v, NULL, 10);
  if (n < 0)
    n = 0;
  if (n > 60000)
    n = 60000;
  return (int)n;
}

cvn_error cvn_signal_install(void) {
  if (g_installed)
    return cvn_error_make(CVN_OK);
  ensure_state();
  if (g_event == NULL)
    return cvn_error_make(CVN_ERR_OOM);
  g_grace_ms = grace_from_env();
#ifdef _WIN32
  if (!SetConsoleCtrlHandler(console_handler, TRUE))
    return cvn_error_make(CVN_ERR_IO);
#else
  {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = posix_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    if (sigaction(SIGINT, &sa, &g_old_int) != 0)
      return cvn_error_make(CVN_ERR_IO);
    if (sigaction(SIGTERM, &sa, &g_old_term) != 0) {
      (void)sigaction(SIGINT, &g_old_int, NULL);
      return cvn_error_make(CVN_ERR_IO);
    }
  }
#endif
  cvn_loop_set_poll_hook(signal_poll_hook);
  g_installed = 1;
  (void)atexit(cvn_signal_restore);
  return cvn_error_make(CVN_OK);
}

void cvn_signal_restore(void) {
  if (!g_installed)
    return;
#ifdef _WIN32
  (void)SetConsoleCtrlHandler(console_handler, FALSE);
#else
  (void)sigaction(SIGINT, &g_old_int, NULL);
  (void)sigaction(SIGTERM, &g_old_term, NULL);
#endif
  cvn_loop_set_poll_hook(NULL);
  g_installed = 0;
}

bool cvn_signal_requested(void) {
  deliver_pending();
  return atomic_load(&g_requested) != 0;
}

int64_t cvn_signal_number(void) {
  deliver_pending();
  return (int64_t)atomic_load(&g_number);
}

int64_t cvn_signal_count(void) {
  deliver_pending();
  return (int64_t)atomic_load(&g_count);
}

void cvn_signal_request(void) {
  deliver(0);
}

void cvn_signal_await(void) {
  ensure_state();
  for (;;) {
    if (cvn_signal_requested())
      return;
    if (g_event == NULL)
      return;
    cvn_event_wait(g_event);
    if (cvn_signal_requested())
      return;
  }
}

void cvn_signal_test_deliver(int sig) {
  set_pending(sig);
  cvn_loop_wake_async();
}

void cvn_signal_test_reset(void) {
  state_lock();
  (void)take_pending();
  atomic_store(&g_requested, 0);
  atomic_store(&g_number, 0);
  atomic_store(&g_count, 0);
  if (g_event != NULL) {
    cvn_event_free(g_event);
    g_event = cvn_event_new();
  }
  state_unlock();
}

int64_t cvn_signal_test_hook_runs(void) {
  return (int64_t)atomic_load(&g_hook_runs);
}
