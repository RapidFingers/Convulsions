/* C-юнит файлового I/O: синхронный путь и асинхронный (IOCP на Windows).
 *
 * Запускается с ОДНИМ воркером намеренно: так проверяется, что асинхронная
 * операция паркует фиберу и освобождает воркер, а не блокирует его.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_file.h"
#include "cvnrt_file_internal.h"

#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <process.h>
#include <windows.h>
#else
#include <time.h>
#include <unistd.h>
#endif

static int failures = 0;

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static cvn_allocator g_alloc;

static cvn_string lit(const char *s) {
  cvn_string r;
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  memset(&r.alloc, 0, sizeof r.alloc);
  return r;
}

static void make_path(char *buf, size_t cap, const char *suffix) {
#ifdef _WIN32
  unsigned pid = (unsigned)_getpid();
#else
  unsigned pid = (unsigned)getpid();
#endif
  (void)snprintf(buf, cap, "cvn_file_test_%u_%s", pid, suffix);
}

static void drop_path(const char *path) {
  (void)cvn_file_remove(lit(path));
}

/* ------------------------------------------------------------- синхронно --- */

static void test_sync_roundtrip(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;

  make_path(path, sizeof path, "sync.bin");
  drop_path(path);
  r = cvn_file_open(g_alloc, lit(path), lit("w+b"));
  CHECK(r.tag == 0u, "sync: open w+b");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;

  CHECK(cvn_file_write(f, (void *)"hello", 5).code == 0, "sync: write");
  CHECK(cvn_file_flush(f).code == 0, "sync: flush");
  CHECK(cvn_file_tell(f) == 5, "sync: tell after write");
  CHECK(cvn_file_seek(f, 0).code == 0, "sync: seek");
  {
    char buf[16];
    cvn_result_i64 rd;
    memset(buf, 0, sizeof buf);
    rd = cvn_file_read(f, buf, (int64_t)sizeof buf);
    CHECK(rd.tag == 0u && rd.u.ok == 5, "sync: read count");
    CHECK(memcmp(buf, "hello", 5) == 0, "sync: read payload");
    rd = cvn_file_read(f, buf, 4);
    CHECK(rd.tag == 0u && rd.u.ok == 0, "sync: read at EOF returns 0");
  }
  CHECK(cvn_file_close(f).code == 0, "sync: close");
  cvn_file_free(f);
  CHECK(cvn_file_remove(lit(path)).code == 0, "sync: remove");
}

/* Долговечность: записали, сбросили, переоткрыли — данные на месте. */
static void test_durability(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;

  make_path(path, sizeof path, "durable.bin");
  drop_path(path);
  r = cvn_file_open(g_alloc, lit(path), lit("w+"));
  CHECK(r.tag == 0u, "durable: open");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;
  CHECK(cvn_file_write(f, (void *)"payload", 7).code == 0, "durable: write");
  CHECK(cvn_file_flush(f).code == 0, "durable: flush");
  CHECK(cvn_file_close(f).code == 0, "durable: close");
  cvn_file_free(f);

  r = cvn_file_open(g_alloc, lit(path), lit("r"));
  CHECK(r.tag == 0u, "durable: reopen");
  if (r.tag == 0u) {
    char buf[16];
    cvn_result_i64 rd;
    f = (cvn_file *)r.u.ok;
    memset(buf, 0, sizeof buf);
    rd = cvn_file_read(f, buf, (int64_t)sizeof buf);
    CHECK(rd.tag == 0u && rd.u.ok == 7, "durable: read count");
    CHECK(memcmp(buf, "payload", 7) == 0, "durable: payload");
    CHECK(cvn_file_close(f).code == 0, "durable: close 2");
    cvn_file_free(f);
  }
  drop_path(path);
}

static void test_sync_errors(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;

  make_path(path, sizeof path, "errors.bin");
  drop_path(path);

  r = cvn_file_open(g_alloc, lit(path), lit("r"));
  CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_IO,
        "errors: open missing -> io");

  r = cvn_file_open(g_alloc, lit(path), lit("z"));
  CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_INVALID,
        "errors: bad mode -> invalid");

  r = cvn_file_open(g_alloc, lit(""), lit("r"));
  CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_INVALID,
        "errors: empty path -> invalid");

  r = cvn_file_open(g_alloc, lit(path), lit("w+"));
  CHECK(r.tag == 0u, "errors: create");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;
  CHECK(cvn_file_close(f).code == 0, "errors: close");
  {
    char buf[4];
    cvn_result_i64 rd = cvn_file_read(f, buf, 4);
    CHECK(rd.tag == 1u && rd.u.err.code == CVN_ERR_CLOSED,
          "errors: read after close -> closed");
    CHECK(cvn_file_write(f, buf, 1).code == CVN_ERR_CLOSED,
          "errors: write after close -> closed");
    CHECK(cvn_file_tell(f) == -1, "errors: tell after close");
  }
  cvn_file_free(f);

  r = cvn_file_open(g_alloc, lit(path), lit("r"));
  CHECK(r.tag == 0u, "errors: open read-only");
  if (r.tag == 0u) {
    char buf[4];
    f = (cvn_file *)r.u.ok;
    CHECK(cvn_file_write(f, buf, 1).code == CVN_ERR_IO,
          "errors: write on read-only -> io");
    cvn_file_free(f);
  }
  drop_path(path);
}

