/* Логирование: кольцо записей + поток-logger.
 *
 * Горячий путь (cvn_log_write) не делает ввода-вывода и не аллоцирует:
 * проверка уровня, копирование в статическое кольцо под мьютексом, сигнал
 * потоку. Всё форматирование и запись в приёмник — в потоке-logger.
 * При переполнении запись отбрасывается (cvn_log_dropped), вызывающий не
 * блокируется.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_log.h"
#include "cvnrt_log_internal.h"
#include "cvnrt_report.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <share.h>
#else
#include <pthread.h>
#include <unistd.h>
#endif

#define CVN_LOG_TAG_MAX 32
#define CVN_LOG_BODY_MAX 384
#define CVN_LOG_DEFAULT_CAP 128
#define CVN_LOG_MAX_CAP 65536
#define CVN_LOG_LINE_MAX 512
#define CVN_LOG_PATH_MAX 512

enum {
  CVN_LOG_TO_NONE = 0,
  CVN_LOG_TO_STDERR = 1,
  CVN_LOG_TO_STDOUT = 2,
  CVN_LOG_TO_FILE = 3
};

typedef struct {
  int32_t level;
  int32_t access;
  int64_t ts_ms; /* 0 — без отметки времени */
  char tag[CVN_LOG_TAG_MAX];
  char body[CVN_LOG_BODY_MAX];
} cvn_log_entry;

typedef struct {
  int32_t level;
  int target;
  FILE *out;      /* принадлежит только потоку-logger и init */
  int colors;     /* эффективно для текущего приёмника */
  int colors_force; /* -1 авто, 0 выкл, 1 вкл */
  int timestamps;
  int32_t policy;          /* обычные записи: DROP/BLOCK */
  int32_t access_policy;   /* access-log: BLOCK/DROP */
  int64_t dropped;
  int64_t reported;
  size_t cap;
  size_t head;
  size_t tail;
  size_t count;
  cvn_log_entry *ring;
  int pending_set;
  int pending_target;
  char pending_path[CVN_LOG_PATH_MAX];
  int writer_idle; /* поток-logger стоит в ожидании (используется тестами) */
  int writing;     /* запись уже извлечена и пишется вне блокировки */
  int stopped;
  int paused;
  int started;
  int thread_started;
#ifdef _WIN32
  HANDLE thread;
  UINT old_cp;
  int cp_saved;
#else
  pthread_t thread;
#endif
} cvn_log_state;

static cvn_log_state g_log;

/* ------------------------------------------------------- платформенный lock --- */

#ifdef _WIN32

static CRITICAL_SECTION g_log_lock;
static CONDITION_VARIABLE g_log_cond;
static INIT_ONCE g_log_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK log_once_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  InitializeCriticalSection(&g_log_lock);
  InitializeConditionVariable(&g_log_cond);
  return TRUE;
}

static void lock_init(void) {
  (void)InitOnceExecuteOnce(&g_log_once, log_once_cb, NULL, NULL);
}
static void lock_enter(void) { EnterCriticalSection(&g_log_lock); }
static void lock_leave(void) { LeaveCriticalSection(&g_log_lock); }
static void cond_wait(void) {
  (void)SleepConditionVariableCS(&g_log_cond, &g_log_lock, INFINITE);
}
static void cond_broadcast(void) { WakeAllConditionVariable(&g_log_cond); }

#else

static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_log_cond = PTHREAD_COND_INITIALIZER;

static void lock_init(void) {}
static void lock_enter(void) { pthread_mutex_lock(&g_log_lock); }
static void lock_leave(void) { pthread_mutex_unlock(&g_log_lock); }
static void cond_wait(void) { pthread_cond_wait(&g_log_cond, &g_log_lock); }
static void cond_broadcast(void) { pthread_cond_broadcast(&g_log_cond); }

#endif

/* ---------------------------------------------------------------- утилиты --- */

