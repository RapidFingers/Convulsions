/* C-юнит регулярных выражений: синтаксис, поиск, группы, лимиты, память. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_regex.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

static int failures = 0;
static cvn_allocator g_alloc;
static cvn_allocator g_debug;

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

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

/* Ищет pattern в text с позиции from; сверяет смещения. */
static void expect_search(const char *pattern, const char *text, int64_t from,
                          int want_ok, int64_t want_start, int64_t want_end) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(pattern));
  if (r.tag != 0u) {
    fprintf(stderr, "FAIL: compile '%s' code=%d payload=%llu\n", pattern,
            (int)r.u.err.code, (unsigned long long)r.u.err.payload);
    failures++;
    return;
  }
  {
    int ok = cvn_regex_search(r.u.ok, lit(text), from) ? 1 : 0;
    if (ok != want_ok) {
      fprintf(stderr, "FAIL: '%s' in '%s' from %lld: match=%d want=%d\n",
              pattern, text, (long long)from, ok, want_ok);
      failures++;
    } else if (ok) {
      int64_t s = cvn_regex_start(r.u.ok);
      int64_t e = cvn_regex_end(r.u.ok);
      if (s != want_start || e != want_end) {
        fprintf(stderr,
                "FAIL: '%s' in '%s': span %lld..%lld want %lld..%lld\n",
                pattern, text, (long long)s, (long long)e,
                (long long)want_start, (long long)want_end);
        failures++;
      }
    }
  }
  cvn_regex_free(r.u.ok);
}

static void expect_matches(const char *pattern, const char *text, int want) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(pattern));
  if (r.tag != 0u) {
    failures++;
    return;
  }
  if ((cvn_regex_matches(r.u.ok, lit(text)) ? 1 : 0) != want) {
    fprintf(stderr, "FAIL: full match '%s' on '%s' want %d\n", pattern, text,
            want);
    failures++;
  }
  cvn_regex_free(r.u.ok);
}

static void expect_group(const char *pattern, const char *text, int64_t i,
                         int64_t want_start, int64_t want_end) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(pattern));
  if (r.tag != 0u) {
    failures++;
    return;
  }
  if (!cvn_regex_search(r.u.ok, lit(text), 0)) {
    fprintf(stderr, "FAIL: group: '%s' no match in '%s'\n", pattern, text);
    failures++;
  } else {
    int64_t s = cvn_regex_group_start(r.u.ok, i);
    int64_t e = cvn_regex_group_end(r.u.ok, i);
    if (s != want_start || e != want_end) {
      fprintf(stderr,
              "FAIL: group %lld of '%s' in '%s': %lld..%lld want %lld..%lld\n",
              (long long)i, pattern, text, (long long)s, (long long)e,
              (long long)want_start, (long long)want_end);
      failures++;
    }
  }
  cvn_regex_free(r.u.ok);
}

static void expect_error(const char *pattern, int64_t want_pos) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(pattern));
  if (r.tag == 0u) {
    fprintf(stderr, "FAIL: '%s' должен был не скомпилироваться\n", pattern);
    failures++;
    cvn_regex_free(r.u.ok);
    return;
  }
  if (r.u.err.code != CVN_ERR_INVALID) {
    fprintf(stderr, "FAIL: '%s': код %d, ожидался INVALID\n", pattern,
            (int)r.u.err.code);
    failures++;
  }
  {
    int64_t pos = cvn_regex_error_at(g_alloc, lit(pattern));
    if (pos != want_pos) {
      fprintf(stderr, "FAIL: '%s': error_at=%lld want %lld\n", pattern,
              (long long)pos, (long long)want_pos);
      failures++;
    }
  }
}

