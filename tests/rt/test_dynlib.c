/* C-юнит динамического загрузчика: только ветки ошибок, без внешней .so/.dll
 * (успешная загрузка проверяется e2e-фикстурой dynlib_basic.conv). */
#include "cvnrt_dynlib.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
  const char *e;

  assert(cvn_dynlib_open(NULL) == NULL);
  e = cvn_dynlib_error();
  assert(e != NULL && strlen(e) > 0);

  assert(cvn_dynlib_open("") == NULL);
  assert(cvn_dynlib_open("cvn_definitely_missing_lib_xyz") == NULL);
  e = cvn_dynlib_error();
  assert(e != NULL);
  assert(strstr(e, "cvn_definitely_missing_lib_xyz") != NULL);
  assert(strstr(e, "tried") != NULL);

  assert(cvn_dynlib_symbol(NULL, "x") == NULL);
  e = cvn_dynlib_error();
  assert(e != NULL && strlen(e) > 0);

  cvn_dynlib_close(NULL);

  printf("c-dynlib-ok\n");
  return 0;
}
