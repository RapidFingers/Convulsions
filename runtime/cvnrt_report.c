/* cvn-report.json: единый машинный отчёт об аварийном завершении (cvn-report-1).
 *
 * Один инцидент — один файл: причина, код выхода, сообщение, место сбоя,
 * контекст фибры. Поля, которые заполняются следующими этапами (errorPath,
 * backtrace, fibers, logTail), присутствуют пустыми, чтобы схема не менялась.
 */
#include "cvnrt_report.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <direct.h>
#else
#include <sys/stat.h>
#endif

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
  fputs(" },\n  \"errorPath\": [],\n  \"backtrace\": [],\n"
        "  \"fibers\": [],\n  \"logTail\": []\n}\n",
        f);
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
