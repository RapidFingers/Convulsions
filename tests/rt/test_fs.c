/* C-юнит файловой системы: каталоги, обход, метаданные, move/remove,
 * path-хелперы, UTF-8 и отсутствие утечек.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_fs.h"
#include "cvnrt_file.h"

#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <process.h>
#include <windows.h>
#else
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

static cvn_allocator g_alloc;

static cvn_string lit(const char *s) {
  cvn_string r;
  memset(&r, 0, sizeof r);
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  return r;
}

static void make_root(char *buf, size_t cap) {
#ifdef _WIN32
  unsigned pid = (unsigned)_getpid();
#else
  unsigned pid = (unsigned)getpid();
#endif
  (void)snprintf(buf, cap, "cvn_fs_test_%u", pid);
}

static int stat_ok(const char *path) {
  cvn_result_i64 r = cvn_fs_stat_kind(lit(path), true);
  return r.tag == 0u;
}

#ifndef _WIN32
static int64_t stat_kind(const char *path, int follow) {
  cvn_result_i64 r = cvn_fs_stat_kind(lit(path), follow != 0);
  return r.tag == 0u ? r.u.ok : -1;
}
#endif

static cvn_string join(const char *a, const char *b) {
  cvn_result_string r = cvn_fs_path_join(g_alloc, lit(a), lit(b));
  if (r.tag != 0u) {
    cvn_string e;
    memset(&e, 0, sizeof e);
    return e;
  }
  return r.u.ok;
}

static int write_file(const char *path, const char *text) {
  cvn_result_ptr r = cvn_file_open(g_alloc, lit(path), lit("w+"));
  void *f;
  cvn_error e;
  if (r.tag != 0u)
    return 0;
  f = r.u.ok;
  e = cvn_file_write(f, (void *)text, (int64_t)strlen(text));
  (void)cvn_file_close(f);
  cvn_file_free(f);
  return e.code == 0;
}

static void drop_tree(const char *path) {
  cvn_result_ptr r = cvn_fs_dir_open(g_alloc, lit(path));
  if (r.tag == 0u) {
    void *d = r.u.ok;
    for (;;) {
      cvn_result_string n = cvn_fs_dir_next(d);
      if (n.tag != 0u)
        break;
      {
        cvn_result_string p = cvn_fs_path_join(g_alloc, lit(path), n.u.ok);
        if (p.tag == 0u) {
          drop_tree(p.u.ok.ptr);
          cvn_str_destroy(&p.u.ok);
        }
      }
      cvn_str_destroy(&n.u.ok);
    }
    cvn_fs_dir_free(d);
  }
  (void)cvn_fs_rmdir(lit(path));
  (void)cvn_fs_remove(lit(path));
}

static void test_mkdir_and_list(void) {
  char root[128];
  cvn_string sub;
  cvn_result_ptr r;
  cvn_result_i64 k;
  void *d;

  make_root(root, sizeof root);
  drop_tree(root);
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "mkdir root");
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "mkdir root idempotent");
  CHECK(cvn_fs_mkdir(lit(root), false).code == CVN_ERR_IO,
        "mkdir existing -> io");

  sub = join(root, "sub");
  CHECK(cvn_fs_mkdir(sub, true).code == 0, "mkdir sub");
  cvn_str_destroy(&sub);
  sub = join(root, "empty");
  CHECK(cvn_fs_mkdir(sub, true).code == 0, "mkdir empty");
  cvn_str_destroy(&sub);

  {
    cvn_string p = join(root, "a.txt");
    CHECK(write_file(p.ptr, "abc"), "write a.txt");
    cvn_str_destroy(&p);
  }
  {
    cvn_string p = join(root, "sub/b.txt");
    CHECK(write_file(p.ptr, "b"), "write sub/b.txt");
    cvn_str_destroy(&p);
  }

  d = NULL;
  r = cvn_fs_dir_open(g_alloc, lit(root));
  CHECK(r.tag == 0u, "dir open root");
  if (r.tag == 0u) {
    d = r.u.ok;
    CHECK(cvn_fs_dir_count(d) == 3, "dir count root");
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 0u && n.u.ok.len == 5 &&
                memcmp(n.u.ok.ptr, "a.txt", 5) == 0,
            "first entry a.txt");
      CHECK(cvn_fs_dir_kind(d) == 1, "a.txt kind file");
      CHECK(cvn_fs_dir_size(d) == 3, "a.txt size");
      if (n.tag == 0u)
        cvn_str_destroy(&n.u.ok);
    }
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 0u && n.u.ok.len == 5 &&
                memcmp(n.u.ok.ptr, "empty", 5) == 0,
            "second entry empty");
      CHECK(cvn_fs_dir_kind(d) == 2, "empty kind dir");
      CHECK(cvn_fs_dir_size(d) == 0, "empty size");
      if (n.tag == 0u)
        cvn_str_destroy(&n.u.ok);
    }
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 0u && n.u.ok.len == 3 &&
                memcmp(n.u.ok.ptr, "sub", 3) == 0,
            "third entry sub");
      CHECK(cvn_fs_dir_kind(d) == 2, "sub kind dir");
      if (n.tag == 0u)
        cvn_str_destroy(&n.u.ok);
    }
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 1u && n.u.err.code == CVN_ERR_EOF, "dir eof");
    }
    cvn_fs_dir_free(d);
  }

  /* Пустой каталог: не ошибка, count 0, сразу Eof. */
  sub = join(root, "empty");
  r = cvn_fs_dir_open(g_alloc, sub);
  CHECK(r.tag == 0u, "dir open empty");
  if (r.tag == 0u) {
    d = r.u.ok;
    CHECK(cvn_fs_dir_count(d) == 0, "empty count 0");
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 1u && n.u.err.code == CVN_ERR_EOF, "empty eof");
    }
    cvn_fs_dir_free(d);
  }
  cvn_str_destroy(&sub);

  k = cvn_fs_stat_kind(lit(root), true);
  CHECK(k.tag == 0u && k.u.ok == 2, "stat root dir");
  {
    cvn_string p = join(root, "a.txt");
    k = cvn_fs_stat_kind(p, true);
    CHECK(k.tag == 0u && k.u.ok == 1, "stat a.txt file");
    k = cvn_fs_stat_size(p, true);
    CHECK(k.tag == 0u && k.u.ok == 3, "stat a.txt size");
    k = cvn_fs_stat_mtime(p, true);
    CHECK(k.tag == 0u && k.u.ok >= 0, "stat a.txt mtime");
    cvn_str_destroy(&p);
  }

  drop_tree(root);
  CHECK(!stat_ok(root), "root removed");
}

