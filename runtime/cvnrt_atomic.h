/* Атомарные примитивы (C11 atomics): счётчики/флаги без Mutex.
 * Все операции — seq_cst; хэндл непрозрачен, память выделяется аллокатором. */
#ifndef CVNRT_ATOMIC_H
#define CVNRT_ATOMIC_H

#include "cvnrt.h"

#include <stdbool.h>
#include <stdint.h>

typedef struct cvn_atomic_int cvn_atomic_int;
typedef struct cvn_atomic_bool cvn_atomic_bool;

cvn_result_ptr cvn_atomic_int_new(cvn_allocator a, int64_t v);
void           cvn_atomic_int_free(cvn_atomic_int *p);
int64_t        cvn_atomic_int_load(const cvn_atomic_int *p);
void           cvn_atomic_int_store(cvn_atomic_int *p, int64_t v);
int64_t        cvn_atomic_int_add(cvn_atomic_int *p, int64_t d);
int64_t        cvn_atomic_int_sub(cvn_atomic_int *p, int64_t d);
int64_t        cvn_atomic_int_swap(cvn_atomic_int *p, int64_t v);
bool           cvn_atomic_int_cas(cvn_atomic_int *p, int64_t cmp, int64_t newv);

cvn_result_ptr cvn_atomic_bool_new(cvn_allocator a, bool v);
void           cvn_atomic_bool_free(cvn_atomic_bool *p);
bool           cvn_atomic_bool_load(const cvn_atomic_bool *p);
void           cvn_atomic_bool_store(cvn_atomic_bool *p, bool v);
bool           cvn_atomic_bool_swap(cvn_atomic_bool *p, bool v);
bool           cvn_atomic_bool_cas(cvn_atomic_bool *p, bool cmp, bool newv);

#endif