static int stream_is_tty(FILE *f) {
  if (f == NULL)
    return 0;
#ifdef _WIN32
  {
    int fd = _fileno(f);
    return (fd >= 0 && _isatty(fd)) ? 1 : 0;
  }
#else
  {
    int fd = fileno(f);
    return (fd >= 0 && isatty(fd)) ? 1 : 0;
  }
#endif
}

static int env_flag_set(const char *name) {
  const char *v = getenv(name);
  if (v == NULL || v[0] == '\0')
    return 0;
  return (strcmp(v, "0") == 0 || strcmp(v, "false") == 0) ? 0 : 1;
}

static void win_prepare_console(void) {
#ifdef _WIN32
  HANDLE h;
  DWORD mode = 0;
  if (!g_log.cp_saved) {
    g_log.old_cp = GetConsoleOutputCP();
    g_log.cp_saved = 1;
    if (g_log.old_cp != 0)
      (void)SetConsoleOutputCP(65001);
  }
  h = GetStdHandle(STD_OUTPUT_HANDLE);
  if (h != INVALID_HANDLE_VALUE && GetConsoleMode(h, &mode))
    (void)SetConsoleMode(h, mode | ENABLE_PROCESSED_OUTPUT |
                                ENABLE_VIRTUAL_TERMINAL_PROCESSING);
  h = GetStdHandle(STD_ERROR_HANDLE);
  if (h != INVALID_HANDLE_VALUE && GetConsoleMode(h, &mode))
    (void)SetConsoleMode(h, mode | ENABLE_PROCESSED_OUTPUT |
                                ENABLE_VIRTUAL_TERMINAL_PROCESSING);
#endif
}

static int detect_colors(FILE *f) {
  if (g_log.colors_force >= 0)
    return g_log.colors_force;
  if (env_flag_set("CVN_COLOR") || env_flag_set("CLICOLOR_FORCE"))
    return 1;
  {
    const char *no_color = getenv("NO_COLOR");
    const char *term = getenv("TERM");
    if (no_color != NULL && no_color[0] != '\0')
      return 0;
    if (term != NULL && strcmp(term, "dumb") == 0)
      return 0;
  }
  if (!stream_is_tty(f))
    return 0;
  win_prepare_console();
  return 1;
}

static int64_t now_epoch_ms(void) {
#ifdef _WIN32
  FILETIME ft;
  ULARGE_INTEGER u;
  GetSystemTimeAsFileTime(&ft);
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  /* 100-нс тики с 1601-01-01 → мс с 1970-01-01 */
  return (int64_t)((u.QuadPart - 116444736000000000ULL) / 10000ULL);
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) != 0)
    return 0;
  return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
#endif
}

/* Копирует текст, заменяя управляющие символы пробелами; при нехватке места
   ставит "..." и возвращает 1. */
static int append_text(char *dst, size_t cap, size_t *off, cvn_string s) {
  size_t i;
  int truncated = 0;
  for (i = 0; s.ptr != NULL && i < (size_t)s.len; i++) {
    unsigned char ch = (unsigned char)s.ptr[i];
    if (ch < 0x20 || ch == 0x7f)
      ch = ' ';
    if (*off + 1 >= cap) {
      truncated = 1;
      break;
    }
    dst[(*off)++] = (char)ch;
  }
  dst[*off] = '\0';
  if (truncated && cap >= 4) {
    dst[cap - 4] = '.';
    dst[cap - 3] = '.';
    dst[cap - 2] = '.';
    dst[cap - 1] = '\0';
    *off = cap - 1;
  }
  return truncated;
}

/* -------------------------------------------------------------- приёмник --- */

/* Открывает файл-приёмник. На Windows — с разделяемым чтением
   (_SH_DENYWR), иначе файл нельзя прочитать, пока логгер его держит. */
static FILE *open_log_file(const char *path) {
  if (path == NULL || path[0] == '\0')
    return NULL;
#ifdef _WIN32
  return _fsopen(path, "ab", _SH_DENYWR);
#else
  return fopen(path, "ab");
#endif
}

