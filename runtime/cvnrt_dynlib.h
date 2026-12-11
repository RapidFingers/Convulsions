/* Динамические библиотеки: загрузка, поиск символа и ленивый кэш для
 * {.dynlib.}.
 *
 * Контракт:
 *   - cvn_dynlib_open создаёт независимый handle (LoadLibrary/dlopen);
 *     вызывающий закрывает его cvn_dynlib_close. Ошибки — NULL, текст в
 *     cvn_dynlib_error (thread-local, валиден до следующего вызова API).
 *   - cvn_dynlib_proc/cvn_dynlib_fail — поддержка сгенерированного кода:
 *     библиотека загружается один раз на процесс, символ кэшируется в
 *     _Atomic(void *)-слоте вызывающего; при ошибке cvn_dynlib_proc
 *     возвращает NULL, cvn_dynlib_fail паникует.
 *   - Библиотеки, загруженные через cvn_dynlib_proc, не выгружаются.
 */
#ifndef CVNRT_DYNLIB_H
#define CVNRT_DYNLIB_H

#include <stdatomic.h>
#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cvn_dynlib cvn_dynlib;

/* Короткое имя разворачивается по платформенным правилам
 * (Linux: lib<name>.so, lib<name>.so.0; Windows: <name>.dll;
 * macOS: lib<name>.dylib, lib<name>.so). Имя с путём или точкой
 * используется как есть. */
cvn_dynlib *cvn_dynlib_open(const char *name);
void       *cvn_dynlib_symbol(cvn_dynlib *lib, const char *name);
void        cvn_dynlib_close(cvn_dynlib *lib);

/* Последняя ошибка текущего потока; никогда не NULL. */
const char *cvn_dynlib_error(void);

/* Сгенерированные {.dynlib.}-обёртки: ленивый резолв с кэшем по имени
 * библиотеки. slot обязан указывать на статическую _Atomic(void *),
 * проинициализированную нулём. */
void        *cvn_dynlib_proc(_Atomic(void *) *slot, const char *lib,
                             const char *sym);

/* Не возвращает управление: паника с текстом последней ошибки (или с
 * именами библиотеки/символа, если ошибка не записана). */
CVN_NORETURN void cvn_dynlib_fail(const char *lib, const char *sym);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_DYNLIB_H */