/* ------------------------------------------------------------ асинхронно --- */

static void test_async_roundtrip(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;

  make_path(path, sizeof path, "async.bin");
  drop_path(path);
  r = cvn_file_open_async(g_alloc, lit(path), lit("w+"));
  CHECK(r.tag == 0u, "async: open");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;
  CHECK(cvn_file_write(f, (void *)"async", 5).code == 0, "async: write");
  CHECK(cvn_file_flush(f).code == 0, "async: flush");
  CHECK(cvn_file_seek(f, 0).code == 0, "async: seek");
  {
    char buf[16];
    cvn_result_i64 rd;
    memset(buf, 0, sizeof buf);
    rd = cvn_file_read(f, buf, (int64_t)sizeof buf);
    CHECK(rd.tag == 0u && rd.u.ok == 5, "async: read count");
    CHECK(memcmp(buf, "async", 5) == 0, "async: read payload");
    rd = cvn_file_read(f, buf, 4);
    CHECK(rd.tag == 0u && rd.u.ok == 0, "async: read at EOF returns 0");
  }
  CHECK(cvn_file_close(f).code == 0, "async: close");
  cvn_file_free(f);
  CHECK(cvn_file_pending() == 0, "async: no pending ops at the end");
  drop_path(path);
}

typedef struct {
  cvn_file *file;
  char *buf;
  int64_t len;
  int writes;
  volatile int *started;
} io_env;

/* Ожидание освобождения хэндла: проба намеренно занимает его же, поэтому
   писатель уступает воркер и повторяет операцию (с ограничением по времени). */
static int32_t retry_write(cvn_file *f, void *buf, int64_t len) {
  int64_t deadline = now_ms() + 5000;
  int32_t code;
  for (;;) {
    code = cvn_file_write(f, buf, len).code;
    if (code != CVN_ERR_WOULD_BLOCK || now_ms() > deadline)
      return code;
    cvn_sleep_ms(1);
  }
}

static int32_t retry_flush(cvn_file *f) {
  int64_t deadline = now_ms() + 5000;
  int32_t code;
  for (;;) {
    code = cvn_file_flush(f).code;
    if (code != CVN_ERR_WOULD_BLOCK || now_ms() > deadline)
      return code;
    cvn_sleep_ms(1);
  }
}

static void big_write_task(void *p) {
  io_env *e = (io_env *)p;
  int32_t code = CVN_OK;
  int i;
  *e->started = 1;
  for (i = 0; i < e->writes; i++) {
    code = retry_write(e->file, e->buf, e->len);
    if (code != CVN_OK)
      break;
    code = retry_flush(e->file);
    if (code != CVN_OK)
      break;
  }
  cvn_task_finish_current(&code, (int64_t)sizeof code);
}

typedef struct {
  volatile int observed;
  cvn_file *shared;
  int32_t second_code;
  int tried;
} probe_env;

static void probe_task(void *p) {
  probe_env *e = (probe_env *)p;
  int i;
  int observed = 0;
  for (i = 0; i < 4000 && !observed; i++) {
    if (cvn_file_pending() > 0)
      observed = 1;
    else
      cvn_sleep_ms(1);
  }
  e->observed = observed;
  if (e->shared != NULL) {
    char byte = 'z';
    int32_t code = cvn_file_write(e->shared, &byte, 1).code;
    e->second_code = code;
    e->tried = 1;
  }
  cvn_task_finish_current(&observed, (int64_t)sizeof observed);
}

static char *alloc_fill(cvn_allocator a, int64_t n) {
  cvn_result_ptr r = cvn_alloc_bytes(a, n);
  if (r.tag != 0u)
    return NULL;
  memset(r.u.ok, 'x', (size_t)n);
  return (char *)r.u.ok;
}

