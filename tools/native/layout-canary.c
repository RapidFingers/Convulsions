/* layout-canary.c — канарейка раскладки ABI рантайма Convulsions.
 *
 * Печатает sizeof и offsetof полей, которые видит кодогенератор через
 * runtime/cvnrt.h. Источник истины для таблицы docs/native/abi.md — этот
 * вывод, а не комментарии в заголовке и не память автора эмиттера.
 *
 * Формат вывода стабилен и построчный:
 *     sizeof <тип> <байты>
 *     offsetof <тип>.<поле> <байты>
 *     note <текст>
 * Строки sizeof/offsetof сверяет tools/native/layout-canary.ps1 с блоком
 * CVN_LAYOUT в docs/native/abi.md. Флаг --emit-abi-block печатает тот же
 * набор строк с префиксом CVN_LAYOUT — так блок таблицы обновляется из
 * фактического вывода, а не наоборот.
 *
 * Код возврата: 0 — всё напечатано; 2 — нарушен внутренний инвариант
 * заголовка (CVN_RESULT_ERR_OFFSET не совпал с offsetof).
 */
#include "cvnrt.h"

#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

static int g_abi_block = 0;
static int g_failures = 0;

static void emit(const char *fmt, ...) {
  va_list ap;
  if (g_abi_block) {
    fputs("CVN_LAYOUT ", stdout);
  }
  va_start(ap, fmt);
  vprintf(fmt, ap);
  va_end(ap);
  fputc('\n', stdout);
}

static void print_sizeof(const char *name, size_t n) {
  emit("sizeof %s %zu", name, n);
}

static void print_offsetof(const char *name, const char *field, size_t n) {
  emit("offsetof %s.%s %zu", name, field, n);
}

/* Проверка, что макрос заголовка согласован с фактическим смещением. */
static void check_err_offset(const char *type, size_t actual) {
  if (actual != (size_t)CVN_RESULT_ERR_OFFSET) {
    emit("note MISMATCH %s.u.err=%zu CVN_RESULT_ERR_OFFSET=%d", type, actual,
         (int)CVN_RESULT_ERR_OFFSET);
    g_failures++;
  }
}