static void test_paths(void) {
  cvn_result_string r;
  cvn_string j;
  cvn_string b;

  r = cvn_fs_path_join(g_alloc, lit(""), lit("x"));
  CHECK(r.tag == 0u && r.u.ok.len == 1 && r.u.ok.ptr[0] == 'x',
        "join empty base");
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);

  r = cvn_fs_path_join(g_alloc, lit("a/"), lit(""));
  CHECK(r.tag == 0u && r.u.ok.len == 2 && memcmp(r.u.ok.ptr, "a/", 2) == 0,
        "join empty name");
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);

  j = join("a", "b");
#ifdef _WIN32
  CHECK(j.len == 3 && memcmp(j.ptr, "a\\b", 3) == 0, "join backslash");
#else
  CHECK(j.len == 3 && memcmp(j.ptr, "a/b", 3) == 0, "join slash");
#endif
  r = cvn_fs_path_base(g_alloc, j);
  CHECK(r.tag == 0u && r.u.ok.len == 1 && r.u.ok.ptr[0] == 'b',
        "base of joined");
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);
  cvn_str_destroy(&j);

#ifdef _WIN32
  b = lit("C:\\");
  r = cvn_fs_path_base(g_alloc, b);
  CHECK(r.tag == 0u && r.u.ok.len == 0, "base drive root empty");