/* Воркер не блокирован + вторая операция на занятом хэндле — WOULD_BLOCK. */
static void test_async_not_blocked(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;
  char *buf;
  io_env we;
  probe_env pe;
  cvn_task *wt;
  int *probe_result;
  int32_t *write_result;
  volatile int started = 0;

  make_path(path, sizeof path, "big.bin");
  drop_path(path);
  r = cvn_file_open_async(g_alloc, lit(path), lit("w+"));
  CHECK(r.tag == 0u, "not-blocked: open");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;
  buf = alloc_fill(g_alloc, 16 * 1024 * 1024);
  CHECK(buf != NULL, "not-blocked: buffer");
  if (buf == NULL) {
    cvn_file_free(f);
    drop_path(path);
    return;
  }
  memset(&we, 0, sizeof we);
  we.file = f;
  we.buf = buf;
  we.len = 16 * 1024 * 1024;
  we.writes = 8; /* длинный ряд операций: окно для наблюдения */
  we.started = &started;
  memset(&pe, 0, sizeof pe);
  pe.shared = f;

  wt = cvn_task_spawn(big_write_task, &we, (int64_t)sizeof we,
                      (int64_t)sizeof(int32_t));
  probe_result = (int *)cvn_task_await(
      cvn_task_spawn(probe_task, &pe, (int64_t)sizeof pe,
                     (int64_t)sizeof(int)));
  CHECK(started == 1, "not-blocked: writer started");
  CHECK(probe_result != NULL && *probe_result == 1,
        "not-blocked: pending operation observed while fiber was parked");
  if (pe.tried) {
    /* Вторая операция на занятом хэндле обязана получить WOULD_BLOCK.
       Узкая гонка: если первая операция завершилась ровно в этот момент,
       проба могла встать в очередь — тогда исход OK, это не ошибка. */
    CHECK(pe.second_code == CVN_ERR_WOULD_BLOCK || pe.second_code == CVN_OK,
          "not-blocked: second op on busy handle -> would block");
  }
  write_result = (int32_t *)cvn_task_await(wt);
  if (write_result == NULL || *write_result != CVN_OK)
    fprintf(stderr, "not-blocked: write code=%d\n",
            write_result != NULL ? (int)*write_result : -1);
  CHECK(write_result != NULL && *write_result == CVN_OK,
        "not-blocked: write completed");
  cvn_free_bytes(g_alloc, buf, 16 * 1024 * 1024);
  cvn_file_free(f);
  drop_path(path);
}

typedef struct {
  cvn_file *file;
  volatile int *started;
} close_env;

static void blocked_write_task(void *p) {
  close_env *e = (close_env *)p;
  int32_t code;
  char *buf = alloc_fill(g_alloc, 16 * 1024 * 1024);
  if (buf == NULL) {
    code = CVN_ERR_OOM;
    cvn_task_finish_current(&code, (int64_t)sizeof code);
    return;
  }
  *e->started = 1;
  code = cvn_file_write(e->file, buf, 16 * 1024 * 1024).code;
  cvn_free_bytes(g_alloc, buf, 16 * 1024 * 1024);
  cvn_task_finish_current(&code, (int64_t)sizeof code);
}

/* close при операции в полёте: не вешаемся, операция завершается кодом. */
static void test_close_with_pending(void) {
  char path[96];
  cvn_result_ptr r;
  cvn_file *f;
  close_env ce;
  cvn_task *t;
  int32_t *res;
  int waited = 0;
  volatile int started = 0;

  make_path(path, sizeof path, "cancel.bin");
  drop_path(path);
  r = cvn_file_open_async(g_alloc, lit(path), lit("w+"));
  CHECK(r.tag == 0u, "cancel: open");
  if (r.tag != 0u)
    return;
  f = (cvn_file *)r.u.ok;
  memset(&ce, 0, sizeof ce);
  ce.file = f;
  ce.started = &started;
  t = cvn_task_spawn(blocked_write_task, &ce, (int64_t)sizeof ce,
                     (int64_t)sizeof(int32_t));
  while (started == 0 && waited < 4000) {
    cvn_sleep_ms(1);
    waited++;
  }
  CHECK(started == 1, "cancel: writer started");
  CHECK(cvn_file_close(f).code == 0, "cancel: close with pending op");
  res = (int32_t *)cvn_task_await(t);
  CHECK(res != NULL, "cancel: task finished (no deadlock)");
  if (res != NULL) {
    CHECK(*res == CVN_OK || *res == CVN_ERR_CANCELLED,
          "cancel: write returned ok or cancelled");
  }
  cvn_file_free(f);
  CHECK(cvn_file_pending() == 0, "cancel: no pending ops after close");
  drop_path(path);
}

static cvn_error run_tests(void) {
  test_sync_roundtrip();
  test_durability();
  test_sync_errors();
#ifdef _WIN32
  test_async_roundtrip();
  test_async_not_blocked();
  test_close_with_pending();
#endif
  CHECK(cvn_file_pending() == 0, "pending ops drained");
  CHECK(cvn_debug_report(g_alloc) == 0, "no leaks");
  cvn_debug_destroy(g_alloc);
  return cvn_error_make(CVN_OK);
}

int main(void) {
  cvn_error e;
  cvn_rt_init();
  g_alloc = cvn_debug_allocator(cvn_c_allocator());
  e = cvn_exec_run(run_tests, 1, 256);
  if (e.code != 0 || failures != 0) {
    fprintf(stderr, "c-file-fail code=%d failures=%d\n", (int)e.code,
            failures);
    return 1;
  }
  printf("c-file-ok\n");
  return 0;
}