static FILE *open_target(int target, const char *path) {
  if (target == CVN_LOG_TO_STDOUT)
    return stdout;
  if (target == CVN_LOG_TO_STDERR)
    return stderr;
  if (target == CVN_LOG_TO_FILE)
    return open_log_file(path);
  return NULL;
}

/* Вызывается только из потока-logger (и из init до его старта). */
static void apply_target(int target, const char *path) {
  FILE *out;
  if (g_log.out != NULL && g_log.target == CVN_LOG_TO_FILE)
    (void)fclose(g_log.out);
  g_log.out = NULL;
  g_log.target = target;
  g_log.pending_set = 0;
  g_log.pending_path[0] = '\0';
  if (target == CVN_LOG_TO_NONE)
    return;
  out = open_target(target, path);
  if (out == NULL) {
    if (target == CVN_LOG_TO_FILE) {
      /* Файл не открылся уже после валидации в set_target: не молчим. */
      fprintf(stderr, "[log] cannot open log file: %s\n", path);
      fflush(stderr);
      g_log.target = CVN_LOG_TO_NONE;
    }
    return;
  }
  g_log.out = out;
  g_log.colors = detect_colors(out);
}

/* -------------------------------------------------------------- форматирование --- */

static size_t append_str(char *dst, size_t cap, size_t off, const char *s) {
  while (s != NULL && *s != '\0' && off + 1 < cap)
    dst[off++] = *s++;
  dst[off] = '\0';
  return off;
}

static const char *level_label(int32_t level) {
  switch (level) {
    case CVN_LOG_TRACE:
      return "TRACE";
    case CVN_LOG_DEBUG:
      return "DEBUG";
    case CVN_LOG_WARN:
      return "WARN ";
    case CVN_LOG_ERROR:
      return "ERROR";
    default:
      return "INFO ";
  }
}

static const char *level_color(int32_t level) {
  switch (level) {
    case CVN_LOG_TRACE:
      return "90";
    case CVN_LOG_DEBUG:
      return "36";
    case CVN_LOG_WARN:
      return "33";
    case CVN_LOG_ERROR:
      return "91";
    default:
      return "32";
  }
}

static void format_entry(char *line, size_t cap, const cvn_log_entry *e,
                         int colors) {
  size_t off = 0;
  char tmp[64];
  line[0] = '\0';
  if (e->access) {
    (void)append_str(line, cap, 0, e->body);
    return;
  }
  if (e->ts_ms > 0) {
    time_t sec = (time_t)(e->ts_ms / 1000);
    int ms = (int)(e->ts_ms % 1000);
    struct tm tmv;
    struct tm *pt = gmtime(&sec);
    if (pt != NULL)
      tmv = *pt;
    else
      memset(&tmv, 0, sizeof tmv);
    (void)snprintf(tmp, sizeof tmp, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                   tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday, tmv.tm_hour,
                   tmv.tm_min, tmv.tm_sec, ms);
    if (colors)
      off = append_str(line, cap, off, "\x1b[90m");
    off = append_str(line, cap, off, tmp);
    if (colors)
      off = append_str(line, cap, off, "\x1b[0m");
    off = append_str(line, cap, off, " ");
  }
  if (colors) {
    off = append_str(line, cap, off, "\x1b[");
    off = append_str(line, cap, off, level_color(e->level));
    off = append_str(line, cap, off, "m");
  }
  off = append_str(line, cap, off, level_label(e->level));
  if (colors)
    off = append_str(line, cap, off, "\x1b[0m");
  off = append_str(line, cap, off, " ");
  if (e->tag[0] != '\0') {
    if (colors)
      off = append_str(line, cap, off, "\x1b[36m");
    off = append_str(line, cap, off, "[");
    off = append_str(line, cap, off, e->tag);
    off = append_str(line, cap, off, "]");
    if (colors)
      off = append_str(line, cap, off, "\x1b[0m");
    off = append_str(line, cap, off, " ");
  }
  (void)append_str(line, cap, off, e->body);
}

