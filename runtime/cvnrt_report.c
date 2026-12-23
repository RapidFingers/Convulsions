/* cvn-report.json: единый машинный отчёт об аварийном завершении (cvn-report-1).
 *
 * Один инцидент — один файл: причина, код выхода, сообщение, место сбоя,
 * контекст фибры, stats (счётчики исполнителя) и logTail (последние 32 строки
 * журнала). Поля, которые заполняются следующими этапами (errorPath,
 * backtrace, fibers), присутствуют пустыми, чтобы схема не менялась.
 *
 * Перехват SIGSEGV/SIGABRT (Windows: VEH для исключений доступа): отчёт
 * пишется из заранее выделенного статического буфера только
 * async-signal-safe операциями (на POSIX — open/write/close/_exit, на
 * Windows — CreateFileA/WriteFile/CloseHandle/TerminateProcess); без stdio,
 * malloc и лока. Для чтения site/fiber вызывается cvn_panic_get_info (только
 * TLS и атомарные чтения).
 */
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#endif
#include "cvnrt_report.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <direct.h>
#include <signal.h>
#include <windows.h>
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__linux__) || defined(__APPLE__)
#include <execinfo.h>
#define CVN_REPORT_HAVE_EXECINFO 1
#endif
#endif

#define CVN_REPORT_BT_MAX 32

#define CVN_REPORT_LOG_LINES 32
#define CVN_REPORT_LOG_LINE 160

/* Кольцо последних строк журнала и провайдер счётчиков исполнителя живут
 * здесь, чтобы cvnrt_report.c не ссылался на cvnrt_log.c / cvnrt_stats.c:
 * их может не быть в сборке, а отчёт пишется всегда. Заполняют их
 * cvn_report_log_line (cvnrt_log.c) и cvn_report_set_stats_fn (cvnrt_stats.c). */
static char g_log_tail[CVN_REPORT_LOG_LINES][CVN_REPORT_LOG_LINE];
static int g_log_head = 0;
static int g_log_count = 0;
static atomic_flag g_log_lock = ATOMIC_FLAG_INIT;
static cvn_report_stats_fn g_stats_fn = NULL;
static cvn_report_fibers_fn g_fibers_fn = NULL;

void cvn_report_set_stats_fn(cvn_report_stats_fn fn) { g_stats_fn = fn; }
void cvn_report_set_fibers_fn(cvn_report_fibers_fn fn) { g_fibers_fn = fn; }

int cvn_report_fibers_snapshot(cvn_report_fiber *out, int max) {
  return g_fibers_fn != NULL ? g_fibers_fn(out, max) : 0;
}

int cvn_report_stats_snapshot(const char **names, unsigned long long *vals,
                              int max) {
  return g_stats_fn != NULL ? g_stats_fn(names, vals, max) : 0;
}

/* --- Встроенная карта процедур и backtrace --------------------------------- */

static const cvn_map_proc *g_map = NULL;
static int g_map_count = 0;

void cvn_rt_set_map_table(const cvn_map_proc *procs, int count) {
  g_map = procs;
  g_map_count = count > 0 ? count : 0;
}

const cvn_map_proc *cvn_rt_map_proc(int n) {
  int i, k = 0;
  if (g_map == NULL || n < 0)
    return NULL;
  for (i = 0; i < g_map_count; i++) {
    if (g_map[i].cname == NULL)
      continue;
    if (k == n)
      return &g_map[i];
    k++;
  }
  return NULL;
}

/* Адрес → процедура модуля: ищем сегмент (процедуры модуля + маркер конца с
   cname == NULL), затем в нём ближайшую процедуру с addr <= frame. Кадр вне
   сегмента (или без карты) — external. */
static int rep_map_resolve(unsigned long long addr,
                           const cvn_map_proc **out) {
  int i, seg = 0;
  if (g_map == NULL || g_map_count <= 0)
    return 0;
  for (i = 0; i <= g_map_count; i++) {
    if (i == g_map_count || g_map[i].cname == NULL) {
      if (i < g_map_count) {
        unsigned long long end = (unsigned long long)(uintptr_t)g_map[i].addr;
        const cvn_map_proc *best = NULL;
        int k;
        for (k = seg; k < i; k++) {
          unsigned long long pa =
              (unsigned long long)(uintptr_t)g_map[k].addr;
          if (pa <= addr &&
              (best == NULL ||
               pa > (unsigned long long)(uintptr_t)best->addr))
            best = &g_map[k];
        }
        if (best != NULL && addr < end) {
          *out = best;
          return 1;
        }
      }
      seg = i + 1;
    }
  }
  return 0;
}