static void expect_text(const char *pattern, const char *text, int64_t group,
                        const char *want) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(pattern));
  if (r.tag != 0u) {
    failures++;
    return;
  }
  if (!cvn_regex_search(r.u.ok, lit(text), 0)) {
    failures++;
    cvn_regex_free(r.u.ok);
    return;
  }
  {
    cvn_result_string t = group < 0
                               ? cvn_regex_text(g_alloc, r.u.ok, lit(text))
                               : cvn_regex_group_text(g_alloc, r.u.ok,
                                                      lit(text), group);
    if (t.tag != 0u) {
      fprintf(stderr, "FAIL: text '%s': ошибка копии\n", pattern);
      failures++;
    } else {
      if (t.u.ok.len != (int64_t)strlen(want) ||
          memcmp(t.u.ok.ptr, want, (size_t)t.u.ok.len) != 0) {
        fprintf(stderr, "FAIL: text '%s' в '%s': '%.*s' want '%s'\n", pattern,
                text, (int)t.u.ok.len, t.u.ok.ptr, want);
        failures++;
      }
      cvn_str_destroy(&t.u.ok);
    }
  }
  cvn_regex_free(r.u.ok);
}

/* --------------------------------------------------------------- сценарии --- */

static void test_literals_and_anchors(void) {
  expect_search("abc", "xabcy", 0, 1, 1, 4);
  expect_search("abc", "xxabc", 2, 1, 2, 5);
  expect_search("^abc", "abc", 0, 1, 0, 3);
  expect_search("^abc", "xabc", 0, 0, 0, 0);
  expect_search("^abc", "xxabc", 2, 0, 0, 0);
  expect_search("abc$", "xabc", 0, 1, 1, 4);
  expect_search("abc$", "abcx", 0, 0, 0, 0);
  expect_search("a.c", "abc", 0, 1, 0, 3);
  expect_search("a.c", "a\nc", 0, 0, 0, 0);
  expect_search("a.c", "xxa.c", 0, 1, 2, 5);
  expect_search("a", "aaa", 2, 1, 2, 3);
  expect_search("a", "aaa", 4, 0, 0, 0);
  expect_search("a", "aaa", -1, 0, 0, 0);
  expect_matches("abc", "abc", 1);
  expect_matches("abc", "xabc", 0);
  expect_matches("a.c", "abc", 1);
  expect_matches("a*", "", 1);
}

static void test_classes(void) {
  expect_search("[a-c]+", "xxabcz", 0, 1, 2, 5);
  expect_search("[^a-c]+", "abcxyz", 0, 1, 3, 6);
  expect_search("\\d+", "ab123cd", 0, 1, 2, 5);
  expect_search("\\w+", "  ab_1 ", 0, 1, 2, 6);
  expect_search("\\s+", "a \t b", 0, 1, 1, 4);
  expect_search("\\]x", "]x", 0, 1, 0, 2);
  expect_search("[\\]]", "x]y", 0, 1, 1, 2);
  expect_search("[a\\-c]+", "a-c", 0, 1, 0, 3);
  expect_search("[0-9a-fA-F]+", "zzBEEFzz", 0, 1, 2, 6);
  expect_search("[\\d]+", "ab42", 0, 1, 2, 4);
  expect_search("[^\\d]", "12x", 0, 1, 2, 3);
  expect_search("\\bcat\\b", "a cat.", 0, 1, 2, 5);
  expect_search("\\bcat\\b", "scatter", 0, 0, 0, 0);
  expect_search("\\Bcat\\B", "scatter", 0, 1, 1, 4);
  expect_search("\\Bcat", " cat", 0, 0, 0, 0);
}

