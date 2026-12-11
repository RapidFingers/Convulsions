/* Восстановление после panic/assert на границе вызова.
 *
 * cvn_recover_call(fn, ctx) вызывает fn внутри setjmp-рамки. panic/assert
 * внутри (в текущей фибре) делают longjmp и возвращают error.Panic.
 * Паника без recover по-прежнему завершает процесс с кодом 2.
 */
#ifndef CVNRT_PANIC_H
#define CVNRT_PANIC_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef cvn_error (*cvn_panic_handler)(void *ctx);

/* Ёмкость буфера текста паники (включая завершающий NUL). Сюда же кладут
 * копию текста записи threads-потока/once, чтобы отдать её джойнеру. */
#define CVN_PANIC_MSG_MAX 256

cvn_error   cvn_recover_call(cvn_panic_handler fn, void *ctx);

/* Паника из C-кода по готовой C-строке (динамический загрузчик и т.п.).
 * Строка копируется в рамку паники; владение не передаётся. */
CVN_NORETURN void cvn_panic_cstr(const char *msg);

/* Для планировщика фибер: сохранить/восстановить рамки текущей фибры. */
void       *cvn_panic_top_take(void);
void        cvn_panic_top_restore(void *top);

/* Сообщение последней пойманной паники (thread-local, валидно до следующей
 * паники/recover в этом потоке). */
const char *cvn_last_panic(void);
int64_t     cvn_last_panic_len(void);

/* Записать текст в TLS-слот последней паники текущего потока. Нужно, чтобы
 * panicMessage() в потоке-джойнере давал текст паники рабочего потока:
 * cvn_last_panic thread-local, и сообщение иначе теряется на границе join.
 * msg == NULL или len <= 0 очищают сообщение; len обрезается до
 * CVN_PANIC_MSG_MAX - 1. Указатель не сохраняется — текст копируется. */
void        cvn_panic_set_last(const char *msg, int64_t len);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_PANIC_H */