static void write_line(const cvn_log_entry *e) {
  char line[CVN_LOG_LINE_MAX];
  FILE *out = g_log.out;
  if (out == NULL)
    return;
  format_entry(line, sizeof line, e, g_log.colors);
  cvn_report_log_line(line, (int64_t)strlen(line));
  (void)fwrite(line, 1, strlen(line), out);
  (void)fputc('\n', out);
  (void)fflush(out);
}

static void write_dropped_notice(int64_t n, int64_t ts) {
  cvn_log_entry notice;
  memset(&notice, 0, sizeof notice);
  notice.level = CVN_LOG_WARN;
  notice.ts_ms = ts;
  (void)snprintf(notice.tag, sizeof notice.tag, "log");
  (void)snprintf(notice.body, sizeof notice.body, "dropped %lld message(s)",
                 (long long)n);
  write_line(&notice);
}

/* ------------------------------------------------------------ поток-logger --- */

static void writer_loop(void) {
  for (;;) {
    cvn_log_entry e;
    int64_t new_drops;
    int64_t notice_ts;
    lock_enter();
    while (!g_log.stopped &&
           (g_log.paused ||
            (g_log.count == 0 && !g_log.pending_set))) {
      g_log.writer_idle = 1;
      cond_broadcast(); /* разбудить cvn_log_test_pause, ждущий простоя */
      cond_wait();
    }
    g_log.writer_idle = 0;
    if (g_log.stopped && g_log.count == 0) {
      lock_leave();
      break;
    }
    if (g_log.pending_set) {
      int target = g_log.pending_target;
      char path[CVN_LOG_PATH_MAX];
      memcpy(path, g_log.pending_path, sizeof path);
      g_log.pending_set = 0;
      lock_leave();
      apply_target(target, path);
      lock_enter();
      /* Смена приёмника — тоже повод разбудить cvn_log_flush: его условие
         включает !pending_set. */
      cond_broadcast();
    }
    if (g_log.count == 0) {
      lock_leave();
      continue;
    }
    e = g_log.ring[g_log.head];
    g_log.head = (g_log.head + 1) % g_log.cap;
    g_log.count--;
    cond_broadcast(); /* разбудить продюсеров, ждущих слот (BLOCK) */
    new_drops = g_log.dropped - g_log.reported;
    g_log.reported = g_log.dropped;
    notice_ts = g_log.timestamps ? now_epoch_ms() : 0;
    g_log.writing = 1;
    lock_leave();
    if (new_drops > 0)
      write_dropped_notice(new_drops, notice_ts);
    write_line(&e);
    lock_enter();
    g_log.writing = 0;
    cond_broadcast(); /* cvn_log_flush ждёт и завершения записи */
    lock_leave();
  }
}

#ifdef _WIN32
static DWORD WINAPI writer_proc(LPVOID param) {
  (void)param;
  writer_loop();
  return 0;
}
#else
static void *writer_proc(void *param) {
  (void)param;
  writer_loop();
  return NULL;
}
#endif

/* ------------------------------------------------------------- инициализация --- */

static void log_atexit(void) { cvn_log_shutdown(); }

static int32_t env_level(void) {
  const char *v = getenv("CVN_LOG_LEVEL");
  int32_t lvl = CVN_LOG_INFO;
  if (v == NULL || v[0] == '\0')
    return lvl;
  if (strcmp(v, "trace") == 0)
    return CVN_LOG_TRACE;
  if (strcmp(v, "debug") == 0)
    return CVN_LOG_DEBUG;
  if (strcmp(v, "info") == 0)
    return CVN_LOG_INFO;
  if (strcmp(v, "warn") == 0)
    return CVN_LOG_WARN;
  if (strcmp(v, "error") == 0)
    return CVN_LOG_ERROR;
  if (strcmp(v, "off") == 0)
    return CVN_LOG_OFF;
  if (v[0] >= '0' && v[0] <= '5' && v[1] == '\0')
    return (int32_t)(v[0] - '0');
  return lvl;
}

