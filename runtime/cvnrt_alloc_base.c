/* Базовые аллокаторы: null/c/page, byte-API, память. */
#ifndef _WIN32
/* MAP_ANONYMOUS виден только при _DEFAULT_SOURCE: драйвер собирает с -std=c11,
   то есть в strict-ANSI режиме glibc прячет расширения. */
#define _DEFAULT_SOURCE 1
#endif
#include "cvnrt_alloc_internal.h"
#include "cvnrt_ctl.h"
#include "cvnrt_report.h"

#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <windows.h>
#else
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>
#endif

void cvn_alloc_fatal(const char *msg) {
  fprintf(stderr, "allocator error: %s\n", msg);
  fflush(stderr);
  (void)cvn_report_write("allocator", 3, msg != NULL ? msg : "", "", NULL);
  _Exit(3);
}

void cvn_alloc_fatalf(const char *fmt, ...) {
  char buf[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  cvn_alloc_fatal(buf);
}

static void *null_alloc(void *s, size_t n, size_t a) {
  (void)s; (void)n; (void)a;
  return NULL;
}
static void *null_realloc(void *s, void *p, size_t o, size_t n, size_t a) {
  (void)s; (void)p; (void)o; (void)n; (void)a;
  return NULL;
}
static void null_free(void *s, void *p, size_t n) {
  (void)s; (void)p; (void)n;
}

static const cvn_allocator_vtable null_vtable = {
    2u, 0u, "nullAllocator", null_alloc, null_realloc, null_free, NULL, NULL};

cvn_allocator cvn_null_allocator(void) {
  cvn_allocator a;
  a.vtable = &null_vtable;
  a.state = NULL;
  return a;
}

/* ----------------------------------------------------------------- c --- */

static void *c_alloc(void *state, size_t size, size_t align) {
  (void)state;
  (void)align;
  return malloc(size);
}

static void *c_realloc(void *state, void *oldp, size_t old_size,
                       size_t new_size, size_t align) {
  (void)state;
  (void)old_size;
  (void)align;
  return realloc(oldp, new_size);
}

static void c_free(void *state, void *p, size_t size) {
  (void)state;
  (void)size;
  free(p);
}

static const cvn_allocator_vtable c_vtable = {
    2u, 4u, "cAllocator", c_alloc, c_realloc, c_free, NULL, NULL};

cvn_allocator cvn_c_allocator_raw(void) {
  cvn_allocator a;
  a.vtable = &c_vtable;
  a.state = NULL;
  return a;
}

cvn_allocator cvn_c_allocator(void) {
#ifdef CVN_DEBUG_ALLOC
  return cvn_debug_global_allocator();
#else
  return cvn_c_allocator_raw();
#endif
}

/* -------------------------------------------------------------- page --- */

static unsigned long long g_page_live = 0;
static unsigned long long g_page_total = 0;
static unsigned long long g_page_allocs = 0;
static unsigned long long g_page_peak = 0;
static int g_page_registered = 0;
static int g_page_state = 1;

static void *page_alloc(void *state, size_t size, size_t align) {
  size_t rounded;
  void *p;
  (void)state;
  (void)align;
  if (size == 0 || size > (size_t)INT64_MAX - CVN_PAGE_SIZE)
    return NULL;
  rounded = (size + CVN_PAGE_SIZE - 1) & ~((size_t)CVN_PAGE_SIZE - 1);
#ifdef _WIN32
  p = VirtualAlloc(NULL, rounded, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
#else
  p = mmap(NULL, rounded, PROT_READ | PROT_WRITE,
           MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED)
    p = NULL;
#endif
  if (p != NULL) {
    g_page_live += size;
    g_page_total += size;
    g_page_allocs++;
    if (g_page_live > g_page_peak)
      g_page_peak = g_page_live;
  }
  return p;
}

static void page_visit(void *st, int mode, FILE *f, int *first,
                       cvn_mem_totals *totals) {
  (void)st;
  if (mode == 0) {
    if (totals != NULL) {
      totals->liveBytes += g_page_live;
      totals->totalBytes += g_page_total;
    }
    return;
  }
  if (f != NULL) {
    fputs(*first ? "\n    " : ",\n    ", f);
    fprintf(f,
            "{ \"label\": \"page\", \"liveBytes\": %llu, \"peakBytes\": %llu, "
            "\"totalBytes\": %llu, \"allocs\": %llu, \"frees\": 0 }",
            g_page_live, g_page_peak, g_page_total, g_page_allocs);
    *first = 0;
  }
}

static void page_free(void *state, void *p, size_t size) {
  size_t rounded;
  (void)state;
  if (p == NULL)
    return;
  if (g_page_live >= size)
    g_page_live -= size;
  rounded = (size + CVN_PAGE_SIZE - 1) & ~((size_t)CVN_PAGE_SIZE - 1);
#ifdef _WIN32
  (void)rounded;
  VirtualFree(p, 0, MEM_RELEASE);
#else
  munmap(p, rounded);
#endif
}

static void *page_realloc(void *state, void *oldp, size_t old_size,
                          size_t new_size, size_t align) {
  void *p = page_alloc(state, new_size, align);
  if (p == NULL)
    return NULL;
  if (oldp != NULL) {
    size_t n = old_size < new_size ? old_size : new_size;
    memcpy(p, oldp, n);
    page_free(state, oldp, old_size);
  }
  return p;
}

static const cvn_allocator_vtable page_vtable = {
    2u, 4u, "pageAllocator", page_alloc, page_realloc, page_free, NULL, NULL};

cvn_allocator cvn_page_allocator(void) {
  cvn_allocator a;
  a.vtable = &page_vtable;
  a.state = NULL;
  if (!g_page_registered) {
    g_page_registered = 1;
    cvn_ctl_register_allocator(CVN_CTL_REG_PAGE, &g_page_state, page_visit);
  }
  return a;
}
void cvn_allocator_destroy(cvn_allocator *ap) {
  cvn_allocator a;
  if (ap == NULL)
    return;
  a = *ap;
  if (a.vtable != NULL && a.vtable->destroy != NULL)
    a.vtable->destroy(a.state);
  *ap = cvn_null_allocator();
}

/* ------------------------------------------------------------ task --- */

/* --------------------------------------------------------- wrappers --- */

static cvn_result_ptr ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr ptr_err(int32_t code) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = (cvn_error){(uint16_t)code, 0, 0};
  return r;
}

cvn_result_ptr cvn_alloc_aligned(cvn_allocator a, int64_t n, int64_t align) {
  void *p;
  if (n <= 0)
    return ptr_err(CVN_ERR_INVALID);
  if (align <= 0 || !is_pow2(align) || align > (1 << 20))
    return ptr_err(CVN_ERR_BAD_ALIGN);
  if (a.vtable == NULL || a.vtable == &null_vtable ||
      a.vtable->alloc == NULL)
    return ptr_err(CVN_ERR_NO_ALLOC);
  p = a.vtable->alloc(a.state, (size_t)n, (size_t)align);
  if (p == NULL)
    return ptr_err(CVN_ERR_OOM);
  if (((uintptr_t)p & (uintptr_t)(align - 1)) != 0) {
    if (a.vtable->free != NULL)
      a.vtable->free(a.state, p, (size_t)n);
    return ptr_err(CVN_ERR_BAD_ALIGN);
  }
  return ptr_ok(p);
}

cvn_result_ptr cvn_alloc_bytes(cvn_allocator a, int64_t n) {
  return cvn_alloc_aligned(a, n, 8);
}

cvn_result_ptr cvn_alloc_tagged(cvn_allocator a, int64_t n, int64_t align,
                                const char *tag, const char *where) {
  cvn_result_ptr r;
  if (a.vtable != NULL && a.vtable->tag != NULL)
    a.vtable->tag(a.state, tag, where);
  r = cvn_alloc_aligned(a, n, align);
  if (a.vtable != NULL && a.vtable->tag != NULL)
    a.vtable->tag(a.state, NULL, NULL);
  return r;
}

cvn_result_ptr cvn_alloc_zeroed(cvn_allocator a, int64_t n) {
  cvn_result_ptr r = cvn_alloc_aligned(a, n, 8);
  if (r.tag == 0u)
    memset(r.u.ok, 0, (size_t)n);
  return r;
}

cvn_result_ptr cvn_realloc_aligned(cvn_allocator a, void *p, int64_t oldn,
                                   int64_t newn, int64_t align) {
  void *q;
  if (newn <= 0)
    return ptr_err(CVN_ERR_INVALID);
  if (align <= 0 || !is_pow2(align) || align > (1 << 20))
    return ptr_err(CVN_ERR_BAD_ALIGN);
  if (a.vtable == NULL || a.vtable == &null_vtable ||
      a.vtable->realloc == NULL)
    return ptr_err(CVN_ERR_NO_ALLOC);
  if (p == NULL)
    return cvn_alloc_aligned(a, newn, align);
  q = a.vtable->realloc(a.state, p, (size_t)oldn, (size_t)newn,
                        (size_t)align);
  if (q == NULL)
    return ptr_err(CVN_ERR_OOM);
  if (((uintptr_t)q & (uintptr_t)(align - 1)) != 0)
    return ptr_err(CVN_ERR_BAD_ALIGN);
  return ptr_ok(q);
}

cvn_result_ptr cvn_realloc_bytes(cvn_allocator a, void *p, int64_t oldn,
                                 int64_t newn) {
  return cvn_realloc_aligned(a, p, oldn, newn, 8);
}

void cvn_free_bytes(cvn_allocator a, void *p, int64_t n) {
  if (p == NULL || n < 0)
    return;
  if (a.vtable == NULL || a.vtable->free == NULL)
    return;
  a.vtable->free(a.state, p, (size_t)n);
}

void cvn_free_tagged(cvn_allocator a, void *p, int64_t n, const char *where) {
  if (p == NULL || n < 0)
    return;
  if (a.vtable == NULL || a.vtable->free == NULL)
    return;
  cvn_debug_free_site(a, where);
  a.vtable->free(a.state, p, (size_t)n);
}

/* ---------------------------------------------------------- helpers --- */

void *cvn_null_pointer(void) { return NULL; }

bool cvn_is_aligned(void *p, int64_t align) {
  if (p == NULL || align <= 0)
    return false;
  return ((uintptr_t)p % (uintptr_t)align) == 0;
}

bool cvn_is_null_ptr(void *p) { return p == NULL; }

int64_t cvn_ptr_addr(void *p) { return (int64_t)(uintptr_t)p; }

void cvn_mem_fill(void *p, uint8_t v, int64_t n) {
  if (p != NULL && n > 0)
    memset(p, v, (size_t)n);
}

void cvn_mem_copy(void *dst, void *src, int64_t n) {
  if (dst != NULL && src != NULL && n > 0)
    memcpy(dst, src, (size_t)n);
}

uint8_t cvn_mem_byte(void *p, int64_t i) {
  return ((uint8_t *)p)[i];
}

void cvn_mem_set_byte(void *p, int64_t i, uint8_t v) {
  ((uint8_t *)p)[i] = v;
}