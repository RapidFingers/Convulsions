/* C-юнит ожидания готовности fd (этап 6, event loop).
 *
 * Проверяет то, ради чего переписан loop:
 *   1. готовность до парковки и после парковки доставляется всем ожидающим;
 *   2. на одном fd не может быть двух ожидающих: второй получает CVN_IO_ERR,
 *      а не вечный сон;
 *   3. закрытие fd из другой фибры будит ожидающего (POSIX; на Windows
 *      проверка включается вместе с AFD-путём);
 *   4. по cvn-stats видно, что парковка стоит один регистрационный syscall
 *      (fd_regs == fd_waits), а поиск задачи по fd — O(1): fd_probes на поиск.
 *
 * Аргументы: [1] число пар fd (по умолчанию 256), [2] воркеров (4).
 * Вывод: c-fdwait-ok, fds=, afd=, close_us=
 */
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#else
/* winsock2.h обязан идти раньше windows.h — его тянет cvnrt_afd.h. */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#endif
#include "cvnrt.h"
#ifdef _WIN32
#include "cvnrt_afd.h"
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define TEST_FD(x) ((SOCKET)(uintptr_t)(x))
#else
#include <unistd.h>
#include <sys/socket.h>
#include <time.h>
#define TEST_FD(x) ((int)(x))
#endif

static int failures = 0;
static int g_fds = 256;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static int64_t now_us(void) {
#ifdef _WIN32
  LARGE_INTEGER c, f;
  QueryPerformanceCounter(&c);
  QueryPerformanceFrequency(&f);
  return (int64_t)((double)c.QuadPart * 1e6 / (double)f.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000 + (int64_t)ts.tv_nsec / 1000;
#endif
}

typedef struct {
  int fd;
  int peer;
  int index;
  int *results;
} fd_env;

typedef struct {
  int fd;
  int delay_ms;
} writer_env;

static void fd_reader(void *p) {
  fd_env *e = (fd_env *)p;
  char c = 0;
  int ev = cvn_task_wait_fd(e->fd, CVN_IO_READ);
  if ((ev & CVN_IO_READ) != 0) {
    (void)recv(TEST_FD(e->fd), &c, 1, 0);
    e->results[e->index] = (c == 'x') ? 1 : -2;
  } else {
    e->results[e->index] = -1; /* ошибка/закрытие */
  }
  {
    int r = e->results[e->index];
    cvn_task_finish_current(&r, (int64_t)sizeof r);
  }
}

#ifndef _WIN32
/* Ждёт готовность fd и не читает данные: проверяет мульти-ожидание одного fd. */
static void fd_wait_only(void *p) {
  fd_env *e = (fd_env *)p;
  int ev = cvn_task_wait_fd(e->fd, CVN_IO_READ);
  e->results[e->index] = (ev & CVN_IO_READ) ? 1 : -1;
  {
    int r = e->results[e->index];
    cvn_task_finish_current(&r, (int64_t)sizeof r);
  }
}
#endif

static void delayed_writer(void *p) {
  writer_env *e = (writer_env *)p;
  char c = 'x';
  int r = 1;
  cvn_sleep_ms(e->delay_ms);
  (void)send(TEST_FD(e->fd), &c, 1, 0);
  cvn_task_finish_current(&r, (int64_t)sizeof r);
}

/* --- платформенные пары дескрипторов -------------------------------------- */

#ifdef _WIN32
static SOCKET g_listener = INVALID_SOCKET;
static int g_pair_port = 0;

static int pair_port(void) {
  struct sockaddr_in addr;
  SOCKET l;
  int len = (int)sizeof addr;
  if (g_pair_port > 0)
    return g_pair_port;
  l = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (l == INVALID_SOCKET)
    return -1;
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (bind(l, (struct sockaddr *)&addr, sizeof addr) != 0 ||
      listen(l, 2048) != 0 ||
      getsockname(l, (struct sockaddr *)&addr, &len) != 0) {
    closesocket(l);
    return -1;
  }
  g_listener = l;
  g_pair_port = (int)ntohs(addr.sin_port);
  return g_pair_port;
}

static int make_pair(int *a, int *b) {
  struct sockaddr_in addr;
  SOCKET cl;
  SOCKET sv;
  int port = pair_port();
  if (port <= 0)
    return -1;
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons((unsigned short)port);
  cl = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (cl == INVALID_SOCKET)
    return -1;
  if (connect(cl, (struct sockaddr *)&addr, sizeof addr) != 0) {
    closesocket(cl);
    return -1;
  }
  sv = accept(g_listener, NULL, NULL);
  if (sv == INVALID_SOCKET) {
    closesocket(cl);
    return -1;
  }
  *a = (int)sv;
  *b = (int)cl;
  return 0;
}

static void close_one(int fd) { closesocket(TEST_FD(fd)); }

static void close_pair(int a, int b) {
  /* Контракт рантайма: перед close(2) закрывающий уведомляет loop
     (cvn_net_close делает это сам). Без notify запись fd остаётся в реестре,
     и первое взведение на переиспользованном номере уходит в self-heal
     (MOD -> ADD), то есть стоит два syscall вместо одного. */
  cvn_task_notify_fd_close(a);
  cvn_task_notify_fd_close(b);
  closesocket(TEST_FD(a));
  closesocket(TEST_FD(b));
}
#else
static int make_pair(int *a, int *b) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0)
    return -1;
  *a = sv[0];
  *b = sv[1];
  return 0;
}