static size_t env_capacity(void) {
  const char *v = getenv("CVN_LOG_QUEUE");
  long n;
  if (v == NULL || v[0] == '\0')
    return CVN_LOG_DEFAULT_CAP;
  n = strtol(v, NULL, 10);
  if (n < 1)
    return CVN_LOG_DEFAULT_CAP;
  if (n > CVN_LOG_MAX_CAP)
    return CVN_LOG_MAX_CAP;
  return (size_t)n;
}

int32_t cvn_log_parse_policy(const char *s) {
  if (s == NULL)
    return -1;
  if (strcmp(s, "block") == 0 || strcmp(s, "1") == 0)
    return CVN_LOG_POLICY_BLOCK;
  if (strcmp(s, "drop") == 0 || strcmp(s, "0") == 0)
    return CVN_LOG_POLICY_DROP;
  return -1;
}

static int32_t env_policy(const char *name, int32_t fallback) {
  const char *v = getenv(name);
  int32_t p;
  if (v == NULL || v[0] == '\0')
    return fallback;
  p = cvn_log_parse_policy(v);
  return p < 0 ? fallback : p;
}

static int env_colors(void) {
  const char *v = getenv("CVN_LOG_COLORS");
  if (v == NULL || v[0] == '\0')
    return -1;
  if (strcmp(v, "0") == 0 || strcmp(v, "false") == 0)
    return 0;
  if (strcmp(v, "1") == 0 || strcmp(v, "true") == 0)
    return 1;
  return -1;
}

static int env_timestamps(void) {
  const char *v = getenv("CVN_LOG_TIME");
  if (v == NULL || v[0] == '\0')
    return 1;
  return (strcmp(v, "0") == 0 || strcmp(v, "false") == 0) ? 0 : 1;
}

/* Разбор "stderr" | "stdout" | "file:<путь>" | "none". */
static int parse_target(cvn_string spec, int *target, char *path, size_t cap) {
  char buf[CVN_LOG_PATH_MAX];
  if (spec.ptr == NULL || spec.len <= 0 || spec.len >= (int64_t)sizeof buf)
    return -1;
  memcpy(buf, spec.ptr, (size_t)spec.len);
  buf[spec.len] = '\0';
  path[0] = '\0';
  if (strcmp(buf, "stderr") == 0) {
    *target = CVN_LOG_TO_STDERR;
    return 0;
  }
  if (strcmp(buf, "stdout") == 0) {
    *target = CVN_LOG_TO_STDOUT;
    return 0;
  }
  if (strcmp(buf, "none") == 0) {
    *target = CVN_LOG_TO_NONE;
    return 0;
  }
  if (strncmp(buf, "file:", 5) == 0) {
    if (strlen(buf + 5) >= cap)
      return -1;
    strcpy(path, buf + 5);
    if (path[0] == '\0')
      return -1;
    *target = CVN_LOG_TO_FILE;
    return 0;
  }
  return -1;
}