static void test_quantifiers(void) {
  expect_search("ab*c", "ac", 0, 1, 0, 2);
  expect_search("ab*c", "abbbc", 0, 1, 0, 5);
  expect_search("ab+c", "ac", 0, 0, 0, 0);
  expect_search("ab+c", "abbc", 0, 1, 0, 4);
  expect_search("ab?c", "ac", 0, 1, 0, 2);
  expect_search("ab?c", "abc", 0, 1, 0, 3);
  expect_search("a{2}", "xaax", 0, 1, 1, 3);
  expect_search("a{2}", "xa", 0, 0, 0, 0);
  expect_search("a{1,3}", "aaaa", 0, 1, 0, 3);
  expect_search("a{2,}", "aaaa", 0, 1, 0, 4);
  expect_search("a{0,2}b", "aaab", 0, 1, 1, 4);
  expect_search("a+?", "aaa", 0, 1, 0, 1);
  expect_search("a*?", "aaa", 0, 1, 0, 0);
  expect_search("a{1,3}?", "aaaa", 0, 1, 0, 1);
  expect_search("(?:ab)+", "abab", 0, 1, 0, 4);
  expect_search("a|ab", "ab", 0, 1, 0, 1);
  expect_search("ab|a", "ab", 0, 1, 0, 2);
}

static void test_groups(void) {
  expect_group("([a-z]+)=([0-9]+)", "key=42;", 0, 0, 6);
  expect_group("([a-z]+)=([0-9]+)", "key=42;", 1, 0, 3);
  expect_group("([a-z]+)=([0-9]+)", "key=42;", 2, 4, 6);
  expect_group("a(b)?c", "ac", 1, -1, -1);
  expect_group("a(b)?c", "abc", 1, 1, 2);
  expect_group("((a)(b))", "ab", 1, 0, 2);
  expect_group("((a)(b))", "ab", 2, 0, 1);
  expect_group("((a)(b))", "ab", 3, 1, 2);
  expect_group("(?:ab)(c)", "abc", 1, 2, 3);
  {
    cvn_result_ptr r = cvn_regex_compile(g_alloc, lit("(?:ab)(c)"));
    if (r.tag == 0u) {
      CHECK(cvn_regex_group_count(r.u.ok) == 1, "groups: count with (?:)");
      cvn_regex_free(r.u.ok);
    }
  }
  expect_text("([a-z]+)=([0-9]+)", "key=42;", -1, "key=42");
  expect_text("([a-z]+)=([0-9]+)", "key=42;", 1, "key");
  expect_text("([a-z]+)=([0-9]+)", "key=42;", 2, "42");
  expect_text("a(b)?c", "ac", 1, "");
}

static void test_edges(void) {
  expect_search("", "abc", 0, 1, 0, 0);
  expect_search("", "abc", 2, 1, 2, 2);
  expect_search("a*", "", 0, 1, 0, 0);
  expect_search("", "", 0, 1, 0, 0);
  expect_search("x", "", 0, 0, 0, 0);
  expect_matches("", "", 1);
  expect_matches("a*", "", 1);
}

static void test_linearity(void) {
  size_t n = 20000;
  char *text = (char *)malloc(n + 1);
  int64_t t0;
  int64_t elapsed;
  int i;

  if (text == NULL) {
    failures++;
    return;
  }
  memset(text, 'a', n);
  text[n] = '\0';
  {
    const char *patterns[2] = {"(a*)*b", "(a|a)*b"};
    for (i = 0; i < 2; i++) {
      cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(patterns[i]));
      CHECK(r.tag == 0u, "linearity: compile");
      if (r.tag != 0u)
        continue;
      t0 = now_ms();
      CHECK(!cvn_regex_search(r.u.ok, lit(text), 0), "linearity: no match");
      elapsed = now_ms() - t0;
      if (elapsed > 2000) {
        fprintf(stderr, "FAIL: '%s' on %zu байт занял %lld мс\n", patterns[i],
                n, (long long)elapsed);
        failures++;
      }
      cvn_regex_free(r.u.ok);
    }
  }
  free(text);
}

