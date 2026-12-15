/* Типизированные массивы для seq[T]. */
#include "cvnrt.h"

#include <string.h>

static cvn_result_ptr seq_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr seq_err(int32_t code) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}

cvn_result_ptr cvn_seq_alloc(cvn_allocator a, int64_t bytes,
                             int64_t align) {
  cvn_result_ptr r;
  if (bytes < 0 || align <= 0)
    return seq_err(CVN_ERR_INVALID);
  if (bytes == 0)
    return seq_ok(NULL);
  r = cvn_alloc_aligned(a, bytes, align);
  if (r.tag != 0u)
    return r;
  memset(r.u.ok, 0, (size_t)bytes);
  return r;
}

cvn_result_ptr cvn_seq_realloc(cvn_allocator a, void *p,
                               int64_t old_bytes, int64_t new_bytes,
                               int64_t align) {
  cvn_result_ptr r;
  if (old_bytes < 0 || new_bytes < 0 || align <= 0)
    return seq_err(CVN_ERR_INVALID);
  if (new_bytes == 0) {
    if (p != NULL && old_bytes > 0)
      cvn_free_bytes(a, p, old_bytes);
    return seq_ok(NULL);
  }
  if (p == NULL || old_bytes == 0) {
    r = cvn_alloc_aligned(a, new_bytes, align);
    if (r.tag != 0u)
      return r;
    memset(r.u.ok, 0, (size_t)new_bytes);
    return r;
  }
  return cvn_realloc_aligned(a, p, old_bytes, new_bytes, align);
}

void cvn_seq_free(cvn_allocator a, void *p, int64_t bytes) {
  if (p != NULL && bytes > 0)
    cvn_free_bytes(a, p, bytes);
}

void *cvn_null_ptr(void) {
  return NULL;
}

/* Освобождение Seq по указателю: элементы (если задан деструктор) и буфер.
   Раскладка Seq совпадает с cvn_string: ptr, len, cap, alloc. */
void cvn_seq_destroy_ptr(void *seqp, int64_t elemSize,
                         void (*elemDestroy)(void *)) {
  cvn_string *s = (cvn_string *)seqp;
  if (s == NULL)
    return;
  if (s->ptr == NULL)
    return;
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_begin((void *)s, (int64_t)sizeof *s, "Seq");
#endif
  if (elemDestroy != NULL && elemSize > 0) {
    int64_t i;
    for (i = s->len - 1; i >= 0; i--)
      elemDestroy((char *)s->ptr + i * elemSize);
  }
  if (elemSize > 0)
    cvn_seq_free(s->alloc, s->ptr, s->cap * elemSize);
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_end((void *)s, (int64_t)sizeof *s, "Seq");
#endif
}

void cvn_seq_destroy_ptr_objs(void *seqp, int64_t ptrSize, int64_t objSize,
                              void (*objDestroy)(void *)) {
  cvn_string *s = (cvn_string *)seqp;
  if (s == NULL)
    return;
  if (s->ptr == NULL)
    return;
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_begin((void *)s, (int64_t)sizeof *s, "Seq");
#endif
  if (ptrSize > 0) {
    int64_t i;
    for (i = s->len - 1; i >= 0; i--) {
      void *e = *(void **)((char *)s->ptr + i * ptrSize);
      if (e != NULL) {
        if (objDestroy != NULL)
          objDestroy(e);
        cvn_seq_free(s->alloc, e, objSize);
      }
    }
    cvn_seq_free(s->alloc, s->ptr, s->cap * ptrSize);
  }
#ifdef CVN_DEBUG_ALLOC
  cvn_dbg_destroy_end((void *)s, (int64_t)sizeof *s, "Seq");
#endif
}