static void log_init_locked(void) {
  size_t cap;
  const char *env_target;
  g_log.started = 1;
  g_log.level = env_level();
  g_log.timestamps = env_timestamps();
  g_log.colors_force = env_colors();
  g_log.policy = env_policy("CVN_LOG_POLICY", CVN_LOG_POLICY_DROP);
  g_log.access_policy =
      env_policy("CVN_LOG_ACCESS_POLICY", CVN_LOG_POLICY_BLOCK);
  cap = env_capacity();
  g_log.ring = (cvn_log_entry *)calloc(cap, sizeof(cvn_log_entry));
  if (g_log.ring == NULL) {
    g_log.cap = 0;
    return;
  }
  g_log.cap = cap;
  g_log.head = 0;
  g_log.tail = 0;
  g_log.count = 0;
  /* Приёмник по умолчанию — stderr (stdout остаётся чистым для данных). */
  g_log.target = CVN_LOG_TO_STDERR;
  g_log.out = stderr;
  g_log.colors = detect_colors(stderr);
  env_target = getenv("CVN_LOG_TARGET");
  if (env_target != NULL && env_target[0] != '\0') {
    cvn_string spec;
    int target = CVN_LOG_TO_STDERR;
    char path[CVN_LOG_PATH_MAX];
    spec.ptr = (char *)env_target;
    spec.len = (int64_t)strlen(env_target);
    if (parse_target(spec, &target, path, sizeof path) == 0)
      apply_target(target, path);
  }
#ifdef _WIN32
  g_log.thread = CreateThread(NULL, 0, writer_proc, NULL, 0, NULL);
  g_log.thread_started = (g_log.thread != NULL) ? 1 : 0;
#else
  g_log.thread_started = (pthread_create(&g_log.thread, NULL, writer_proc,
                                         NULL) == 0)
                             ? 1
                             : 0;
#endif
  atexit(log_atexit);
}

/* --------------------------------------------------------------- публичный --- */

int32_t cvn_log_get_level(void) {
  int32_t lvl;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  lvl = g_log.level;
  lock_leave();
  return lvl;
}

void cvn_log_set_level(int32_t level) {
  if (level < CVN_LOG_TRACE || level > CVN_LOG_OFF)
    return;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  g_log.level = level;
  lock_leave();
}

cvn_error cvn_log_set_target(cvn_string spec) {
  int target = CVN_LOG_TO_STDERR;
  char path[CVN_LOG_PATH_MAX];
  if (parse_target(spec, &target, path, sizeof path) != 0)
    return cvn_error_make(CVN_ERR_INVALID);
  if (target == CVN_LOG_TO_FILE) {
    FILE *probe = open_log_file(path);
    if (probe == NULL)
      return cvn_error_make(CVN_ERR_IO);
    (void)fclose(probe);
  }
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  if (g_log.stopped) {
    lock_leave();
    return cvn_error_make(CVN_ERR_CLOSED);
  }
  g_log.pending_target = target;
  if (target == CVN_LOG_TO_FILE)
    memcpy(g_log.pending_path, path, sizeof path);
  else
    g_log.pending_path[0] = '\0';
  g_log.pending_set = 1;
  cond_broadcast();
  lock_leave();
  return cvn_error_make(CVN_OK);
}

void cvn_log_set_colors(bool on) {
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  g_log.colors_force = on ? 1 : 0;
  g_log.colors = detect_colors(g_log.out != NULL ? g_log.out : stderr);
  lock_leave();
}

void cvn_log_set_timestamps(bool on) {
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  g_log.timestamps = on ? 1 : 0;
  lock_leave();
}

bool cvn_log_enabled(int32_t level) {
  int32_t cur;
  if (level < CVN_LOG_TRACE || level > CVN_LOG_ERROR)
    return false;
  cur = cvn_log_get_level();
  return cur < CVN_LOG_OFF && level >= cur;
}

static cvn_error set_policy_locked(int32_t *dst, int32_t policy) {
  if (policy != CVN_LOG_POLICY_DROP && policy != CVN_LOG_POLICY_BLOCK)
    return cvn_error_make(CVN_ERR_INVALID);
  *dst = policy;
  return cvn_error_make(CVN_OK);
}

cvn_error cvn_log_set_policy(int32_t policy) {
  cvn_error e;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  e = set_policy_locked(&g_log.policy, policy);
  lock_leave();
  return e;
}

int32_t cvn_log_get_policy(void) {
  int32_t p;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  p = g_log.policy;
  lock_leave();
  return p;
}