static void test_errors(void) {
  expect_error("(", 0);
  expect_error("a(", 1);
  expect_error("[", 0);
  expect_error("a[", 1);
  expect_error("*a", 0);
  expect_error("a**", 2);
  expect_error("\\q", 1);
  expect_error("(?=x)", 0);
  expect_error("[z-a]", 3);
  expect_error("a{2,1}", 1);
  expect_error("a{1001}", 1);
  expect_error("\\x4", 2);
  /* 9 захватывающих групп при лимите 8 */
  expect_error("()()()()()()()()()", 16);
  /* вложенность больше лимита */
  {
    char deep[256];
    size_t i;
    int64_t at = 0;
    for (i = 0; i < 70; i++)
      deep[i] = '(';
    for (i = 70; i < 140; i++)
      deep[i] = 'a';
    for (i = 140; i < 210; i++)
      deep[i] = ')';
    deep[210] = '\0';
    at = cvn_regex_error_at(g_alloc, lit(deep));
    CHECK(at >= 0, "errors: deep nesting rejected");
  }
  /* слишком длинный шаблон */
  {
    char *big = (char *)malloc(5000);
    if (big != NULL) {
      memset(big, 'a', 4999);
      big[4999] = '\0';
      {
        cvn_result_ptr r = cvn_regex_compile(g_alloc, lit(big));
        CHECK(r.tag == 1u && r.u.err.code == CVN_ERR_INVALID,
              "errors: pattern too long");
        if (r.tag == 0u)
          cvn_regex_free(r.u.ok);
      }
      CHECK(cvn_regex_error_at(g_alloc, lit(big)) == -2,
            "errors: error_at for oversize pattern");
      free(big);
    }
  }
}

/* Повторные поиски на одном Regex: состояние не должно «залипать». */
static void test_repeated_search(void) {
  cvn_result_ptr r = cvn_regex_compile(g_alloc, lit("\\d+"));
  const int64_t want_s[3] = {1, 3, 6};
  const int64_t want_e[3] = {2, 5, 9};
  int64_t from = 0;
  int count = 0;

  CHECK(r.tag == 0u, "repeated: compile");
  if (r.tag != 0u)
    return;
  while (cvn_regex_search(r.u.ok, lit("a1b22c333"), from)) {
    if (count < 3) {
      CHECK(cvn_regex_start(r.u.ok) == want_s[count], "repeated: start");
      CHECK(cvn_regex_end(r.u.ok) == want_e[count], "repeated: end");
    }
    count++;
    from = cvn_regex_end(r.u.ok);
    if (from >= 9)
      break;
  }
  CHECK(count == 3, "repeated: found all numbers");
  CHECK(cvn_regex_matches(r.u.ok, lit("123")), "repeated: full match");
  CHECK(!cvn_regex_matches(r.u.ok, lit("a1")), "repeated: full no-match");
  CHECK(cvn_regex_matches(r.u.ok, lit("42")), "repeated: full match again");
  cvn_regex_free(r.u.ok);
}

static void test_memory(void) {
  int i;
  for (i = 0; i < 1000; i++) {
    cvn_result_ptr r =
        cvn_regex_compile(g_debug, lit("([a-z]+)@([a-z]+)\\.com"));
    CHECK(r.tag == 0u, "memory: compile");
    if (r.tag != 0u)
      continue;
    CHECK(cvn_regex_search(r.u.ok, lit("mail: user@example.com"), 0),
          "memory: search");
    CHECK(cvn_regex_group_end(r.u.ok, 2) == 18, "memory: group span");
    cvn_regex_free(r.u.ok);
  }
  CHECK(cvn_debug_report(g_debug) == 0, "memory: no leaks");
}

int main(void) {
  cvn_rt_init();
  g_alloc = cvn_c_allocator();
  g_debug = cvn_debug_allocator(cvn_c_allocator());
  test_literals_and_anchors();
  test_classes();
  test_quantifiers();
  test_groups();
  test_edges();
  test_linearity();
  test_errors();
  test_repeated_search();
  test_memory();
  cvn_debug_destroy(g_debug);
  if (failures != 0) {
    fprintf(stderr, "c-regex-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-regex-ok\n");
  return 0;
}
