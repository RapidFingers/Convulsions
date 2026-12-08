/* Нагрузчик для bench/echo_server: N соединений, K сообщений на соединение.
 *
 * Предмет замера — сервер на Convulsions, поэтому клиент намеренно простой и
 * чужой: блокирующий сокет и один поток на соединение. Так все N соединений
 * держат по одному запросу в полёте одновременно (сервер видит ровно N
 * ожидающих fd), а клиентская работа не делит воркер с сервером: это отдельный
 * процесс.
 *
 * Метрики печатаются строками key=value и парсятся run_bench.sh/.ps1:
 *   conns= msgs= payload= errors= elapsed_us= qps= p50_us= p99_us= max_us= ok=
 *
 * Сборка:
 *   Windows: gcc -O2 -o echo_client.exe client.c -lws2_32
 *   POSIX:   gcc -O2 -pthread -o echo_client client.c
 */
#define _WIN32_WINNT 0x0601

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
typedef SOCKET csock_t;
#define CS_BAD INVALID_SOCKET
#define THREAD_RET DWORD WINAPI
#define THREAD_ARG LPVOID
static void cs_close(csock_t s) { closesocket(s); }
static void cpu_relax(void) { SwitchToThread(); }
static int atomic_inc(volatile int *p) {
  return (int)InterlockedIncrement((volatile LONG *)p);
}
#else
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <pthread.h>
#include <sched.h>
#include <time.h>
typedef int csock_t;
#define CS_BAD (-1)
#define THREAD_RET void *
#define THREAD_ARG void *
static void cs_close(csock_t s) { close(s); }
static void cpu_relax(void) { sched_yield(); }
static int atomic_inc(volatile int *p) { return __sync_add_and_fetch(p, 1); }
#endif

#define MAX_PAYLOAD 4096
#define MAX_CONNS 4096
#define MAX_MSGS 100000

static int g_conns = 64;
static int g_msgs = 50;
static int g_payload = 64;
static int g_port = 0;

static int64_t *g_lat_us = NULL;    /* [conns][msgs], пишет только свой поток */
static int64_t *g_thread_end = NULL;
static volatile int g_connected = 0;
static volatile int g_errors = 0;
static volatile int g_go = 0;
static volatile int64_t g_start_ns = 0;

static int64_t now_ns(void) {
#ifdef _WIN32
  LARGE_INTEGER c, f;
  QueryPerformanceCounter(&c);
  QueryPerformanceFrequency(&f);
  return (int64_t)((double)c.QuadPart * 1e9 / (double)f.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
#endif
}

static int send_all(csock_t s, const char *buf, int n) {
  int off = 0;
  while (off < n) {
    int r = send(s, buf + off, n - off, 0);
    if (r <= 0)
      return -1;
    off += r;
  }
  return 0;
}

static int recv_all(csock_t s, char *buf, int n) {
  int off = 0;
  while (off < n) {
    int r = recv(s, buf + off, n - off, 0);
    if (r <= 0)
      return -1;
    off += r;
  }
  return 0;
}

static csock_t connect_to(uint16_t port) {
  struct sockaddr_in addr;
  csock_t s;
  int one = 1;
  s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (s == CS_BAD)
    return CS_BAD;
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET;
  addr.sin_port = htons(port);
  addr.sin_addr.s_addr = inet_addr("127.0.0.1");
  if (connect(s, (struct sockaddr *)&addr, sizeof addr) != 0) {
    cs_close(s);
    return CS_BAD;
  }
  setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one,
             (int)sizeof one);
  return s;
}

typedef struct {
  int index;
} conn_arg;

static THREAD_RET conn_main(THREAD_ARG param) {
  conn_arg *arg = (conn_arg *)param;
  int index = arg->index;
  int64_t *row = g_lat_us + (int64_t)index * g_msgs;
  char out[MAX_PAYLOAD];
  char in[MAX_PAYLOAD];
  csock_t fd;
  int i;

  memset(out, 0, (size_t)g_payload);
  for (i = 0; i < g_payload; i++)
    out[i] = (char)('a' + ((index + i) % 26));

  fd = connect_to((uint16_t)g_port);
  if (fd == CS_BAD) {
    atomic_inc(&g_errors);
    atomic_inc(&g_connected);
    g_thread_end[index] = now_ns();
#ifdef _WIN32
    return 0;
#else
    return NULL;
#endif
  }
  if (atomic_inc(&g_connected) == g_conns) {
    g_start_ns = now_ns();
    g_go = 1;
  }

  /* Ждём общего старта: замер не должен включать установку соединений. */
  {
    int64_t deadline = now_ns() + 30000000000LL;
    while (!g_go) {
      if (now_ns() > deadline) {
        atomic_inc(&g_errors);
        break;
      }
      cpu_relax();
    }
  }

  for (i = 0; i < g_msgs; i++) {
    int64_t t0;
    int64_t t1;
    t0 = now_ns();
    if (send_all(fd, out, g_payload) != 0) {
      atomic_inc(&g_errors);
      break;
    }
    if (recv_all(fd, in, g_payload) != 0) {
      atomic_inc(&g_errors);
      break;
    }
    t1 = now_ns();
    if (memcmp(out, in, (size_t)g_payload) != 0) {
      atomic_inc(&g_errors);
      break;
    }
    row[i] = (t1 - t0) / 1000;
  }
  g_thread_end[index] = now_ns();
  cs_close(fd);
#ifdef _WIN32
  return 0;
#else
  return NULL;
#endif
}

