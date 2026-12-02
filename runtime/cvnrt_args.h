/* Аргументы командной строки: argv в UTF-8 и подстроки для парсера.
 *
 * cvn_rt_init() не трогает аргументы. Если программа импортирует core/args,
 * сгенерированный main вызывает cvn_rt_init_args(argc, argv) — дальше
 * cvn_args_* отдают заимствованные строки (их destroy — no-op).
 *
 * Windows: argv в ANSI-кодировке, поэтому аргументы перечитываются через
 * GetCommandLineW + CommandLineToArgvW и конвертируются в UTF-8.
 */
#ifndef CVNRT_ARGS_H
#define CVNRT_ARGS_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Инициализация рантайма вместе с аргументами (вместо cvn_rt_init). */
void       cvn_rt_init_args(int argc, char **argv);

/* Количество аргументов без имени программы. */
int64_t    cvn_args_count(void);
/* Аргумент по индексу; вне диапазона — пустая строка (не ошибка). */
cvn_string cvn_args_at(int64_t i);
/* Имя программы (argv[0]); пустая строка, если недоступно. */
cvn_string cvn_args_prog(void);

/* Подстрока src[off, off+len) как owned-строка аллокатора вызывающего. */
cvn_result_string cvn_args_slice(cvn_allocator a, cvn_string src,
                                 int64_t off, int64_t len);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_ARGS_H */
