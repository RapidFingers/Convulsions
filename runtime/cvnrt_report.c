/* cvn-report.json: единый машинный отчёт об аварийном завершении (cvn-report-1).
 *
 * Один инцидент — один файл: причина, код выхода, сообщение, место сбоя,
 * контекст фибры, stats (счётчики исполнителя) и logTail (последние 32 строки
 * журнала). Поля, которые заполняются следующими этапами (errorPath,
 * backtrace, fibers), присутствуют пустыми, чтобы схема не менялась.
 */
#include "cvnrt_report.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <direct.h>
#else
#include <sys/stat.h>
#endif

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

void cvn_report_set_stats_fn(cvn_report_stats_fn fn) { g_stats_fn = fn; }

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
    fputs("},\n  \"errorPath\": [],\n  \"backtrace\": [],\n"
          "  \"fibers\": [],\n  \"logTail\": [",
          f);
    n = cvn_report_log_tail_count();
    for (i = 0; i < n; i++) {
      fputs(i > 0 ? ",\n    " : "\n    ", f);
      rep_json_str(f, cvn_report_log_tail_at(i));
    }
    if (n > 0)
      fputs("\n  ", f);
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
