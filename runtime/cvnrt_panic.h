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

cvn_error   cvn_recover_call(cvn_panic_handler fn, void *ctx);

/* Для планировщика фибер: сохранить/восстановить рамки текущей фибры. */
void       *cvn_panic_top_take(void);
void        cvn_panic_top_restore(void *top);

/* Сообщение последней пойманной паники (thread-local, валидно до следующей
 * паники/recover в этом потоке). */
const char *cvn_last_panic(void);
int64_t     cvn_last_panic_len(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_PANIC_H */