cvn_error cvn_log_set_access_policy(int32_t policy) {
  cvn_error e;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  e = set_policy_locked(&g_log.access_policy, policy);
  lock_leave();
  return e;
}

int32_t cvn_log_get_access_policy(void) {
  int32_t p;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  p = g_log.access_policy;
  lock_leave();
  return p;
}

/* Резерв слота кольца под lock. DROP при полном кольце учитывает потерю;
   BLOCK ждёт (cond_wait отпускает lock), пока writer не освободит слот или
   логгер не остановят. Возврат 0 — запись не поставлена. */
static int reserve_slot_locked(int32_t policy) {
  if (g_log.stopped)
    return 0;
  if (g_log.cap == 0) {
    g_log.dropped++;
    return 0;
  }
  while (!g_log.stopped && g_log.count >= g_log.cap) {
    if (policy != CVN_LOG_POLICY_BLOCK) {
      g_log.dropped++;
      return 0;
    }
    cond_wait();
  }
  if (g_log.stopped)
    return 0;
  if (g_log.count >= g_log.cap) {
    g_log.dropped++;
    return 0;
  }
  return 1;
}

static void format_utc_seconds(int64_t sec, char *out, size_t cap) {
  time_t t = (time_t)sec;
  struct tm tmv;
  int year;
  memset(&tmv, 0, sizeof tmv);
#ifdef _WIN32
  if (gmtime_s(&tmv, &t) != 0)
    memset(&tmv, 0, sizeof tmv);
#else
  if (gmtime_r(&t, &tmv) == NULL)
    memset(&tmv, 0, sizeof tmv);
#endif
  /* Год ограничен четырьмя цифрами: иначе -Wformat-truncation на POSIX
     доказывает, что в 32-байтный буфер помещается не всегда. */
  year = tmv.tm_year + 1900;
  if (year < 0)
    year = 0;
  if (year > 9999)
    year = 9999;
  (void)snprintf(out, cap, "%04d-%02d-%02dT%02d:%02d:%02dZ", year,
                 tmv.tm_mon + 1, tmv.tm_mday, tmv.tm_hour, tmv.tm_min,
                 tmv.tm_sec);
}

void cvn_log_access(cvn_string method, cvn_string target,
                    int64_t status, int64_t latency_ms) {
  cvn_log_entry *e;
  char ts[32];
  char num[32];
  size_t off = 0;
  int64_t ms = latency_ms < 0 ? 0 : latency_ms;

  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  if (g_log.stopped) {
    lock_leave();
    return;
  }
  if (!reserve_slot_locked(g_log.access_policy)) {
    lock_leave();
    return;
  }
  e = &g_log.ring[g_log.tail];
  g_log.tail = (g_log.tail + 1) % g_log.cap;
  g_log.count++;
  e->level = CVN_LOG_INFO;
  e->access = 1;
  e->ts_ms = 0;
  e->tag[0] = '\0';
  e->body[0] = '\0';
  format_utc_seconds(now_epoch_ms() / 1000, ts, sizeof ts);
  off = append_str(e->body, sizeof e->body, off, ts);
  off = append_str(e->body, sizeof e->body, off, " ");
  (void)append_text(e->body, sizeof e->body, &off, method);
  off = append_str(e->body, sizeof e->body, off, " ");
  (void)append_text(e->body, sizeof e->body, &off, target);
  off = append_str(e->body, sizeof e->body, off, " ");
  (void)snprintf(num, sizeof num, "%lld", (long long)status);
  off = append_str(e->body, sizeof e->body, off, num);
  off = append_str(e->body, sizeof e->body, off, " ");
  (void)snprintf(num, sizeof num, "%lldms", (long long)ms);
  (void)append_str(e->body, sizeof e->body, off, num);
  cond_broadcast();
  lock_leave();
}

