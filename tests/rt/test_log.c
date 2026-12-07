/* C-юнит логирования: уровни, приёмники, цвета, дропы, многопоточность. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_log.h"
#include "cvnrt_log_internal.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <process.h>
#include <windows.h>
#else
#include <pthread.h>
#include <unistd.h>
#endif

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static cvn_string lit(const char *s) {
  cvn_string r;
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  memset(&r.alloc, 0, sizeof r.alloc);
  return r;
}

static const cvn_string empty_str = {NULL, 0, 0, {NULL, NULL}};
static char g_spec[600];

static void make_path(char *buf, size_t cap, const char *suffix) {
#ifdef _WIN32
  unsigned pid = (unsigned)_getpid();
#else
  unsigned pid = (unsigned)getpid();
#endif
  (void)snprintf(buf, cap, "cvn_log_test_%u_%s", pid, suffix);
}

static cvn_string file_spec(char *buf, size_t cap, const char *path) {
  (void)snprintf(buf, cap, "file:%s", path);
  return lit(buf);
}

static void drop_path(const char *path) { (void)remove(path); }

/* Переключить приёмник в «никуда» и дождаться, чтобы файл закрылся:
   иначе удаление файла на Windows не сработает. */
static void target_none(void) {
  (void)cvn_log_set_target(lit("none"));
  cvn_log_flush();
}

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

/* Читает файл целиком в malloc-буфер; возвращает NULL при ошибке. */
static char *read_file(const char *path, size_t *len_out) {
  FILE *f = fopen(path, "rb");
  char *buf;
  long size;
  if (f == NULL)
    return NULL;
  if (fseek(f, 0, SEEK_END) != 0) {
    fclose(f);
    return NULL;
  }
  size = ftell(f);
  if (size < 0) {
    fclose(f);
    return NULL;
  }
  if (fseek(f, 0, SEEK_SET) != 0) {
    fclose(f);
    return NULL;
  }
  buf = (char *)malloc((size_t)size + 1);
  if (buf == NULL) {
    fclose(f);
    return NULL;
  }
  if (size > 0 && fread(buf, 1, (size_t)size, f) != (size_t)size) {
    free(buf);
    fclose(f);
    return NULL;
  }
  buf[size] = '\0';
  fclose(f);
  if (len_out != NULL)
    *len_out = (size_t)size;
  return buf;
}

static int count_lines(const char *text) {
  int n = 0;
  for (; *text != '\0'; text++)
    if (*text == '\n')
      n++;
  return n;
}

static int count_substr(const char *text, const char *needle) {
  int n = 0;
  const char *p = text;
  size_t len = strlen(needle);
  while ((p = strstr(p, needle)) != NULL) {
    n++;
    p += len;
  }
  return n;
}

static int contains(const char *hay, const char *needle) {
  return strstr(hay, needle) != NULL;
}

static void test_sleep_ms(int ms) {
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  usleep((useconds_t)ms * 1000);
#endif
}

static int wait_flag(_Atomic int *flag, int64_t ms) {
  int64_t deadline = now_ms() + ms;
  while (!atomic_load(flag) && now_ms() < deadline)
    test_sleep_ms(1);
  return atomic_load(flag) ? 1 : 0;
}

typedef struct {
  int count;
  int access; /* 1 — cvn_log_access, 0 — cvn_log_write */
  _Atomic int started;
  _Atomic int done;
} log_burst_arg;

static void burst_body(log_burst_arg *a) {
  int i;
  atomic_store(&a->started, 1);
  for (i = 0; i < a->count; i++) {
    if (a->access != 0)
      cvn_log_access(lit("GET"), lit("/x"), 200, 0);
    else
      cvn_log_write(CVN_LOG_INFO, lit("q"), lit("queued"), empty_str,
                    empty_str);
  }
  atomic_store(&a->done, 1);
}