#else
  b = lit("/");
  r = cvn_fs_path_base(g_alloc, b);
  CHECK(r.tag == 0u && r.u.ok.len == 0, "base root empty");
#endif
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);
}

static void test_move_remove(void) {
  char root[128];
  cvn_string a;
  cvn_string b;
  cvn_string sub;

  make_root(root, sizeof root);
  drop_tree(root);
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "move: mkdir root");

  a = join(root, "a.txt");
  b = join(root, "b.txt");
  sub = join(root, "sub");
  CHECK(write_file(a.ptr, "abc"), "move: write a");
  CHECK(cvn_fs_mkdir(sub, true).code == 0, "move: mkdir sub");

  CHECK(cvn_fs_move(a, b).code == 0, "move a -> b");
  CHECK(!stat_ok(a.ptr), "move: old gone");
  CHECK(stat_ok(b.ptr), "move: new exists");

  CHECK(cvn_fs_move(a, b).code == CVN_ERR_IO, "move missing src -> io");
  CHECK(write_file(a.ptr, "z"), "move: recreate a");
  CHECK(cvn_fs_move(a, b).code == CVN_ERR_IO, "move dst exists -> io");

  CHECK(cvn_fs_remove(b).code == 0, "remove b");
  CHECK(cvn_fs_remove(b).code == CVN_ERR_IO, "remove missing -> io");
  CHECK(cvn_fs_remove(sub).code == CVN_ERR_IO, "remove dir -> io");

  CHECK(cvn_fs_rmdir(sub).code == 0, "rmdir empty sub");
  CHECK(cvn_fs_rmdir(sub).code == CVN_ERR_IO, "rmdir missing -> io");

  {
    cvn_string p = join(root, "sub2/nested");
    CHECK(cvn_fs_mkdir(p, true).code == 0, "mkdir nested");
    cvn_str_destroy(&p);
  }
  {
    cvn_string p = join(root, "sub2");
    CHECK(cvn_fs_rmdir(p).code == CVN_ERR_IO, "rmdir non-empty -> io");
    cvn_str_destroy(&p);
  }
  {
    cvn_string p = join(root, "sub2/nested");
    CHECK(cvn_fs_rmdir(p).code == 0, "rmdir nested");
    cvn_str_destroy(&p);
  }
  {
    cvn_string p = join(root, "sub2");
    CHECK(cvn_fs_rmdir(p).code == 0, "rmdir sub2");
    cvn_str_destroy(&p);
  }
  CHECK(cvn_fs_rmdir(lit("")).code == CVN_ERR_INVALID, "rmdir empty path");

  {
    cvn_string d1 = join(root, "dir1");
    cvn_string d2 = join(root, "dir2");
    CHECK(cvn_fs_mkdir(d1, true).code == 0, "move dir: mkdir");
    CHECK(cvn_fs_move(d1, d2).code == 0, "move dir: rename");
    CHECK(!stat_ok(d1.ptr), "move dir: old gone");
    CHECK(stat_ok(d2.ptr), "move dir: new exists");
    CHECK(cvn_fs_rmdir(d2).code == 0, "move dir: rmdir");
    cvn_str_destroy(&d1);
    cvn_str_destroy(&d2);
  }

  cvn_str_destroy(&a);
  cvn_str_destroy(&b);
  cvn_str_destroy(&sub);
  drop_tree(root);
}

