/* C-юнит аргументов: argv в UTF-8, заимствованные строки, подстроки. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_args.h"
#include "cvnrt_args_internal.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static int same(cvn_string s, const char *want) {
  size_t n = strlen(want);
  if (s.len != (int64_t)n)
    return 0;
  if (n == 0)
    return 1;
  return s.ptr != NULL && memcmp(s.ptr, want, n) == 0;
}

/* Синтетический argv: кодировка не зависит от ОС. */
static void test_basic(void) {
  char *argv[5];
  argv[0] = (char *)"prog.exe";
  argv[1] = (char *)"--out=file.txt";
  argv[2] = (char *)"\xd0\xbf\xd1\x80\xd0\xb8"; /* "при" в UTF-8 */
  argv[3] = (char *)"";
  argv[4] = (char *)"-v";
  CHECK(cvn_args_test_init(5, argv), "args: init from argv");

  CHECK(cvn_args_count() == 4, "args: count excludes program name");
  CHECK(same(cvn_args_prog(), "prog.exe"), "args: program name");
  CHECK(same(cvn_args_at(0), "--out=file.txt"), "args: first argument");
  CHECK(same(cvn_args_at(1), "\xd0\xbf\xd1\x80\xd0\xb8"),
        "args: utf-8 bytes preserved");
  CHECK(cvn_args_at(1).len == 6, "args: utf-8 length in bytes");
  CHECK(same(cvn_args_at(2), ""), "args: empty argument");
  CHECK(same(cvn_args_at(3), "-v"), "args: last argument");
  CHECK(same(cvn_args_at(4), ""), "args: out of range is empty");
  CHECK(same(cvn_args_at(-1), ""), "args: negative index is empty");
}

/* Заимствованные строки: destroy не освобождает чужую память. */
static void test_borrowed(void) {
  cvn_string s = cvn_args_at(0);
  CHECK(s.alloc.vtable == NULL, "args: borrowed string has no allocator");
  cvn_str_destroy(&s);
  CHECK(same(cvn_args_at(0), "--out=file.txt"),
        "args: destroy of borrowed string is a no-op");
  cvn_str_destroy(&s);
  CHECK(same(cvn_args_at(0), "--out=file.txt"), "args: destroy is idempotent");
}

static void test_slice(void) {
  cvn_allocator a = cvn_c_allocator();
  cvn_string src = cvn_args_at(0); /* "--out=file.txt" */
  cvn_result_string r;

  r = cvn_args_slice(a, src, 6, 8);
  CHECK(r.tag == 0u, "slice: ok");
  if (r.tag == 0u) {
    CHECK(same(r.u.ok, "file.txt"), "slice: value");
    cvn_str_destroy(&r.u.ok);
  }
  r = cvn_args_slice(a, src, 0, 0);
  CHECK(r.tag == 0u && r.u.ok.len == 0, "slice: empty range");
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);

  r = cvn_args_slice(a, src, 10, 100);
  CHECK(r.tag != 0u && r.u.err.code == CVN_ERR_INVALID, "slice: overflow");
  r = cvn_args_slice(a, src, -1, 2);
  CHECK(r.tag != 0u && r.u.err.code == CVN_ERR_INVALID, "slice: negative");
}

/* Повторная инициализация не ломает ранее выданные данные. */
static void test_reinit(void) {
  char *argv[3];
  argv[0] = (char *)"other";
  argv[1] = (char *)"x";
  argv[2] = (char *)"y";
  CHECK(cvn_args_test_init(3, argv), "reinit: init from argv");
  CHECK(cvn_args_count() == 2, "reinit: count");
  CHECK(same(cvn_args_prog(), "other"), "reinit: program name");
  CHECK(same(cvn_args_at(0), "x"), "reinit: first argument");
}

int main(void) {
  test_basic();
  test_borrowed();
  test_slice();
  test_reinit();
  if (failures != 0) {
    fprintf(stderr, "c-args-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-args-ok\n");
  return 0;
}
