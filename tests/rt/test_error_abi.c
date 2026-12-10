/* C-юнит ABI ошибки: целевой контракт этапа 3 плана ERROR_HANDLE_PLAN.md
 * (§7.1–7.2) — cvn_error 8 байт, !int/!ptr/!u32 16, !string 48,
 * происхождение через таблицу cvn_errdiag.
 *
 * На этапе 0 юнит красный (см. tests/tester.nim, xfail Н11): текущий
 * cvn_error — 24 байта, accessor'ов и таблицы происхождения ещё нет.
 * Этап 3 делает его зелёным и постоянным; менять ожидания здесь может
 * только этап 3 (и только вместе с планом). */
#include "cvnrt.h"

#include <assert.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

/* --- размеры и раскладка ------------------------------------------------- */

_Static_assert(sizeof(cvn_error) == 8, "cvn_error ABI: 8 bytes");
_Static_assert(sizeof(cvn_result_i64) == 16, "!int ABI: 16 bytes");
_Static_assert(sizeof(cvn_result_ptr) == 16, "!ptr ABI: 16 bytes");
_Static_assert(sizeof(cvn_result_u32) == 16, "!u32 ABI: 16 bytes");
_Static_assert(sizeof(cvn_result_string) == 48, "!string ABI: 48 bytes");

_Static_assert(offsetof(cvn_error, code) == 0, "cvn_error.code");
_Static_assert(offsetof(cvn_error, origin) == 2, "cvn_error.origin");
_Static_assert(offsetof(cvn_error, detail) == 4, "cvn_error.detail");
_Static_assert(offsetof(cvn_result_i64, u.err) == 8,
               "cvn_result_i64.u.err: offset 8 (CVN_RESULT_ERR_OFFSET)");

/* --- происхождение ------------------------------------------------------- */

/* Индекс 0 — «нет происхождения» (ошибки рантайма: await, panic, errno).
   Индекс 1 — тестовый сайт fail. */
static const cvn_errdiag test_diag[] = {
    {NULL, NULL},
    {"test.c:1", "test message"},
};

static void test_error_layout(void) {
  cvn_error e = cvn_error_make(CVN_ERR_IO);
  assert(cvn_error_code(e) == CVN_ERR_IO);
  assert(cvn_error_origin(e) == 0u);
  assert(cvn_error_detail(e) == 0);
  /* Таблица не зарегистрирована: происхождения нет, но код/деталь живы. */
  assert(cvn_error_origin_text(e) == NULL);
  cvn_rt_report_error(e); /* не падает без таблицы */

  e = cvn_error_make(CVN_ERR_BOUNDS);
  assert(cvn_error_code(e) == CVN_ERR_BOUNDS);
  assert(cvn_error_origin(e) == 0u);
  assert(cvn_error_origin_text(e) == NULL);
}

static void test_error_origin(void) {
  cvn_error e = cvn_error_make_at(CVN_ERR_IO, 1u);
  assert(cvn_error_code(e) == CVN_ERR_IO);
  assert(cvn_error_origin(e) == 1u);
  assert(cvn_error_detail(e) == 0);
  assert(cvn_error_origin_text(e) == NULL); /* таблицы ещё нет */

  cvn_rt_set_diag_table(test_diag, 2);
  assert(cvn_error_origin_text(e) != NULL);
  assert(strcmp(cvn_error_origin_text(e), "test.c:1") == 0);
  cvn_rt_report_error(e); /* origin + сообщение из таблицы */

  /* origin=0 таблицей не пользуется даже после регистрации. */
  {
    cvn_error plain = cvn_error_make(CVN_ERR_INVALID);
    assert(cvn_error_origin(plain) == 0u);
    assert(cvn_error_origin_text(plain) == NULL);
  }
}

int main(void) {
  test_error_layout();
  test_error_origin();
  printf("c-error-abi-ok\n");
  return 0;
}