static void test_utf8(void) {
  char root[128];
  cvn_string p;
  cvn_result_ptr r;
  void *d;

  make_root(root, sizeof root);
  drop_tree(root);
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "utf8: mkdir root");

  p = join(root, "тест.txt");
  CHECK(write_file(p.ptr, "utf8"), "utf8: write file");
  {
    cvn_result_i64 k = cvn_fs_stat_kind(p, true);
    CHECK(k.tag == 0u && k.u.ok == 1, "utf8: stat file");
  }
  {
    cvn_string nested = join(root, "ютф/вложенный");
    cvn_string fn = join(nested.ptr, "файл.txt");
    CHECK(cvn_fs_mkdir(nested, true).code == 0, "utf8: nested mkdir");
    CHECK(write_file(fn.ptr, "nested"), "utf8: nested write");
    CHECK(stat_ok(fn.ptr), "utf8: nested stat");
    cvn_str_destroy(&fn);
    cvn_str_destroy(&nested);
  }
  r = cvn_fs_dir_open(g_alloc, lit(root));
  CHECK(r.tag == 0u, "utf8: dir open");
  if (r.tag == 0u) {
    d = r.u.ok;
    CHECK(cvn_fs_dir_count(d) == 2, "utf8: count");
    {
      cvn_result_string n = cvn_fs_dir_next(d);
      CHECK(n.tag == 0u && n.u.ok.len == (int64_t)strlen("тест.txt") &&
                memcmp(n.u.ok.ptr, "тест.txt", (size_t)n.u.ok.len) == 0,
            "utf8: name");
      if (n.tag == 0u)
        cvn_str_destroy(&n.u.ok);
    }
    cvn_fs_dir_free(d);
  }
  CHECK(cvn_fs_remove(p).code == 0, "utf8: remove file");
  cvn_str_destroy(&p);
  drop_tree(root);
}

static void test_readonly(void) {
#ifdef _WIN32
  char root[128];
  cvn_string p;
  wchar_t wpath[512];
  DWORD attrs;
  int n;

  make_root(root, sizeof root);
  drop_tree(root);
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "ro: mkdir root");
  p = join(root, "ro.txt");
  CHECK(write_file(p.ptr, "x"), "ro: write");
  n = MultiByteToWideChar(CP_UTF8, 0, p.ptr, (int)p.len, wpath, 511);
  if (n > 0) {
    wpath[n] = L'\0';
    attrs = GetFileAttributesW(wpath);
    if (attrs != INVALID_FILE_ATTRIBUTES) {
      (void)SetFileAttributesW(wpath, attrs | FILE_ATTRIBUTE_READONLY);
      CHECK(cvn_fs_remove(p).code == 0, "ro: remove read-only");
      CHECK(!stat_ok(p.ptr), "ro: gone");
    }
  }
  cvn_str_destroy(&p);
  drop_tree(root);
#endif
}

static void test_symlink(void) {
#ifndef _WIN32
  char root[128];
  cvn_string link;
  cvn_string target;

  make_root(root, sizeof root);
  drop_tree(root);
  CHECK(cvn_fs_mkdir(lit(root), true).code == 0, "link: mkdir root");
  target = join(root, "target.txt");
  link = join(root, "link.txt");
  CHECK(write_file(target.ptr, "t"), "link: write target");
  if (symlink("target.txt", link.ptr) == 0) {
    CHECK(stat_kind(link.ptr, 0) == 3, "link: lstat link");
    CHECK(stat_kind(link.ptr, 1) == 1, "link: stat follows");
    CHECK(cvn_fs_remove(link).code == 0, "link: remove link");
    CHECK(stat_ok(target.ptr), "link: target remains");
  }
  cvn_str_destroy(&link);
  cvn_str_destroy(&target);
  drop_tree(root);
#endif
}

static cvn_error run_tests(void) {
  test_mkdir_and_list();
  test_paths();
  test_move_remove();
  test_utf8();
  test_readonly();
  test_symlink();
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
    fprintf(stderr, "c-fs-fail code=%d failures=%d\n", (int)e.code, failures);
    return 1;
  }
  printf("c-fs-ok\n");
  return 0;
}