#ifdef _WIN32
static DWORD WINAPI burst_thread(LPVOID p) {
  burst_body((log_burst_arg *)p);
  return 0;
}
static HANDLE burst_start(log_burst_arg *a) {
  return CreateThread(NULL, 0, burst_thread, a, 0, NULL);
}
static void burst_join(HANDLE h, int done) {
  if (done)
    (void)WaitForSingleObject(h, INFINITE);
  (void)CloseHandle(h);
}
#else
static void *burst_thread(void *p) {
  burst_body((log_burst_arg *)p);
  return NULL;
}
static pthread_t burst_start(log_burst_arg *a) {
  pthread_t t;
  (void)pthread_create(&t, NULL, burst_thread, a);
  return t;
}
static void burst_join(pthread_t t, int done) {
  if (done)
    (void)pthread_join(t, NULL);
  else
    (void)pthread_detach(t);
}
#endif

/* ------------------------------------------------------------------ тесты --- */

static void test_levels(const char *path) {
  char *text;
  drop_path(path);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_level(CVN_LOG_WARN);
  CHECK(cvn_log_get_level() == CVN_LOG_WARN, "levels: set/get level");
  CHECK(cvn_log_enabled(CVN_LOG_ERROR), "levels: error enabled at warn");
  CHECK(!cvn_log_enabled(CVN_LOG_INFO), "levels: info disabled at warn");
  CHECK(!cvn_log_enabled(CVN_LOG_OFF), "levels: off never enabled");
  {
    cvn_error e = cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
    CHECK(e.code == CVN_OK, "levels: set target file");
  }
  cvn_log_flush();
  cvn_log_write(CVN_LOG_INFO, empty_str, lit("hidden"), empty_str, empty_str);
  cvn_log_write(CVN_LOG_WARN, lit("net"), lit("shown"), empty_str, empty_str);
  cvn_log_write(CVN_LOG_ERROR, empty_str, lit("boom"), empty_str, empty_str);
  cvn_log_flush();
  text = read_file(path, NULL);
  CHECK(text != NULL, "levels: log file readable");
  if (text != NULL) {
    CHECK(!contains(text, "hidden"), "levels: info filtered out");
    CHECK(contains(text, "shown"), "levels: warn written");
    CHECK(contains(text, "[net]"), "levels: tag rendered");
    CHECK(contains(text, "ERROR boom"), "levels: error written");
    CHECK(!contains(text, "\x1b["), "levels: no ansi without colors");
    free(text);
  }
  target_none();
  cvn_log_set_level(CVN_LOG_TRACE);
}

static void test_colors(const char *path) {
  char *text;
  char path_on[160];
  char path_off[160];

  (void)snprintf(path_on, sizeof path_on, "%s.on", path);
  (void)snprintf(path_off, sizeof path_off, "%s.off", path);
  drop_path(path_on);
  drop_path(path_off);

  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_timestamps(false);
  cvn_log_set_colors(true);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path_on));
  cvn_log_flush();
  cvn_log_write(CVN_LOG_INFO, lit("c"), lit("colored"), empty_str, empty_str);
  cvn_log_flush();
  text = read_file(path_on, NULL);
  CHECK(text != NULL, "colors: file readable");
  if (text != NULL) {
    CHECK(contains(text, "\x1b["), "colors: ansi present when forced");
    CHECK(contains(text, "32m"), "colors: info uses green");
    free(text);
  }
  target_none();
  drop_path(path_on);

  cvn_log_set_colors(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path_off));
  cvn_log_flush();
  cvn_log_write(CVN_LOG_INFO, empty_str, lit("plain"), empty_str, empty_str);
  cvn_log_flush();
  text = read_file(path_off, NULL);
  CHECK(text != NULL, "colors: plain file readable");
  if (text != NULL) {
    CHECK(!contains(text, "\x1b["), "colors: ansi absent when disabled");
    free(text);
  }
  target_none();
  drop_path(path_off);
  cvn_log_set_colors(true);
}

