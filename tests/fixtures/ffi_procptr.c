/* C-шим для P0-3: адрес функции, vtable-структура и callback в Convulsions. */
#include "ffi_procptr.h"

int32_t probe_add(int32_t x) {
  return x + 3;
}

static int32_t probe_inc(int32_t x) {
  return x + 1;
}

void *probe_fn_addr(void) {
  return (void *)probe_inc;
}

typedef struct {
  int32_t (*op)(int32_t);
} ProbeVt;

static ProbeVt probe_vt = {probe_inc};

void *probe_vt_addr(void) {
  return (void *)&probe_vt;
}

int32_t probe_call_cb(int32_t (*cb)(int32_t), int32_t x) {
  return cb(x);
}