static int cmp_i64(const void *a, const void *b) {
  int64_t x = *(const int64_t *)a;
  int64_t y = *(const int64_t *)b;
  if (x < y)
    return -1;
  if (x > y)
    return 1;
  return 0;
}

static int env_int(const char *name, int def) {
  const char *v = getenv(name);
  if (v == NULL || v[0] == '\0')
    return def;
  return atoi(v);
}

static void report_fail(void) {
  printf("conns=%d\n", g_conns);
  printf("msgs=%d\n", g_conns * g_msgs);
  printf("errors=1\nok=0\n");
}

int main(void) {
  int i;
  int total;
  int64_t start_ns;
  int64_t end_ns = 0;
  int64_t elapsed_ns;
  double qps;
  conn_arg *args;
  int64_t *lat;

  g_conns = env_int("BENCH_CONNS", 64);
  g_msgs = env_int("BENCH_MSGS", 50);
  g_payload = env_int("BENCH_PAYLOAD", 64);
  g_port = env_int("BENCH_PORT", 0);

  if (g_conns < 1 || g_conns > MAX_CONNS)
    g_conns = 1;
  if (g_msgs < 1 || g_msgs > MAX_MSGS)
    g_msgs = 1;
  if (g_payload < 1 || g_payload > MAX_PAYLOAD)
    g_payload = 1;
  if (g_port <= 0 || g_port > 65535) {
    report_fail();
    return 1;
  }

#ifdef _WIN32
  {
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
      report_fail();
      return 1;
    }
  }
#endif

  g_lat_us = (int64_t *)calloc((size_t)g_conns * (size_t)g_msgs,
                               sizeof(int64_t));
  g_thread_end = (int64_t *)calloc((size_t)g_conns, sizeof(int64_t));
  lat = (int64_t *)calloc((size_t)g_conns * (size_t)g_msgs, sizeof(int64_t));
  args = (conn_arg *)calloc((size_t)g_conns, sizeof(conn_arg));
  if (g_lat_us == NULL || g_thread_end == NULL || lat == NULL || args == NULL) {
    report_fail();
    return 1;
  }
  for (i = 0; i < g_conns; i++)
    args[i].index = i;

#ifdef _WIN32
  {
    HANDLE *threads = (HANDLE *)calloc((size_t)g_conns, sizeof(HANDLE));
    if (threads == NULL) {
      report_fail();
      return 1;
    }
    for (i = 0; i < g_conns; i++)
      threads[i] = CreateThread(NULL, 256 * 1024, conn_main, &args[i], 0, NULL);
    for (i = 0; i < g_conns; i++)
      WaitForSingleObject(threads[i], INFINITE);
    for (i = 0; i < g_conns; i++)
      CloseHandle(threads[i]);
    free(threads);
  }
#else
  {
    pthread_t *threads =
        (pthread_t *)calloc((size_t)g_conns, sizeof(pthread_t));
    pthread_attr_t attr;
    if (threads == NULL) {
      report_fail();
      return 1;
    }
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 256 * 1024);
    for (i = 0; i < g_conns; i++)
      pthread_create(&threads[i], &attr, conn_main, &args[i]);
    for (i = 0; i < g_conns; i++)
      pthread_join(threads[i], NULL);
    pthread_attr_destroy(&attr);
    free(threads);
  }
#endif

  start_ns = g_start_ns;
  total = g_conns * g_msgs;
  for (i = 0; i < g_conns; i++) {
    int j;
    if (g_thread_end[i] > end_ns)
      end_ns = g_thread_end[i];
    for (j = 0; j < g_msgs; j++)
      lat[i * g_msgs + j] = g_lat_us[i * g_msgs + j];
  }
  if (start_ns <= 0 || end_ns <= start_ns) {
    elapsed_ns = 1;
    qps = 0.0;
  } else {
    elapsed_ns = end_ns - start_ns;
    qps = (double)total * 1e9 / (double)elapsed_ns;
  }
  qsort(lat, (size_t)total, sizeof(int64_t), cmp_i64);

  printf("conns=%d\n", g_conns);
  printf("msgs=%d\n", total);
  printf("payload=%d\n", g_payload);
  printf("errors=%d\n", g_errors);
  printf("elapsed_us=%lld\n", (long long)(elapsed_ns / 1000));
  printf("qps=%.3f\n", qps);
  printf("p50_us=%lld\n", (long long)lat[total / 2]);
  printf("p99_us=%lld\n", (long long)lat[(int)((double)total * 0.99)]);
  printf("max_us=%lld\n", (long long)lat[total - 1]);
  printf("ok=%d\n", g_errors == 0 ? 1 : 0);

  free(g_lat_us);
  free(g_thread_end);
  free(lat);
  free(args);
#ifdef _WIN32
  WSACleanup();
#endif
  return g_errors == 0 ? 0 : 1;
}