static void test_timestamp(const char *path) {
  char *text;
  drop_path(path);
  cvn_log_set_colors(false);
  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  cvn_log_set_timestamps(true);
  cvn_log_write(CVN_LOG_DEBUG, empty_str, lit("ts-on"), empty_str, empty_str);
  cvn_log_set_timestamps(false);
  cvn_log_write(CVN_LOG_DEBUG, empty_str, lit("ts-off"), empty_str, empty_str);
  cvn_log_flush();
  text = read_file(path, NULL);
  CHECK(text != NULL, "timestamp: file readable");
  if (text != NULL) {
    /* У записи с отметкой времени есть ISO-префикс и 'Z'. */
    CHECK(contains(text, "T") && contains(text, "Z "), "timestamp: iso prefix");
    CHECK(contains(text, "DEBUG ts-off"), "timestamp: entry without prefix");
    free(text);
  }
  target_none();
  drop_path(path);
  cvn_log_set_timestamps(true);
}

static void test_policy_defaults(void) {
  CHECK(cvn_log_get_access_policy() == CVN_LOG_POLICY_BLOCK,
        "policy: access-log default block");
  CHECK(cvn_log_get_policy() == CVN_LOG_POLICY_DROP,
        "policy: regular logs default drop");
}

static void test_policy_parse(void) {
  CHECK(cvn_log_parse_policy("block") == CVN_LOG_POLICY_BLOCK,
        "policy: parse block");
  CHECK(cvn_log_parse_policy("drop") == CVN_LOG_POLICY_DROP,
        "policy: parse drop");
  CHECK(cvn_log_parse_policy("1") == CVN_LOG_POLICY_BLOCK,
        "policy: parse 1");
  CHECK(cvn_log_parse_policy("0") == CVN_LOG_POLICY_DROP, "policy: parse 0");
  CHECK(cvn_log_parse_policy("junk") == -1, "policy: parse junk");
  CHECK(cvn_log_parse_policy("") == -1, "policy: parse empty");
  CHECK(cvn_log_parse_policy(NULL) == -1, "policy: parse NULL");
}

static void test_policy_api(void) {
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_DROP).code == CVN_OK,
        "policy: set access drop");
  CHECK(cvn_log_get_access_policy() == CVN_LOG_POLICY_DROP,
        "policy: access drop applied");
  CHECK(cvn_log_set_access_policy(-1).code == CVN_ERR_INVALID,
        "policy: invalid access rejected");
  CHECK(cvn_log_get_access_policy() == CVN_LOG_POLICY_DROP,
        "policy: invalid keeps access policy");
  CHECK(cvn_log_set_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "policy: set regular block");
  CHECK(cvn_log_get_policy() == CVN_LOG_POLICY_BLOCK,
        "policy: regular block applied");
  CHECK(cvn_log_set_policy(99).code == CVN_ERR_INVALID,
        "policy: invalid regular rejected");
  CHECK(cvn_log_get_policy() == CVN_LOG_POLICY_BLOCK,
        "policy: invalid keeps regular policy");
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "policy: restore access block");
  CHECK(cvn_log_set_policy(CVN_LOG_POLICY_DROP).code == CVN_OK,
        "policy: restore regular drop");
}

static void test_access_block_paused(const char *path) {
  int64_t cap;
  int64_t before;
  int64_t dropped;
  char *text;
  log_burst_arg a;
  int finished;

  drop_path(path);
  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "access block: set policy");

  cap = cvn_log_test_capacity();
  CHECK(cap >= 1, "access block: capacity known");
  cvn_log_test_pause(true); /* writer стоит, кольцо пусто */
  before = cvn_log_dropped();
  memset(&a, 0, sizeof a);
  atomic_init(&a.started, 0);
  atomic_init(&a.done, 0);
  a.count = (int)cap + 5;
  a.access = 1;
  {
#ifdef _WIN32
    HANDLE th = burst_start(&a);
#else
    pthread_t th = burst_start(&a);
#endif
    CHECK(wait_flag(&a.started, 2000), "access block: producer started");
    test_sleep_ms(100);
    CHECK(!atomic_load(&a.done), "access block: producer waits for a slot");
    CHECK(cvn_log_dropped() == before, "access block: no drops while waiting");
    cvn_log_test_pause(false);
    finished = wait_flag(&a.done, 5000);
    CHECK(finished, "access block: producer finished after unpause");
    burst_join(th, finished);
  }
  cvn_log_flush();
  dropped = cvn_log_dropped() - before;
  CHECK(dropped == 0, "access block: nothing dropped");
  text = read_file(path, NULL);
  CHECK(text != NULL, "access block: file readable");
  if (text != NULL) {
    CHECK(count_substr(text, "GET /x 200 0ms") == (int)cap + 5,
          "access block: all lines written");
    CHECK(!contains(text, "dropped "), "access block: no drop notice");
    free(text);
  }
  target_none();
  drop_path(path);
}

