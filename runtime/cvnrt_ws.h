/* WebSocket (RFC 6455): разбор/сборка заголовка кадра и маскирование.
 *
 * Только чистые функции над буферами: сокеты и фибры остаются в stdlib.
 * Клиентские кадры обязаны быть masked, серверные — без маски.
 */
#ifndef CVNRT_WS_H
#define CVNRT_WS_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Полный размер заголовка в байтах (2..14) по первым n байтам.
   -1 — нужно больше байт; -2 — протокольная ошибка. */
int64_t cvn_ws_head_len(const uint8_t *h, int64_t n);

/* Длина payload из заголовка. -1 — нужно больше байт; -2 — ошибка. */
int64_t cvn_ws_head_payload(const uint8_t *h, int64_t n);

/* Флаги: fin (0/1), opcode (0..15), masked (0/1). При нехватке байт — 0. */
int32_t cvn_ws_head_fin(const uint8_t *h);
int32_t cvn_ws_head_opcode(const uint8_t *h);
int32_t cvn_ws_head_masked(const uint8_t *h);

/* Применить маску кадра (XOR) к payload на месте. head_len — результат
   cvn_ws_head_len; маска обязана присутствовать. Invalid при плохих аргументах. */
cvn_error cvn_ws_apply_mask(uint8_t *p, int64_t n, const uint8_t *h,
                            int64_t head_len);

/* Собрать заголовок в out (cap байт). canonical-длины 0..125 / 126+2 / 127+8;
   masked!=0 добавляет 4 байта mask4. Возвращает длину заголовка или -1. */
int64_t cvn_ws_put_head(uint8_t *out, int64_t cap, int32_t opcode, int64_t len,
                        int32_t fin, int32_t masked, const uint8_t *mask4);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_WS_H */
