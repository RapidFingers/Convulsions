/* Аргументы командной строки: argv в UTF-8, заимствованные строки.
 *
 * Память под массив — malloc: он живёт до выхода и освобождается по atexit,
 * поэтому не попадает в отчёт debug-аллокатора и не требует allocator-а
 * у вызывающего. Строки, которые отдаёт cvn_args_*, заимствованы: их
 * `alloc` нулевой, а `cvn_str_destroy` на них — no-op.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_args.h"
#include "cvnrt_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <shellapi.h>
#endif

/* Копия argv, которой владеет рантайм: pointer-ы в один блок + длины. */
static char **g_args = NULL;   /* [0] — имя программы */
static int64_t *g_lens = NULL; /* длины без завершающего нуля */
static int64_t g_count = 0;    /* включая argv[0] */
static char *g_block = NULL;   /* сам буфер со строками */
static int g_ready = 0;

static void args_release(void) {
  free(g_args);
  free(g_lens);
  free(g_block);
  g_args = NULL;
  g_lens = NULL;
  g_block = NULL;
  g_count = 0;
  g_ready = 0;
}

/* Записывает копии строк: n строк, lengths[i] — длина без '\0'. */
static int args_store(const char *const *src, const int64_t *lengths,
                      int64_t n) {
  size_t total = 0;
  int64_t i;
  char *p;
  args_release();
  if (n <= 0)
    return 0;
  for (i = 0; i < n; i++) {
    if (lengths[i] < 0)
      return 0;
    total += (size_t)lengths[i] + 1u;
  }
  g_block = (char *)malloc(total);
  g_args = (char **)malloc((size_t)n * sizeof *g_args);
  g_lens = (int64_t *)malloc((size_t)n * sizeof *g_lens);
  if (g_block == NULL || g_args == NULL || g_lens == NULL) {
    args_release();
    return 0;
  }
  p = g_block;
  for (i = 0; i < n; i++) {
    if (lengths[i] > 0)
      memcpy(p, src[i], (size_t)lengths[i]);
    p[lengths[i]] = '\0';
    g_args[i] = p;
    g_lens[i] = lengths[i];
    p += lengths[i] + 1;
  }
  g_count = n;
  g_ready = 1;
  return 1;
}

static int args_init_from_argv(int argc, char **argv) {
  int64_t *lens;
  int i;
  int ok;
  if (argc <= 0 || argv == NULL)
    return 0;
  lens = (int64_t *)malloc((size_t)argc * sizeof *lens);
  if (lens == NULL)
    return 0;
  for (i = 0; i < argc; i++)
    lens[i] = argv[i] != NULL ? (int64_t)strlen(argv[i]) : 0;
  ok = args_store((const char *const *)argv, lens, (int64_t)argc);
  free(lens);
  return ok;
}

#ifdef _WIN32
/* Перечитывает командную строку в Unicode и конвертирует в UTF-8. */
static int args_init_from_command_line(void) {
  int wargc = 0;
  LPWSTR *wargv = CommandLineToArgvW(GetCommandLineW(), &wargc);
  char **utf8 = NULL;
  int64_t *lens = NULL;
  int i;
  int ok = 0;

  if (wargv == NULL || wargc <= 0)
    return 0;
  utf8 = (char **)calloc((size_t)wargc, sizeof *utf8);
  lens = (int64_t *)calloc((size_t)wargc, sizeof *lens);
  if (utf8 == NULL || lens == NULL)
    goto done;
  for (i = 0; i < wargc; i++) {
    int need = WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, NULL, 0, NULL,
                                   NULL);
    if (need <= 0)
      goto done;
    utf8[i] = (char *)malloc((size_t)need);
    if (utf8[i] == NULL)
      goto done;
    if (WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, utf8[i], need, NULL,
                            NULL) != need)
      goto done;
    lens[i] = (int64_t)need - 1;
  }
  ok = args_store((const char *const *)utf8, lens, (int64_t)wargc);

done:
  if (utf8 != NULL) {
    for (i = 0; i < wargc; i++)
      free(utf8[i]);
    free(utf8);
  }
  free(lens);
  LocalFree(wargv);
  return ok;
}
#endif

void cvn_rt_init_args(int argc, char **argv) {
  cvn_rt_init();
  if (g_ready)
    return;
#ifdef _WIN32
  if (args_init_from_command_line()) {
    (void)atexit(args_release);
    return;
  }
#endif
  if (args_init_from_argv(argc, argv)) {
    (void)atexit(args_release);
    return;
  }
  g_ready = 1; /* инициализация не удалась: отдаём пустые строки */
}

static cvn_string borrowed(const char *p, int64_t len) {
  cvn_string s;
  memset(&s, 0, sizeof s); /* alloc = нули: destroy — no-op */
  s.ptr = (char *)p;
  s.len = len;
  s.cap = len + 1;
  return s;
}

int64_t cvn_args_count(void) {
  return g_count > 0 ? g_count - 1 : 0;
}

cvn_string cvn_args_at(int64_t i) {
  if (!g_ready || i < 0 || i + 1 >= g_count)
    return cvn_str_empty;
  return borrowed(g_args[i + 1], g_lens[i + 1]);
}

cvn_string cvn_args_prog(void) {
  if (!g_ready || g_count <= 0)
    return cvn_str_empty;
  return borrowed(g_args[0], g_lens[0]);
}

cvn_result_string cvn_args_slice(cvn_allocator a, cvn_string src,
                                 int64_t off, int64_t len) {
  if (off < 0 || len < 0 || off > src.len || len > src.len - off ||
      (src.ptr == NULL && len > 0))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  return cvn_str_from_bytes_len(a, src.ptr + off, len);
}

bool cvn_args_test_init(int argc, char **argv) {
  return args_init_from_argv(argc, argv) != 0;
}
