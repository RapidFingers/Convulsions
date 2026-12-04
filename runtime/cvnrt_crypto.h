/* Криптографические хэши: пока SHA-1; сюда же добавятся SHA-256/HMAC. */
#ifndef CVNRT_CRYPTO_H
#define CVNRT_CRYPTO_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* SHA-1 (RFC 3174): 20 байт дайджеста, binary-safe cvn_string.
   n<0 или (n>0 && p==NULL) — Invalid; непрактично большой n — Invalid. */
cvn_result_string cvn_sha1(cvn_allocator a, const uint8_t *p, int64_t n);

/* Тот же дайджест в lowercase-hex (40 символов). */
cvn_result_string cvn_sha1_hex(cvn_allocator a, const uint8_t *p, int64_t n);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_CRYPTO_H */