static int rep_capture_backtrace(void **frames, int max);

int cvn_report_resolve(unsigned long long addr, const cvn_map_proc **out) {
  return rep_map_resolve(addr, out);
}

int cvn_report_backtrace(void **frames, int max) {
  return rep_capture_backtrace(frames, max);
}

/* Захват адресов возврата текущего стека (в т.ч. фибры): CaptureStackBackTrace
   на Windows, backtrace() на POSIX. Кадры идут от точки вызова вниз. */
static int rep_capture_backtrace(void **frames, int max) {
#ifdef _WIN32
  USHORT n = CaptureStackBackTrace(0, (ULONG)max, frames, NULL);
  if (n > (USHORT)max)
    n = (USHORT)max;
  return (int)n;
#elif defined(CVN_REPORT_HAVE_EXECINFO)
  return backtrace(frames, max);
#else
  (void)frames;
  (void)max;
  return 0;
#endif
}

void cvn_report_log_line(const char *line, int64_t len) {
  char *dst;
  size_t n;
  int i;
  if (line == NULL || len <= 0)
    return;
  if (len > CVN_REPORT_LOG_LINE - 1)
    len = CVN_REPORT_LOG_LINE - 1;
  while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
    len--;
  while (atomic_flag_test_and_set(&g_log_lock)) {
  }
  dst = g_log_tail[g_log_head];
  n = (size_t)len;
  for (i = 0; i < (int)n; i++)
    dst[i] = line[i];
  dst[n] = '\0';
  g_log_head = (g_log_head + 1) % CVN_REPORT_LOG_LINES;
  if (g_log_count < CVN_REPORT_LOG_LINES)
    g_log_count++;
  atomic_flag_clear(&g_log_lock);
}

int cvn_report_log_tail_count(void) { return g_log_count; }

/* --- Кольцо трассировки (CVN_TRACE=1, поле trace в cvn-report.json) --------- */

#define CVN_TRACE_RING 128
#define CVN_TRACE_TAIL 100
#define CVN_TRACE_KIND 16
#define CVN_TRACE_DETAIL 160

typedef struct {
  unsigned long long t; /* мкс от первого обращения к трассировке */
  char kind[CVN_TRACE_KIND];
  char detail[CVN_TRACE_DETAIL];
} rep_trace_ev;

static rep_trace_ev g_trace[CVN_TRACE_RING];
static int g_trace_head = 0;
static int g_trace_count = 0;
static atomic_flag g_trace_lock = ATOMIC_FLAG_INIT;
static int g_trace_state = 0; /* 0 — не читали окружение, 1 — вкл, -1 — выкл */
static unsigned long long g_trace_t0 = 0;

static unsigned long long rep_now_us(void) {
#ifdef _WIN32
  LARGE_INTEGER c, fr;
  QueryPerformanceCounter(&c);
  if (!QueryPerformanceFrequency(&fr) || fr.QuadPart <= 0)
    return 0;
  return (unsigned long long)(c.QuadPart / fr.QuadPart) * 1000000ULL +
         (unsigned long long)(c.QuadPart % fr.QuadPart) * 1000000ULL /
             (unsigned long long)fr.QuadPart;
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
    return 0;
  return (unsigned long long)ts.tv_sec * 1000000ULL +
         (unsigned long long)ts.tv_nsec / 1000ULL;
#endif
}

int cvn_trace_enabled(void) {
  if (g_trace_state == 0) {
    const char *v = getenv("CVN_TRACE");
    int on = v != NULL && v[0] != '\0' && strcmp(v, "0") != 0 &&
             strcmp(v, "false") != 0 && strcmp(v, "off") != 0;
    g_trace_t0 = rep_now_us();
    g_trace_state = on ? 1 : -1;
  }
  return g_trace_state == 1;
}

