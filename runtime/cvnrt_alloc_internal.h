/* Внутренние helper-ы аллокаторов; не публичный ABI. */
#ifndef CVNRT_ALLOC_INTERNAL_H
#define CVNRT_ALLOC_INTERNAL_H

#include "cvnrt.h"
#include <stdint.h>
#include <string.h>

#define CVN_PAGE_SIZE 65536

#define CVN_FIXED_MAGIC 0x46584D31u
#define CVN_ARENA_MAGIC 0x41524D31u
#define CVN_STACK_MAGIC 0x53544B31u
#define CVN_DEBUG_MAGIC 0x44424731u

#define CVN_DBG_MAGIC 0x44564731u
#define CVN_DBG_DEAD 0x44564700u
#define CVN_DBG_HDR 64
#define CVN_DBG_TAIL 16
#define CVN_DBG_TAIL_FILL 0xFDu

static inline int is_pow2(int64_t x) { return x > 0 && (x & (x - 1)) == 0; }

static inline int64_t align_up(int64_t v, int64_t a) {
  if (a <= 1)
    return v;
  return (v + a - 1) & ~(a - 1);
}

void cvn_alloc_fatal(const char *msg);
void cvn_alloc_fatalf(const char *fmt, ...);
cvn_allocator cvn_c_allocator_raw(void);

#ifdef CVN_DEBUG_ALLOC
cvn_allocator cvn_debug_global_allocator(void);
#endif

#endif