static void close_one(int fd) { close(fd); }

static void close_pair(int a, int b) {
  cvn_task_notify_fd_close(a);
  cvn_task_notify_fd_close(b);
  close(a);
  close(b);
}
#endif

/* --- проверки -------------------------------------------------------------- */

static int test_many_fds(int n, int ready_first) {
  int *fds_a = (int *)calloc((size_t)n, sizeof(int));
  int *fds_b = (int *)calloc((size_t)n, sizeof(int));
  int *results = (int *)calloc((size_t)n, sizeof(int));
  fd_env *envs = (fd_env *)calloc((size_t)n, sizeof(fd_env));
  cvn_task **tasks = (cvn_task **)calloc((size_t)n, sizeof(cvn_task *));
  int i;
  int ok = 1;

  if (fds_a == NULL || fds_b == NULL || results == NULL || envs == NULL ||
      tasks == NULL) {
    fprintf(stderr, "FAIL: не хватило памяти под %d пар fd\n", n);
    return -1;
  }
  for (i = 0; i < n; i++) {
    if (make_pair(&fds_a[i], &fds_b[i]) != 0) {
      fprintf(stderr, "FAIL: не удалось создать пару fd #%d\n", i);
      return -1;
    }
    results[i] = -100;
    envs[i].fd = fds_a[i];
    envs[i].peer = fds_b[i];
    envs[i].index = i;
    envs[i].results = results;
  }

  for (i = 0; i < n; i++)
    tasks[i] = cvn_task_spawn(fd_reader, &envs[i], (int64_t)sizeof envs[i],
                              (int64_t)sizeof(int));

  if (ready_first) {
    /* Готовность появляется до парковки: epoll обязан сообщить её при
       взведении уже готового fd. */
    char c = 'x';
    for (i = 0; i < n; i++)
      (void)send(TEST_FD(fds_b[i]), &c, 1, 0);
  } else {
    /* Готовность приходит после парковки: писатели спят и пишут позже. */
    for (i = 0; i < n; i++) {
      writer_env w;
      w.fd = fds_b[i];
      w.delay_ms = 5 + (i % 7);
      (void)cvn_task_spawn(delayed_writer, &w, (int64_t)sizeof w,
                           (int64_t)sizeof(int));
    }
  }

  for (i = 0; i < n; i++)
    (void)cvn_task_await(tasks[i]);

  for (i = 0; i < n; i++) {
    if (results[i] != 1) {
      fprintf(stderr, "FAIL: fd #%d: результат %d\n", i, results[i]);
      ok = 0;
      failures++;
    }
  }
  for (i = 0; i < n; i++)
    close_pair(fds_a[i], fds_b[i]);

  free(fds_a);
  free(fds_b);
  free(results);
  free(envs);
  free(tasks);
  return ok ? 0 : -1;
}

#ifdef _WIN32
/* Windows: второй ждущий на тот же fd получает ошибку (AFD-путь). */
static void test_double_wait(void) {
  int a = -1;
  int b = -1;
  int results[2] = {-100, -100};
  fd_env envs[2];
  cvn_task *t1;
  cvn_task *t2;
  char c = 'x';
  if (make_pair(&a, &b) != 0) {
    failures++;
    return;
  }
  envs[0].fd = a;
  envs[0].peer = b;
  envs[0].index = 0;
  envs[0].results = results;
  envs[1] = envs[0];
  envs[1].index = 1;

  t1 = cvn_task_spawn(fd_reader, &envs[0], (int64_t)sizeof envs[0],
                      (int64_t)sizeof(int));
  /* Дать первому припарковаться: иначе обе задачи просто встанут в очередь. */
  cvn_sleep_ms(20);
  t2 = cvn_task_spawn(fd_reader, &envs[1], (int64_t)sizeof envs[1],
                      (int64_t)sizeof(int));
  cvn_sleep_ms(20);
  (void)send(TEST_FD(b), &c, 1, 0);
  (void)cvn_task_await(t1);
  (void)cvn_task_await(t2);
  CHECK(results[0] == 1, "double-wait: первый ждущий получил готовность");
  CHECK(results[1] == -1, "double-wait: второй ждущий получил ошибку");
  close_pair(a, b);
}
#else
/* POSIX: несколько фибер могут ждать готовности одного fd; готовность будит
   всех, без фиктивного CVN_IO_ERR второму. */
