/* Тестовый шов для cvnrt_args.c: подстановка argv в обход платформы. */
#ifndef CVNRT_ARGS_INTERNAL_H
#define CVNRT_ARGS_INTERNAL_H

#include "cvnrt_args.h"

/* Инициализация из явного argv (на Windows — без GetCommandLineW).
   Возвращает false, если память выделить не удалось. */
bool cvn_args_test_init(int argc, char **argv);

#endif /* CVNRT_ARGS_INTERNAL_H */