static void test_access_drop_paused(const char *path) {
  int64_t cap;
  int64_t before;
  int64_t dropped;
  char *text;
  log_burst_arg a;
  int finished;

  drop_path(path);
  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_DROP).code == CVN_OK,
        "access drop: set policy");

  cap = cvn_log_test_capacity();
  cvn_log_test_pause(true);
  before = cvn_log_dropped();
  memset(&a, 0, sizeof a);
  atomic_init(&a.started, 0);
  atomic_init(&a.done, 0);
  a.count = (int)cap + 5;
  a.access = 1;
  {
#ifdef _WIN32
    HANDLE th = burst_start(&a);
#else
    pthread_t th = burst_start(&a);
#endif
    finished = wait_flag(&a.done, 5000);
    CHECK(finished, "access drop: producer does not block");
    burst_join(th, finished);
  }
  dropped = cvn_log_dropped() - before;
  CHECK(dropped == 5, "access drop: exactly 5 records dropped");
  cvn_log_test_pause(false);
  cvn_log_flush();
  text = read_file(path, NULL);
  CHECK(text != NULL, "access drop: file readable");
  if (text != NULL) {
    CHECK(count_substr(text, "GET /x 200 0ms") == (int)cap,
          "access drop: ring capacity written");
    CHECK(contains(text, "dropped 5 message(s)"),
          "access drop: drop notice present");
    free(text);
  }
  target_none();
  drop_path(path);
}

static void test_access_threads_block(const char *path) {
  enum { NTHREADS = 4, PER_THREAD = 500 };
  char *text;
  log_burst_arg args[NTHREADS];
  int64_t before;
  int64_t dropped;
  int i;

  drop_path(path);
  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "access threads: set block");
  before = cvn_log_dropped();
  for (i = 0; i < NTHREADS; i++) {
    memset(&args[i], 0, sizeof args[i]);
    atomic_init(&args[i].started, 0);
    atomic_init(&args[i].done, 0);
    args[i].count = PER_THREAD;
    args[i].access = 1;
  }
  {
#ifdef _WIN32
    HANDLE th[NTHREADS];
    for (i = 0; i < NTHREADS; i++)
      th[i] = burst_start(&args[i]);
    for (i = 0; i < NTHREADS; i++) {
      int done = wait_flag(&args[i].done, 10000);
      CHECK(done, "access threads: producer finished");
      burst_join(th[i], done);
    }
#else
    pthread_t th[NTHREADS];
    for (i = 0; i < NTHREADS; i++)
      th[i] = burst_start(&args[i]);
    for (i = 0; i < NTHREADS; i++) {
      int done = wait_flag(&args[i].done, 10000);
      CHECK(done, "access threads: producer finished");
      burst_join(th[i], done);
    }
#endif
  }
  cvn_log_flush();
  dropped = cvn_log_dropped() - before;
  CHECK(dropped == 0, "access threads: nothing dropped");
  text = read_file(path, NULL);
  CHECK(text != NULL, "access threads: file readable");
  if (text != NULL) {
    CHECK(count_substr(text, "GET /x 200 0ms") ==
              NTHREADS * PER_THREAD,
          "access threads: all lines written");
    CHECK(!contains(text, "dropped "), "access threads: no drop notice");
    free(text);
  }
  target_none();
  drop_path(path);
}