void cvn_log_write(int32_t level, cvn_string tag, cvn_string a, cvn_string b,
                   cvn_string c) {
  cvn_log_entry *e;
  size_t off = 0;

  if (level < CVN_LOG_TRACE || level > CVN_LOG_ERROR)
    return;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  if (g_log.stopped || level < g_log.level || g_log.level >= CVN_LOG_OFF) {
    lock_leave();
    return;
  }
  /* paused останавливает только поток-logger: производитель либо ждёт слот
     (BLOCK), либо теряет запись (DROP). */
  if (!reserve_slot_locked(g_log.policy)) {
    lock_leave();
    return;
  }
  e = &g_log.ring[g_log.tail];
  g_log.tail = (g_log.tail + 1) % g_log.cap;
  g_log.count++;
  e->level = level;
  e->access = 0;
  e->ts_ms = g_log.timestamps ? now_epoch_ms() : 0;
  e->tag[0] = '\0';
  e->body[0] = '\0';
  {
    size_t toff = 0;
    (void)append_text(e->tag, sizeof e->tag, &toff, tag);
  }
  (void)append_text(e->body, sizeof e->body, &off, a);
  (void)append_text(e->body, sizeof e->body, &off, b);
  (void)append_text(e->body, sizeof e->body, &off, c);
  cond_broadcast();
  lock_leave();
}

int64_t cvn_log_dropped(void) {
  int64_t n;
  lock_init();
  lock_enter();
  n = g_log.dropped;
  lock_leave();
  return n;
}

void cvn_log_flush(void) {
  lock_init();
  lock_enter();
  if (!g_log.started) {
    lock_leave();
    return;
  }
  while (!g_log.stopped &&
         (g_log.count > 0 || g_log.pending_set || g_log.writing))
    cond_wait();
  lock_leave();
}

void cvn_log_shutdown(void) {
  lock_init();
  lock_enter();
  if (!g_log.started || g_log.stopped) {
    lock_leave();
    return;
  }
  g_log.stopped = 1;
  cond_broadcast();
  lock_leave();
  if (g_log.thread_started) {
#ifdef _WIN32
    (void)WaitForSingleObject(g_log.thread, INFINITE);
    (void)CloseHandle(g_log.thread);
    g_log.thread = NULL;
#else
    (void)pthread_join(g_log.thread, NULL);
#endif
    g_log.thread_started = 0;
  }
  lock_enter();
  if (g_log.out != NULL && g_log.target == CVN_LOG_TO_FILE)
    (void)fclose(g_log.out);
  g_log.out = NULL;
  g_log.target = CVN_LOG_TO_NONE;
  if (g_log.ring != NULL) {
    free(g_log.ring);
    g_log.ring = NULL;
  }
  g_log.cap = 0;
#ifdef _WIN32
  if (g_log.cp_saved) {
    if (g_log.old_cp != 0)
      (void)SetConsoleOutputCP(g_log.old_cp);
    g_log.cp_saved = 0;
  }
#endif
  lock_leave();
}

/* ------------------------------------------------------------------- тесты --- */

void cvn_log_test_pause(bool paused) {
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  g_log.paused = paused ? 1 : 0;
  cond_broadcast();
  if (paused) {
    /* Ждём, пока поток-logger допишет текущую запись и встанет в ожидание:
       после возврата очередь пуста, дропы детерминированы. */
    while (g_log.thread_started && !g_log.writer_idle)
      cond_wait();
  }
  lock_leave();
}

int64_t cvn_log_test_capacity(void) {
  int64_t cap;
  lock_init();
  lock_enter();
  if (!g_log.started)
    log_init_locked();
  cap = (int64_t)g_log.cap;
  lock_leave();
  return cap;
}

int32_t cvn_log_test_colors(void) {
  int32_t c;
  lock_init();
  lock_enter();
  c = (int32_t)g_log.colors;
  lock_leave();
  return c;
}

int32_t cvn_log_test_colors_force(void) {
  int32_t c;
  lock_init();
  lock_enter();
  c = (int32_t)g_log.colors_force;
  lock_leave();
  return c;
}