void cvn_trace_event(const char *kind, const char *detail) {
  rep_trace_ev *ev;
  unsigned long long now, t;
  size_t n;
  int i;
  if (!cvn_trace_enabled())
    return;
  now = rep_now_us();
  t = now >= g_trace_t0 ? now - g_trace_t0 : 0;
  while (atomic_flag_test_and_set(&g_trace_lock)) {
  }
  ev = &g_trace[g_trace_head];
  ev->t = t;
  for (n = 0; kind != NULL && kind[n] != '\0' && n + 1 < CVN_TRACE_KIND; n++)
    ev->kind[n] = kind[n];
  ev->kind[n] = '\0';
  for (i = 0; detail != NULL && detail[i] != '\0' && i + 1 < CVN_TRACE_DETAIL;
       i++)
    ev->detail[i] = detail[i];
  ev->detail[i] = '\0';
  g_trace_head = (g_trace_head + 1) % CVN_TRACE_RING;
  if (g_trace_count < CVN_TRACE_RING)
    g_trace_count++;
  atomic_flag_clear(&g_trace_lock);
}

/* --- Кольцо пути ошибки (errorPath отчёта, TLS потока) -------------------- */

#define CVN_ERR_PATH_MAX 16

typedef struct cvn_err_path_tls {
  const char *path[CVN_ERR_PATH_MAX];
  int n;
} cvn_err_path_tls;

static cvn_err_path_tls *err_path_tls(void) {
#ifdef _WIN32
  return (cvn_err_path_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_REPORT,
                                           sizeof(cvn_err_path_tls));
#else
  static _Thread_local cvn_err_path_tls t;
  return &t;
#endif
}

static const cvn_err_path_tls *err_path_tls_peek(void) {
#ifdef _WIN32
  return (const cvn_err_path_tls *)cvn_thread_tls_peek(CVN_TLS_SLOT_REPORT);
#else
  return err_path_tls();
#endif
}

void cvn_err_path_push(const char *site) {
  cvn_err_path_tls *t = err_path_tls();
  int i;
  if (site == NULL)
    return;
  if (t->n < CVN_ERR_PATH_MAX) {
    t->path[t->n++] = site;
    return;
  }
  for (i = 1; i < CVN_ERR_PATH_MAX; i++)
    t->path[i - 1] = t->path[i];
  t->path[CVN_ERR_PATH_MAX - 1] = site;
}

void cvn_err_path_reset(void) { err_path_tls()->n = 0; }

int cvn_err_path_count(void) {
  const cvn_err_path_tls *t = err_path_tls_peek();
  return t != NULL ? t->n : 0;
}

const char *cvn_err_path_at(int idx) {
  const cvn_err_path_tls *t = err_path_tls_peek();
  if (t == NULL || idx < 0 || idx >= t->n)
    return "";
  return t->path[idx];
}

const char *cvn_report_log_tail_at(int idx) {
  int start;
  if (idx < 0 || idx >= g_log_count)
    return "";
  start = (g_log_head - g_log_count + CVN_REPORT_LOG_LINES) %
          CVN_REPORT_LOG_LINES;
  return g_log_tail[(start + idx) % CVN_REPORT_LOG_LINES];
}

static void rep_json_str(FILE *f, const char *s) {
  const unsigned char *p = (const unsigned char *)(s != NULL ? s : "");
  fputc('"', f);
  for (; *p != 0; p++) {
    unsigned char c = *p;
    if (c == '"' || c == '\\') {
      fputc('\\', f);
      fputc((int)c, f);
    } else if (c == '\n') {
      fputs("\\n", f);
    } else if (c == '\r') {
      fputs("\\r", f);
    } else if (c == '\t') {
      fputs("\\t", f);
    } else if (c < 0x20) {
      fprintf(f, "\\u%04x", (unsigned)c);
    } else {
      fputc((int)c, f);
    }
  }
  fputc('"', f);
}

/* --- Перехват SIGSEGV/SIGABRT: запись отчёта без stdio --------------------- */

#define CVN_REPORT_SIG_BUF 32768
#define CVN_REPORT_PATH_MAX 700