static void test_general_block(const char *path) {
  int64_t cap;
  int64_t before;
  char *text;
  log_burst_arg a;
  int finished;

  drop_path(path);
  cvn_log_set_level(CVN_LOG_INFO);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  CHECK(cvn_log_set_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "general block: set policy");

  cap = cvn_log_test_capacity();
  cvn_log_test_pause(true);
  before = cvn_log_dropped();
  memset(&a, 0, sizeof a);
  atomic_init(&a.started, 0);
  atomic_init(&a.done, 0);
  a.count = (int)cap + 5;
  a.access = 0;
  {
#ifdef _WIN32
    HANDLE th = burst_start(&a);
#else
    pthread_t th = burst_start(&a);
#endif
    CHECK(wait_flag(&a.started, 2000), "general block: producer started");
    test_sleep_ms(100);
    CHECK(!atomic_load(&a.done), "general block: producer waits for a slot");
    cvn_log_test_pause(false);
    finished = wait_flag(&a.done, 5000);
    CHECK(finished, "general block: producer finished after unpause");
    burst_join(th, finished);
  }
  cvn_log_flush();
  CHECK(cvn_log_dropped() == before, "general block: nothing dropped");
  text = read_file(path, NULL);
  CHECK(text != NULL, "general block: file readable");
  if (text != NULL) {
    CHECK(count_substr(text, "INFO  [q] queued") == (int)cap + 5,
          "general block: all lines written");
    free(text);
  }
  CHECK(cvn_log_set_policy(CVN_LOG_POLICY_DROP).code == CVN_OK,
        "general block: restore drop");
  target_none();
  drop_path(path);
}

static void test_drops(const char *path) {
  int64_t cap;
  int64_t i;
  int64_t before;
  int64_t elapsed;
  int64_t dropped;
  char *text;

  drop_path(path);
  cvn_log_set_policy(CVN_LOG_POLICY_DROP);
  cvn_log_set_level(CVN_LOG_TRACE);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();

  cap = cvn_log_test_capacity();
  CHECK(cap >= 1, "drops: capacity known");
  cvn_log_test_pause(true); /* очередь пуста, поток-logger стоит */
  before = cvn_log_dropped();
  {
    int64_t t0 = now_ms();
    for (i = 0; i < cap + 5; i++)
      cvn_log_write(CVN_LOG_INFO, empty_str, lit("queued"), empty_str,
                    empty_str);
    elapsed = now_ms() - t0;
  }
  dropped = cvn_log_dropped() - before;
  CHECK(dropped == 5, "drops: exactly 5 records dropped");
  CHECK(elapsed < 2000, "drops: write path does not block");
  cvn_log_test_pause(false);
  cvn_log_flush();
  text = read_file(path, NULL);
  CHECK(text != NULL, "drops: file readable");
  if (text != NULL) {
    /* Ёмкость кольца записана целиком плюс одна служебная строка о потерях. */
    CHECK(count_substr(text, "INFO  queued") == (int)cap,
          "drops: ring capacity written");
    CHECK(count_lines(text) == (int)cap + 1, "drops: only one notice line");
    CHECK(contains(text, "dropped 5 message(s)"),
          "drops: notice about lost messages");
    free(text);
  }
  target_none();
  drop_path(path);
}

typedef struct {
  int count;
} thread_arg;

#ifdef _WIN32
static DWORD WINAPI log_thread(LPVOID p) {
  int i;
  thread_arg *a = (thread_arg *)p;
  for (i = 0; i < a->count; i++)
    cvn_log_write(CVN_LOG_INFO, lit("t"), lit("line"), empty_str, empty_str);
  return 0;
}
#else
static void *log_thread(void *p) {
  int i;
  thread_arg *a = (thread_arg *)p;
  for (i = 0; i < a->count; i++)
    cvn_log_write(CVN_LOG_INFO, lit("t"), lit("line"), empty_str, empty_str);
  return NULL;
}
#endif

/* Неблокирующий логгер вправе терять записи под нагрузкой: проверяем, что
   ни одна строка не разорвана и что записано ровно столько, сколько не
   потеряно. */
