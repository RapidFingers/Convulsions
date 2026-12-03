/* Внутренний контракт сетевой единицы для TLS-транспорта.
 *
 * TLS-хоки работают поверх «сырого» сокета: эти функции делают ровно один
 * шаг ввода-вывода на fd (без TLS), паркуя фиберу как обычно.
 */
#ifndef CVNRT_NET_INTERNAL_H
#define CVNRT_NET_INTERNAL_H

#include "cvnrt_net.h"

/* >= 0 — байт прочитано, 0 — конец потока, < 0 — код ошибки (отрицательный). */
int64_t cvn_net_raw_read(int64_t fd, void *buf, int64_t max_bytes);
/* 0 — успех, иначе код CVN_ERR_*. */
int32_t cvn_net_raw_write(int64_t fd, const void *buf, int64_t n);

#endif /* CVNRT_NET_INTERNAL_H */
