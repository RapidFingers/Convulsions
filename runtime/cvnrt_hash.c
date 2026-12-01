/* Key hashing for Table[K, V]: стабильный, без рандомизации. */
#include "cvnrt.h"

#include <stdint.h>

static uint64_t cvn_hash_fnv1a(const unsigned char *p, int64_t n) {
  uint64_t h = 14695981039346656037ULL;
  int64_t i;
  for (i = 0; i < n; i++) {
    h ^= p[i];
    h *= 1099511628211ULL;
  }
  return h;
}

int64_t cvn_hash_i64(int64_t v) {
  uint64_t x = (uint64_t)v;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdULL;
  x ^= x >> 33;
  x *= 0xc4ceb9fe1a85ec53ULL;
  x ^= x >> 33;
  return (int64_t)(x & 0x7fffffffffffffffULL);
}

int64_t cvn_hash_ptr(void *p) {
  return cvn_hash_i64((int64_t)(intptr_t)p);
}

int64_t cvn_hash_string(cvn_string s) {
  int64_t n = s.len > 0 ? s.len : 0;
  const unsigned char *p = (const unsigned char *)s.ptr;
  if (p == NULL)
    n = 0;
  return (int64_t)(cvn_hash_fnv1a(p, n) & 0x7fffffffffffffffULL);
}
