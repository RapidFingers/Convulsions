#ifndef FFI_PROCPTR_H
#define FFI_PROCPTR_H

#include <stdint.h>

int32_t probe_add(int32_t x);
void *probe_fn_addr(void);
void *probe_vt_addr(void);
int32_t probe_call_cb(int32_t (*cb)(int32_t), int32_t x);

#endif