int main(int argc, char **argv) {
  int i;

  for (i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--emit-abi-block") == 0) {
      g_abi_block = 1;
    } else {
      fprintf(stderr, "layout-canary: неизвестный аргумент '%s'\n", argv[i]);
      return 1;
    }
  }

  /* --- cvn_allocator ------------------------------------------------ */
  print_sizeof("cvn_allocator", sizeof(cvn_allocator));
  print_offsetof("cvn_allocator", "vtable", offsetof(cvn_allocator, vtable));
  print_offsetof("cvn_allocator", "state", offsetof(cvn_allocator, state));

  print_sizeof("cvn_allocator_vtable", sizeof(cvn_allocator_vtable));
  print_offsetof("cvn_allocator_vtable", "abi_version",
                 offsetof(cvn_allocator_vtable, abi_version));
  print_offsetof("cvn_allocator_vtable", "flags",
                 offsetof(cvn_allocator_vtable, flags));
  print_offsetof("cvn_allocator_vtable", "name",
                 offsetof(cvn_allocator_vtable, name));
  print_offsetof("cvn_allocator_vtable", "alloc",
                 offsetof(cvn_allocator_vtable, alloc));
  print_offsetof("cvn_allocator_vtable", "realloc",
                 offsetof(cvn_allocator_vtable, realloc));
  print_offsetof("cvn_allocator_vtable", "free",
                 offsetof(cvn_allocator_vtable, free));
  print_offsetof("cvn_allocator_vtable", "destroy",
                 offsetof(cvn_allocator_vtable, destroy));
  print_offsetof("cvn_allocator_vtable", "tag",
                 offsetof(cvn_allocator_vtable, tag));

  /* --- строки ------------------------------------------------------- */
  print_sizeof("cvn_string", sizeof(cvn_string));
  print_offsetof("cvn_string", "ptr", offsetof(cvn_string, ptr));
  print_offsetof("cvn_string", "len", offsetof(cvn_string, len));
  print_offsetof("cvn_string", "cap", offsetof(cvn_string, cap));
  print_offsetof("cvn_string", "alloc", offsetof(cvn_string, alloc));

  print_sizeof("cvn_wstring", sizeof(cvn_wstring));
  print_offsetof("cvn_wstring", "ptr", offsetof(cvn_wstring, ptr));
  print_offsetof("cvn_wstring", "len", offsetof(cvn_wstring, len));
  print_offsetof("cvn_wstring", "cap", offsetof(cvn_wstring, cap));
  print_offsetof("cvn_wstring", "alloc", offsetof(cvn_wstring, alloc));

  /* --- ошибка ------------------------------------------------------- */
  print_sizeof("cvn_error", sizeof(cvn_error));
  print_offsetof("cvn_error", "code", offsetof(cvn_error, code));
  print_offsetof("cvn_error", "origin", offsetof(cvn_error, origin));
  print_offsetof("cvn_error", "detail", offsetof(cvn_error, detail));

  print_sizeof("cvn_errdiag", sizeof(cvn_errdiag));
  print_offsetof("cvn_errdiag", "origin", offsetof(cvn_errdiag, origin));
  print_offsetof("cvn_errdiag", "message", offsetof(cvn_errdiag, message));

  /* --- Result: tag + union ------------------------------------------ */
  print_sizeof("cvn_result_string", sizeof(cvn_result_string));
  print_offsetof("cvn_result_string", "tag", offsetof(cvn_result_string, tag));
  print_offsetof("cvn_result_string", "_pad",
                 offsetof(cvn_result_string, _pad));
  print_offsetof("cvn_result_string", "u", offsetof(cvn_result_string, u));
  print_offsetof("cvn_result_string", "u.ok",
                 offsetof(cvn_result_string, u.ok));
  print_offsetof("cvn_result_string", "u.err",
                 offsetof(cvn_result_string, u.err));
  check_err_offset("cvn_result_string", offsetof(cvn_result_string, u.err));

  print_sizeof("cvn_result_wstring", sizeof(cvn_result_wstring));
  print_offsetof("cvn_result_wstring", "tag",
                 offsetof(cvn_result_wstring, tag));
  print_offsetof("cvn_result_wstring", "u", offsetof(cvn_result_wstring, u));
  print_offsetof("cvn_result_wstring", "u.ok",
                 offsetof(cvn_result_wstring, u.ok));
  print_offsetof("cvn_result_wstring", "u.err",
                 offsetof(cvn_result_wstring, u.err));
  check_err_offset("cvn_result_wstring", offsetof(cvn_result_wstring, u.err));

  print_sizeof("cvn_result_u32", sizeof(cvn_result_u32));
  print_offsetof("cvn_result_u32", "tag", offsetof(cvn_result_u32, tag));
  print_offsetof("cvn_result_u32", "u", offsetof(cvn_result_u32, u));
  print_offsetof("cvn_result_u32", "u.ok", offsetof(cvn_result_u32, u.ok));
  print_offsetof("cvn_result_u32", "u.err", offsetof(cvn_result_u32, u.err));
  check_err_offset("cvn_result_u32", offsetof(cvn_result_u32, u.err));

  print_sizeof("cvn_result_i64", sizeof(cvn_result_i64));
  print_offsetof("cvn_result_i64", "tag", offsetof(cvn_result_i64, tag));
  print_offsetof("cvn_result_i64", "u", offsetof(cvn_result_i64, u));
  print_offsetof("cvn_result_i64", "u.ok", offsetof(cvn_result_i64, u.ok));
  print_offsetof("cvn_result_i64", "u.err", offsetof(cvn_result_i64, u.err));
  check_err_offset("cvn_result_i64", offsetof(cvn_result_i64, u.err));

  print_sizeof("cvn_result_ptr", sizeof(cvn_result_ptr));
  print_offsetof("cvn_result_ptr", "tag", offsetof(cvn_result_ptr, tag));
  print_offsetof("cvn_result_ptr", "u", offsetof(cvn_result_ptr, u));
  print_offsetof("cvn_result_ptr", "u.ok", offsetof(cvn_result_ptr, u.ok));
  print_offsetof("cvn_result_ptr", "u.err", offsetof(cvn_result_ptr, u.err));
  check_err_offset("cvn_result_ptr", offsetof(cvn_result_ptr, u.err));

  /* --- вывод и пулы ------------------------------------------------- */
  print_sizeof("cvn_print_part", sizeof(cvn_print_part));
  print_offsetof("cvn_print_part", "kind", offsetof(cvn_print_part, kind));
  print_offsetof("cvn_print_part", "i", offsetof(cvn_print_part, i));
  print_offsetof("cvn_print_part", "ptr", offsetof(cvn_print_part, ptr));
  print_offsetof("cvn_print_part", "len", offsetof(cvn_print_part, len));

  print_sizeof("cvn_pool_spec", sizeof(cvn_pool_spec));
  print_offsetof("cvn_pool_spec", "name", offsetof(cvn_pool_spec, name));
  print_offsetof("cvn_pool_spec", "size", offsetof(cvn_pool_spec, size));
  print_sizeof("cvn_threads_mode", sizeof(cvn_threads_mode));

  /* --- сокет -------------------------------------------------------- */
  print_sizeof("cvn_socket", sizeof(cvn_socket));
  print_offsetof("cvn_socket", "fd", offsetof(cvn_socket, fd));
  print_offsetof("cvn_socket", "kind", offsetof(cvn_socket, kind));
  print_offsetof("cvn_socket", "tls", offsetof(cvn_socket, tls));

  /* Что канарейка напечатать не может и почему — часть контракта. */
  emit("note opaque cvn_task incomplete-type-in-cvnrt-h");

  if (g_failures != 0) {
    fprintf(stderr, "layout-canary: %d нарушений инварианта заголовка\n",
            g_failures);
    return 2;
  }
  return 0;
}
