/* C-юнит логирования: уровни, приёмники, цвета, дропы, многопоточность. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_log.h"
#include "cvnrt_log_internal.h"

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

static void test_drops(const char *path) {
  int64_t cap;
  int64_t i;
  int64_t before;
  int64_t elapsed;
  int64_t dropped;
  char *text;

  drop_path(path);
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

static void test_shutdown(void) {
  cvn_log_shutdown();
  cvn_log_shutdown(); /* идемпотентно */
  cvn_log_write(CVN_LOG_ERROR, empty_str, lit("after-shutdown"), empty_str,
                empty_str);
  cvn_log_flush();
  CHECK(cvn_log_get_level() >= CVN_LOG_TRACE, "shutdown: state still readable");
}

int main(void) {
  char path[128];
  cvn_rt_init();
  make_path(path, sizeof path, "main.log");
  test_levels(path);
  test_colors(path);
  test_timestamp(path);
  test_drops(path);
  test_threads(path);
  test_shutdown();
  drop_path(path);
  if (failures != 0) {
    fprintf(stderr, "c-log-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-log-ok\n");
  return 0;
}