static char g_sig_buf[CVN_REPORT_SIG_BUF];
static char g_sig_dir[512];
static char g_sig_path[CVN_REPORT_PATH_MAX];
static int g_sig_installed = 0;
static atomic_flag g_sig_lock = ATOMIC_FLAG_INIT;

typedef struct {
  char *p;
  char *end;
} rep_buf;

static void rb_ch(rep_buf *b, char c) {
  if (b->p < b->end)
    *b->p++ = c;
}

static void rb_put(rep_buf *b, const char *s) {
  while (s != NULL && *s != '\0') {
    rb_ch(b, *s);
    s++;
  }
}

static void rb_str(rep_buf *b, const char *s) {
  static const char hex[] = "0123456789abcdef";
  const unsigned char *p = (const unsigned char *)(s != NULL ? s : "");
  rb_ch(b, '"');
  for (; *p != 0; p++) {
    unsigned char c = *p;
    if (c == '"' || c == '\\') {
      rb_ch(b, '\\');
      rb_ch(b, (char)c);
    } else if (c == '\n') {
      rb_put(b, "\\n");
    } else if (c == '\r') {
      rb_put(b, "\\r");
    } else if (c == '\t') {
      rb_put(b, "\\t");
    } else if (c < 0x20) {
      rb_put(b, "\\u00");
      rb_ch(b, hex[(c >> 4) & 0xF]);
      rb_ch(b, hex[c & 0xF]);
    } else {
      rb_ch(b, (char)c);
    }
  }
  rb_ch(b, '"');
}

static void rb_uint(rep_buf *b, unsigned long long v) {
  char tmp[24];
  int n = 0;
  if (v == 0) {
    rb_ch(b, '0');
    return;
  }
  while (v > 0 && n < (int)sizeof tmp) {
    tmp[n++] = (char)('0' + (int)(v % 10));
    v /= 10;
  }
  while (n > 0)
    rb_ch(b, tmp[--n]);
}

static void rb_int(rep_buf *b, int v) {
  if (v < 0) {
    rb_ch(b, '-');
    rb_uint(b, (unsigned long long)(-(long long)v));
  } else {
    rb_uint(b, (unsigned long long)v);
  }
}

static void rep_sig_prepare_dir(void) {
  const char *dir = getenv("CVN_REPORT_DIR");
  size_t i = 0;
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  while (dir[i] != '\0' && i + 1 < sizeof g_sig_dir) {
    g_sig_dir[i] = dir[i];
    i++;
  }
  g_sig_dir[i] = '\0';
#ifdef _WIN32
  (void)_mkdir(g_sig_dir);
#else
  (void)mkdir(g_sig_dir, 0755);
#endif
}

static void rep_sig_path(char *out, size_t cap, const char *dir) {
  size_t i = 0, j = 0;
  const char *name = "cvn-report.json";
  while (dir[i] != '\0' && j + 1 < cap) {
    out[j++] = dir[i++];
  }
  if (j > 0 && out[j - 1] != '/' && out[j - 1] != '\\' && j + 1 < cap)
    out[j++] = '/';
  i = 0;
  while (name[i] != '\0' && j + 1 < cap) {
    out[j++] = name[i++];
  }
  out[j] = '\0';
}

static int rep_sig_write_file(const char *path, const char *data, int len) {
  int off = 0;
#ifdef _WIN32
  HANDLE h = CreateFileA(path, GENERIC_WRITE, FILE_SHARE_READ, NULL,
                         CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
  DWORD wr;
  if (h == INVALID_HANDLE_VALUE)
    return -1;
  while (off < len) {
    if (!WriteFile(h, data + off, (DWORD)(len - off), &wr, NULL) || wr == 0) {
      (void)CloseHandle(h);
      return -1;
    }
    off += (int)wr;
  }
  (void)CloseHandle(h);
#else
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0)
    return -1;
  while (off < len) {
    ssize_t w = write(fd, data + off, (size_t)(len - off));
    if (w <= 0) {
      (void)close(fd);
      return -1;
    }
    off += (int)w;
  }
  (void)close(fd);
#endif
  return 0;
}

