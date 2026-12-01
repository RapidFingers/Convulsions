/* Внутренние helper-ы рантайма; не публичный ABI. */
#ifndef CVNRT_INTERNAL_H
#define CVNRT_INTERNAL_H

#include "cvnrt.h"
#include <stdint.h>
#include <string.h>

static inline cvn_error cvn_make_error_payload(int32_t code,
                                               uintptr_t payload) {
  cvn_error e;
  e.code = code;
  e._pad = 0;
  e.payload = payload;
  e.ctx = NULL;
  return e;
}

static inline cvn_result_string cvn_error_result(cvn_error e) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

static inline cvn_error make_error(int32_t code, uintptr_t payload) {
  return cvn_make_error_payload(code, payload);
}

static inline cvn_result_string error_result(cvn_error e) {
  return cvn_error_result(e);
}

#endif