static void test_threads(const char *path) {
  enum { NTHREADS = 4, PER_THREAD = 1000 };
  char *text;
  thread_arg args[NTHREADS];
  int64_t before;
  int64_t dropped;
  int expected;
  int i;

  drop_path(path);
  cvn_log_set_policy(CVN_LOG_POLICY_DROP);
  cvn_log_set_level(CVN_LOG_INFO);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  before = cvn_log_dropped();
  for (i = 0; i < NTHREADS; i++)
    args[i].count = PER_THREAD;
#ifdef _WIN32
  {
    HANDLE th[NTHREADS];
    for (i = 0; i < NTHREADS; i++)
      th[i] = CreateThread(NULL, 0, log_thread, &args[i], 0, NULL);
    for (i = 0; i < NTHREADS; i++) {
      (void)WaitForSingleObject(th[i], INFINITE);
      (void)CloseHandle(th[i]);
    }
  }
#else
  {
    pthread_t th[NTHREADS];
    for (i = 0; i < NTHREADS; i++)
      (void)pthread_create(&th[i], NULL, log_thread, &args[i]);
    for (i = 0; i < NTHREADS; i++)
      (void)pthread_join(th[i], NULL);
  }
#endif
  cvn_log_flush();
  dropped = cvn_log_dropped() - before;
  expected = NTHREADS * PER_THREAD - (int)dropped;
  text = read_file(path, NULL);
  CHECK(text != NULL, "threads: file readable");
  if (text != NULL) {
    /* Служебные строки о потерях добавляются к записям, поэтому считаем
       именно строки лога: их должно быть ровно «отправлено минус потеряно». */
    CHECK(count_substr(text, "INFO  [t] line") == expected,
          "threads: written + dropped == sent");
    CHECK(count_lines(text) >= expected, "threads: file has log lines");
    free(text);
  }
  target_none();
  drop_path(path);
}

static void test_shutdown_wakes_blocked(const char *path) {
  int64_t cap;
  log_burst_arg a;
  int finished;

  drop_path(path);
  cvn_log_set_colors(false);
  cvn_log_set_timestamps(false);
  cvn_log_set_target(file_spec(g_spec, sizeof g_spec, path));
  cvn_log_flush();
  CHECK(cvn_log_set_access_policy(CVN_LOG_POLICY_BLOCK).code == CVN_OK,
        "shutdown: set access block");

  cap = cvn_log_test_capacity();
  cvn_log_test_pause(true); /* writer стоит; кольцо заполнится и упрётся */
  memset(&a, 0, sizeof a);
  atomic_init(&a.started, 0);
  atomic_init(&a.done, 0);
  a.count = (int)cap * 2;
  a.access = 1;
  {
#ifdef _WIN32
    HANDLE th = burst_start(&a);
#else
    pthread_t th = burst_start(&a);
#endif
    CHECK(wait_flag(&a.started, 2000), "shutdown: producer started");
    test_sleep_ms(100);
    CHECK(!atomic_load(&a.done), "shutdown: producer is blocked");
    cvn_log_shutdown();
    finished = wait_flag(&a.done, 5000);
    CHECK(finished, "shutdown: blocked producer woken");
    burst_join(th, finished);
  }
  cvn_log_shutdown(); /* идемпотентно */
  cvn_log_access(lit("GET"), lit("/after-shutdown"), 200, 0);
  cvn_log_write(CVN_LOG_ERROR, empty_str, lit("after-shutdown"), empty_str,
                empty_str);
  cvn_log_flush();
  CHECK(cvn_log_get_level() >= CVN_LOG_TRACE,
        "shutdown: state still readable");
  drop_path(path);
}

int main(void) {
  char path[128];
  cvn_rt_init();
  make_path(path, sizeof path, "main.log");
  test_policy_defaults();
  test_policy_parse();
  test_policy_api();
  test_levels(path);
  test_colors(path);
  test_timestamp(path);
  test_drops(path);
  test_threads(path);
  test_access_block_paused(path);
  test_access_drop_paused(path);
  test_access_threads_block(path);
  test_general_block(path);
  test_shutdown_wakes_blocked(path);
  drop_path(path);
  if (failures != 0) {
    fprintf(stderr, "c-log-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-log-ok\n");
  return 0;
}