static CVN_NORETURN void rep_sig_finish(int exitCode) {
#ifdef _WIN32
  (void)TerminateProcess(GetCurrentProcess(), (UINT)exitCode);
  for (;;) {
  }
#else
  _exit(exitCode);
#endif
}

/* Минимальный отчёт из статического буфера: reason "signal", message —
   имя сигнала, exitCode — 128 + номер сигнала (SIGSEGV 139, SIGABRT 134,
   SIGFPE 136, SIGILL 132, SIGBUS 135). Остальные поля — как у полного
   отчёта (stats и logTail читаются без блокировок). */
static CVN_NORETURN void rep_signal_emit(const char *name, int exitCode) {
  rep_buf b;
  int i, n, len;
  cvn_panic_info info;
  const char *names[16];
  unsigned long long vals[16];
  if (atomic_flag_test_and_set(&g_sig_lock))
    rep_sig_finish(exitCode);
  b.p = g_sig_buf;
  b.end = g_sig_buf + sizeof g_sig_buf - 1;
  cvn_panic_get_info(&info);
  rb_put(&b, "{\n  \"schema\": \"cvn-report-1\",\n  \"reason\": \"signal\",\n"
             "  \"exitCode\": ");
  rb_int(&b, exitCode);
  rb_put(&b, ",\n  \"message\": ");
  rb_str(&b, name);
  rb_put(&b, ",\n  \"site\": ");
  rb_str(&b, info.mark);
  rb_put(&b, ",\n  \"fiber\": { \"pool\": ");
  if (info.pool != NULL)
    rb_str(&b, info.pool);
  else
    rb_put(&b, "null");
  rb_put(&b, ", \"worker\": ");
  rb_int(&b, info.worker);
  rb_put(&b, ", \"mark\": ");
  if (info.mark != NULL)
    rb_str(&b, info.mark);
  else
    rb_put(&b, "null");
  rb_put(&b, " },\n  \"stats\": {");
  if (g_stats_fn != NULL) {
    n = g_stats_fn(names, vals, 16);
    if (n > 15)
      n = 15;
    for (i = 0; i < n; i++) {
      rb_put(&b, i > 0 ? ", \"" : " \"");
      rb_put(&b, names[i]);
      rb_put(&b, "\": ");
      rb_uint(&b, vals[i]);
    }
    if (n > 0)
      rb_ch(&b, ' ');
  }
  rb_put(&b, "},\n  \"errorPath\": [");
  n = cvn_err_path_count();
  for (i = 0; i < n; i++) {
    rb_put(&b, i > 0 ? ",\n    " : "\n    ");
    rb_str(&b, cvn_err_path_at(i));
  }
  if (n > 0)
    rb_put(&b, "\n  ");
  rb_put(&b, "],\n  \"backtrace\": [],\n"
             "  \"fibers\": [],\n  \"logTail\": [");
  n = cvn_report_log_tail_count();
  for (i = 0; i < n; i++) {
    rb_put(&b, i > 0 ? ",\n    " : "\n    ");
    rb_str(&b, cvn_report_log_tail_at(i));
  }
  if (n > 0)
    rb_put(&b, "\n  ");
  rb_put(&b, "]\n}\n");
  len = (int)(b.p - g_sig_buf);
  rep_sig_path(g_sig_path, sizeof g_sig_path, g_sig_dir);
  if (rep_sig_write_file(g_sig_path, g_sig_buf, len) != 0) {
    (void)rep_sig_write_file("cvn-report.json", g_sig_buf, len);
  }
  rep_sig_finish(exitCode);
}

#ifdef _WIN32
static LONG CALLBACK rep_veh(PEXCEPTION_POINTERS ep) {
  DWORD code = (ep != NULL && ep->ExceptionRecord != NULL)
                   ? ep->ExceptionRecord->ExceptionCode
                   : 0;
  if (code == EXCEPTION_ACCESS_VIOLATION || code == EXCEPTION_STACK_OVERFLOW ||
      code == EXCEPTION_IN_PAGE_ERROR)
    rep_signal_emit("SIGSEGV", 139);
  if (code == EXCEPTION_INT_DIVIDE_BY_ZERO || code == EXCEPTION_INT_OVERFLOW)
    rep_signal_emit("SIGFPE", 136);
  if (code == EXCEPTION_ILLEGAL_INSTRUCTION ||
      code == EXCEPTION_PRIV_INSTRUCTION)
    rep_signal_emit("SIGILL", 132);
  return EXCEPTION_CONTINUE_SEARCH;
}

