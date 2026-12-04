/* Base64 (RFC 4648): стандартный алфавит, строгий разбор. */
#ifndef CVNRT_BASE64_H
#define CVNRT_BASE64_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Кодировать n байт в base64 с '=' padding (без переносов строк). */
cvn_result_string cvn_base64_encode(cvn_allocator a, const uint8_t *p,
                                    int64_t n);

/* Декодировать base64. Строго: длина кратна 4, только алфавит RFC 4648,
   padding только в конце; иначе Invalid. Результат bytes-safe. */
cvn_result_string cvn_base64_decode(cvn_allocator a, const uint8_t *p,
                                    int64_t n);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_BASE64_H */