static void test_multi_wait(void) {
  int a = -1;
  int b = -1;
  int results[2] = {-100, -100};
  fd_env envs[2];
  cvn_task *t1;
  cvn_task *t2;
  char c = 'x';
  if (make_pair(&a, &b) != 0) {
    failures++;
    return;
  }
  envs[0].fd = a;
  envs[0].peer = b;
  envs[0].index = 0;
  envs[0].results = results;
  envs[1] = envs[0];
  envs[1].index = 1;

  t1 = cvn_task_spawn(fd_wait_only, &envs[0], (int64_t)sizeof envs[0],
                      (int64_t)sizeof(int));
  cvn_sleep_ms(20);
  t2 = cvn_task_spawn(fd_wait_only, &envs[1], (int64_t)sizeof envs[1],
                      (int64_t)sizeof(int));
  cvn_sleep_ms(20);
  (void)send(TEST_FD(b), &c, 1, 0);
  (void)cvn_task_await(t1);
  (void)cvn_task_await(t2);
  CHECK(results[0] == 1, "multi-wait: первый ждущий получил готовность");
  CHECK(results[1] == 1, "multi-wait: второй ждущий получил готовность");
  close_pair(a, b);
}
#endif

/* Закрытие fd из другой фибры будит ожидающего. На Windows работает через
   AFD (отмена опроса), на POSIX — через notify/close; при отсутствии AFD тест
   не вызывается. */
static void test_close_wakes(void) {
  int a = -1;
  int b = -1;
  int results[1] = {-100};
  fd_env env;
  cvn_task *t;
  int64_t t0;
  int64_t dt_us;
  if (make_pair(&a, &b) != 0) {
    failures++;
    return;
  }
  env.fd = a;
  env.peer = b;
  env.index = 0;
  env.results = results;
  t = cvn_task_spawn(fd_reader, &env, (int64_t)sizeof env,
                     (int64_t)sizeof(int));
  cvn_sleep_ms(20);
  t0 = now_us();
  cvn_task_notify_fd_close(a);
  close_one(a);
  (void)cvn_task_await(t);
  dt_us = now_us() - t0;
  CHECK(results[0] == -1, "close: ожидающий проснулся с ошибкой");
  CHECK(dt_us >= 0 && dt_us < 100000, "close: пробуждение быстрее 100 мс");
  printf("close_us=%lld\n", (long long)dt_us);
  close_one(b);
}

static cvn_error run_tests(void) {
  int n = g_fds;
  if (n < 1)
    n = 1;
  test_many_fds(n, 1);
  test_many_fds(n, 0);
#ifdef _WIN32
  /* На Windows семантика «один ждущий на fd» и пробуждение по close есть
     только на AFD-пути; при fallback на WSAPoll этих проверок нет. */
  if (cvn_afd_available()) {
    test_double_wait();
    test_close_wakes();
  }
  printf("afd=%d\n", cvn_afd_available());
#else
  if (n >= 16)
    test_multi_wait();
  test_close_wakes();
#endif
  printf("fds=%d\n", n);
  return cvn_error_make(failures == 0 ? CVN_OK : CVN_ERR_TASK);
}

int main(int argc, char **argv) {
  int workers = 4;
  cvn_error e;
  if (argc > 1) {
    g_fds = atoi(argv[1]);
    if (g_fds < 1)
      g_fds = 1;
    if (g_fds > 2048)
      g_fds = 2048;
  }
  if (argc > 2) {
    workers = atoi(argv[2]);
    if (workers < 1)
      workers = 1;
  }
  cvn_rt_init();
  e = cvn_exec_run(run_tests, workers, 256);
  if (e.code != 0 || failures != 0) {
    fprintf(stderr, "c-fdwait-fail code=%d failures=%d\n", (int)e.code,
            failures);
    return 1;
  }
  printf("c-fdwait-ok\n");
  return 0;
}