static void rep_win_sig(int sig) {
  switch (sig) {
    case SIGABRT:
      rep_signal_emit("SIGABRT", 134);
    case SIGFPE:
      rep_signal_emit("SIGFPE", 136);
    case SIGILL:
      rep_signal_emit("SIGILL", 132);
    case SIGSEGV:
      rep_signal_emit("SIGSEGV", 139);
    default:
      rep_signal_emit("SIGNAL", 128 + sig);
  }
}
#else
static void rep_posix_sig(int sig, siginfo_t *si, void *uc) {
  const char *name = "SIGNAL";
  (void)si;
  (void)uc;
  switch (sig) {
    case SIGSEGV:
      name = "SIGSEGV";
      break;
    case SIGABRT:
      name = "SIGABRT";
      break;
    case SIGBUS:
      name = "SIGBUS";
      break;
    case SIGFPE:
      name = "SIGFPE";
      break;
    case SIGILL:
      name = "SIGILL";
      break;
    default:
      break;
  }
  rep_signal_emit(name, 128 + sig);
}
#endif

void cvn_report_signal_install(void) {
  if (g_sig_installed)
    return;
  g_sig_installed = 1;
  rep_sig_prepare_dir();
#ifdef _WIN32
  (void)AddVectoredExceptionHandler(1, rep_veh);
  (void)signal(SIGABRT, rep_win_sig);
  (void)signal(SIGFPE, rep_win_sig);
  (void)signal(SIGILL, rep_win_sig);
  (void)signal(SIGSEGV, rep_win_sig);
#else
  {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = rep_posix_sig;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    (void)sigaction(SIGSEGV, &sa, NULL);
    (void)sigaction(SIGABRT, &sa, NULL);
    (void)sigaction(SIGBUS, &sa, NULL);
    (void)sigaction(SIGFPE, &sa, NULL);
    (void)sigaction(SIGILL, &sa, NULL);
  }
#endif
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((constructor)) static void rep_signal_ctor(void) {
  cvn_report_signal_install();
}
#endif

static void rep_archive_dir(char *out, size_t cap) {
  const char *dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  snprintf(out, cap, "%s", dir);
#ifdef _WIN32
  (void)_mkdir(out);
#else
  (void)mkdir(out, 0755);
#endif
}

static int rep_file_exists(const char *path) {
  FILE *f = fopen(path, "rb");
  if (f == NULL)
    return 0;
  fclose(f);
  return 1;
}

void cvn_report_archive_artifact(const char *name, const char *schema,
                                 const char *command) {
  char dir[512];
  char path[1024];
  char backup[1280];
  char base[256];
  char ts[40];
  char archived[320];
  char index[1024];
  char line[2048];
  char logts[40];
  const char *dot;
  size_t n;
  int attempt;
  time_t now;
  struct tm g;
  FILE *f;

  if (name == NULL || name[0] == '\0')
    return;
  rep_archive_dir(dir, sizeof dir);
  snprintf(path, sizeof path, "%s/%s", dir, name);
  now = time(NULL);
#ifdef _WIN32
  if (gmtime_s(&g, &now) != 0)
    memset(&g, 0, sizeof g);
#else
  if (gmtime_r(&now, &g) == NULL)
    memset(&g, 0, sizeof g);
#endif
  snprintf(ts, sizeof ts, "%04d%02d%02dT%02d%02d%02dZ", g.tm_year + 1900,
           g.tm_mon + 1, g.tm_mday, g.tm_hour, g.tm_min, g.tm_sec);
  snprintf(logts, sizeof logts, "%04d-%02d-%02dT%02d:%02d:%02dZ",
           g.tm_year + 1900, g.tm_mon + 1, g.tm_mday, g.tm_hour, g.tm_min,
           g.tm_sec);

  archived[0] = '\0';
  if (rep_file_exists(path)) {
    /* Базовое имя без расширения .json: cvn-report.json -> cvn-report */
    snprintf(base, sizeof base, "%s", name);
    n = strlen(base);
    if (n > 5 && strcmp(base + n - 5, ".json") == 0)
      base[n - 5] = '\0';
    for (attempt = 0; attempt < 100; attempt++) {
      if (attempt == 0)
        snprintf(backup, sizeof backup, "%s/%s.%s.json", dir, base, ts);
      else
        snprintf(backup, sizeof backup, "%s/%s.%s-%d.json", dir, base, ts,
                 attempt);
      if (!rep_file_exists(backup)) {
        if (rename(path, backup) == 0) {
          dot = strrchr(backup, '/');
          snprintf(archived, sizeof archived, "%s",
                   dot != NULL ? dot + 1 : backup);
        }
        break;
      }
    }
  }

  snprintf(index, sizeof index, "%s/cvn-artifacts.jsonl", dir);
  if (!rep_file_exists(index)) {
    f = fopen(index, "ab");
    if (f != NULL) {
      fputs("{\"schema\":\"cvn-artifacts-1\"}\n", f);
      fclose(f);
    }
  }
  f = fopen(index, "ab");
  if (f == NULL)
    return;
  fputs("{\"ts\":", f);
  rep_json_str(f, logts);
  fputs(",\"name\":", f);
  rep_json_str(f, name);
  fputs(",\"schema\":", f);
  rep_json_str(f, schema != NULL ? schema : "");
  fputs(",\"command\":", f);
  rep_json_str(f, command != NULL ? command : "");
  if (archived[0] != '\0') {
    fputs(",\"archived\":", f);
    rep_json_str(f, archived);
  }
  fputs("}\n", f);
  fclose(f);
  (void)line;
}

int cvn_report_write(const char *reason, int exitCode, const char *message,
                     const char *site, const cvn_panic_info *info) {
  char path[1024];
  const char *dir;
  FILE *f;
  const char *pool = NULL;
  const char *mark = NULL;
  int worker = -1;
  dir = getenv("CVN_REPORT_DIR");
  if (dir == NULL || dir[0] == '\0')
    dir = "build";
  cvn_report_archive_artifact("cvn-report.json", "cvn-report-1", reason);
  snprintf(path, sizeof path, "%s/cvn-report.json", dir);
  f = fopen(path, "wb");
  if (f == NULL) {
#ifdef _WIN32
    (void)_mkdir(dir);
#else
    (void)mkdir(dir, 0755);
#endif
    f = fopen(path, "wb");
  }
  if (f == NULL) {
    snprintf(path, sizeof path, "cvn-report.json");
    f = fopen(path, "wb");
  }
  if (f == NULL) {
    fprintf(stderr, "[cvn-report] cannot write cvn-report.json\n");
    fflush(stderr);
    return -1;
  }
  if (info != NULL) {
    pool = info->pool;
    worker = info->worker;
    mark = info->mark;
  }
  fputs("{\n  \"schema\": \"cvn-report-1\",\n  \"reason\": ", f);
  rep_json_str(f, reason != NULL ? reason : "unknown");
  fprintf(f, ",\n  \"exitCode\": %d,\n  \"message\": ", exitCode);
  rep_json_str(f, message);
  fputs(",\n  \"site\": ", f);
  rep_json_str(f, site);
  fputs(",\n  \"fiber\": { \"pool\": ", f);
  if (pool != NULL)
    rep_json_str(f, pool);
  else
    fputs("null", f);
  fprintf(f, ", \"worker\": %d, \"mark\": ", worker);
  if (mark != NULL)
    rep_json_str(f, mark);
  else
    fputs("null", f);
  {
    int i, n;
    const char *names[16];
    unsigned long long vals[16];
    fputs(" },\n  \"stats\": {", f);
    if (g_stats_fn != NULL) {
      n = g_stats_fn(names, vals, 16);
      if (n > 15)
        n = 15;
      for (i = 0; i < n; i++)
        fprintf(f, "%s\"%s\": %llu", i > 0 ? ", " : " ", names[i], vals[i]);
      if (n > 0)
        fputc(' ', f);
    }
    fputs("},\n  \"errorPath\": [", f);
    n = cvn_err_path_count();
    for (i = 0; i < n; i++) {
      fputs(i > 0 ? ",\n    " : "\n    ", f);
      rep_json_str(f, cvn_err_path_at(i));
    }
    if (n > 0)
      fputs("\n  ", f);
    fputs("],\n  \"backtrace\": [", f);
    {
      void *frames[CVN_REPORT_BT_MAX];
      int fn = rep_capture_backtrace(frames, CVN_REPORT_BT_MAX);
      int fi;
      for (fi = 0; fi < fn; fi++) {
        unsigned long long a = (unsigned long long)(uintptr_t)frames[fi];
        const cvn_map_proc *mp = NULL;
        fputs(fi > 0 ? ",\n    " : "\n    ", f);
        fprintf(f, "{ \"addr\": \"0x%llx\"", a);
        if (rep_map_resolve(a, &mp)) {
          char sitebuf[1024];
          snprintf(sitebuf, sizeof sitebuf, "%s:%d",
                   mp->file != NULL ? mp->file : "?", mp->line);
          fputs(", \"kind\": \"conv\", \"proc\": ", f);
          rep_json_str(f, mp->cname);
          fputs(", \"site\": ", f);
          rep_json_str(f, sitebuf);
        } else {
          fputs(", \"kind\": \"external\"", f);
        }
        fputs(" }", f);
      }
      if (fn > 0)
        fputs("\n  ", f);
    }
    fputs("],\n  \"fibers\": [", f);
    {
      cvn_report_fiber fl[64];
      int fc = 0;
      if (g_fibers_fn != NULL)
        fc = g_fibers_fn(fl, 64);
      if (fc > 64)
        fc = 64;
      for (i = 0; i < fc; i++) {
        fputs(i > 0 ? ",\n    " : "\n    ", f);
        fputs("{ \"pool\": ", f);
        if (fl[i].pool != NULL)
          rep_json_str(f, fl[i].pool);
        else
          fputs("null", f);
        fprintf(f, ", \"worker\": %d, \"state\": ", fl[i].worker);
        rep_json_str(f, fl[i].state != NULL ? fl[i].state : "?");
        fputs(", \"mark\": ", f);
        if (fl[i].mark != NULL)
          rep_json_str(f, fl[i].mark);
        else
          fputs("null", f);
        fputs(", \"wait\": ", f);
        if (fl[i].wait != NULL)
          rep_json_str(f, fl[i].wait);
        else
          fputs("null", f);
        fprintf(f, ", \"stackUsed\": %lld }", fl[i].stack_used);
        if (i + 1 >= fc)
          break;
      }
      if (fc > 0)
        fputs("\n  ", f);
    }
    fputs("],\n  \"logTail\": [", f);
    n = cvn_report_log_tail_count();
    for (i = 0; i < n; i++) {
      fputs(i > 0 ? ",\n    " : "\n    ", f);
      rep_json_str(f, cvn_report_log_tail_at(i));
    }
    if (n > 0)
      fputs("\n  ", f);
    fputs("],\n  \"trace\": [", f);
    {
      int tn = g_trace_count;
      int start;
      if (tn > CVN_TRACE_TAIL)
        tn = CVN_TRACE_TAIL;
      start = (g_trace_head - tn + CVN_TRACE_RING) % CVN_TRACE_RING;
      for (i = 0; i < tn; i++) {
        const rep_trace_ev *ev = &g_trace[(start + i) % CVN_TRACE_RING];
        fputs(i > 0 ? ",\n    " : "\n    ", f);
        fprintf(f, "{ \"t\": %llu, \"kind\": ", ev->t);
        rep_json_str(f, ev->kind);
        fputs(", \"detail\": ", f);
        rep_json_str(f, ev->detail);
        fputs(" }", f);
      }
      if (tn > 0)
        fputs("\n  ", f);
    }
    fputs("]\n}\n", f);
  }
  if (fclose(f) != 0)
    return -1;
  return 0;
}

CVN_NORETURN void cvn_report_fatal(const char *reason, int exitCode,
                                   const char *message, const char *site,
                                   const cvn_panic_info *info) {
  (void)cvn_report_write(reason, exitCode, message, site, info);
  exit(exitCode);
}
