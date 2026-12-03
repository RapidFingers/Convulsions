/* Часы: snapshot текущего времени UTC и monotonic-миллисекунды.
 *
 * Календарная математика и форматирование живут в core/time: рантайм даёт
 * только системные часы, без аллокаций и структур в языке.
 */
#ifndef CVNRT_TIME_H
#define CVNRT_TIME_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Снимок текущего времени в thread-local пару (sec, nsec).
   Дальнейшие getter'ы возвращают именно этот снимок. */
void    cvn_time_snapshot(void);
int64_t cvn_time_snapshot_sec(void);
int64_t cvn_time_snapshot_nsec(void);

/* Монотонные миллисекунды (не epoch): только для измерения интервалов.
   При ошибке часов возвращает 0. */
int64_t cvn_time_monotonic_ms(void);

/* Собирает cvn_string из байтового буфера (ptr byte в языке). Обёртка нужна,
   чтобы FFI не смешивал uint8_t* и char* в прототипах. */
cvn_result_string cvn_time_str_from_bytes(cvn_allocator a, const uint8_t *p,
                                          int64_t n);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_TIME_H */
