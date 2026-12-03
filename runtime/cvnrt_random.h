/* CSPRNG: байты из OS-источника, без userspace PRNG и fallback. */
#ifndef CVNRT_RANDOM_H
#define CVNRT_RANDOM_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Заполнить buf n случайными байтами. n==0 — успех; n<0/NULL — Invalid;
   отказ OS CSPRNG — Io (payload: errno/GetLastError). */
cvn_error         cvn_random_bytes(uint8_t *buf, int64_t n);

/* 8 случайных байт как int64 (битовый паттерн, не число по смыслу). */
cvn_result_i64    cvn_random_i64(void);

/* Собрать cvn_string из байтового буфера (ptr byte в языке). */
cvn_result_string cvn_random_str_from_bytes(cvn_allocator a,
                                            const uint8_t *p, int64_t n);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_RANDOM_H */
