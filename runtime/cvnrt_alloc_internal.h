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

/* Привязка к домену-пулу (этап 7). arena/stack/fixed не потокобезопасны:
   они запоминают домен создания и работают только в нём. Проверка живёт в
   debug-сборке — как и потокобезопасный cAllocator под debug-обёрткой, это
   диагностика, а не публичный контракт.
   В threads-сборке (CVN_THREADS_RUNTIME) проверки выключены: иначе arena/fixed/stack
   ссылаются на cvn_pool_id() из cvnrt_fiber.c, и линковщик подтягивает
   fiber-исполнитель в threads-программу, которому там не место. В режиме threads
   домены-пулы не существуют (sema даёт E-POOL-THREADS), проверять нечего. */
#if !defined(NDEBUG) && !defined(CVN_THREADS_RUNTIME)
static inline int cvn_alloc_pool_now(void) { return cvn_pool_id(); }
static inline void cvn_alloc_pool_check(int owner, const char *name) {
  int cur = cvn_pool_id();
  if (owner >= 0 && cur >= 0 && cur != owner)
    cvn_alloc_fatalf("%s is not thread-safe: created in pool %d, "
                     "used in pool %d", name, owner, cur);
}
#else
#define cvn_alloc_pool_now() (-1)
#define cvn_alloc_pool_check(owner, name) ((void)0)
#endif

#ifdef CVN_DEBUG_ALLOC
cvn_allocator cvn_debug_global_allocator(void);
#endif

/* Сайт вызова free: debug-аллокатор запоминает его в узле и печатает при
   повторном освобождении. Для остальных аллокаторов — no-op. */
void cvn_debug_free_site(cvn_allocator a, const char *where);

#endif
