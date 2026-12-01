/* UTF-8 и Rune. */
#include "cvnrt_internal.h"

#include <stdint.h>
#include <string.h>

/* ---------------------------------------------------------------- UTF-8 --- */

static bool cvn_rune_is_scalar(uint32_t r) {
  return r <= 0x10FFFFu && !(r >= 0xD800u && r <= 0xDFFFu);
}

/* 1 — валидная последовательность; 0 — невалидная (out=U+FFFD, width=1). */
static int cvn_utf8_decode(const unsigned char *p, int64_t len, int64_t i,
                           uint32_t *out, int64_t *width) {
  unsigned char b0, b1, b2, b3;
  *out = 0xFFFDu;
  *width = 1;
  if (p == NULL || i < 0 || i >= len)
    return 0;
  b0 = p[i];
  if (b0 < 0x80u) {
    *out = b0;
    return 1;
  }
  if (b0 >= 0xC2u && b0 <= 0xDFu) {
    if (i + 1 >= len)
      return 0;
    b1 = p[i + 1];
    if ((b1 & 0xC0u) != 0x80u)
      return 0;
    *out = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(b1 & 0x3Fu);
    *width = 2;
    return 1;
  }
  if (b0 >= 0xE0u && b0 <= 0xEFu) {
    if (i + 2 >= len)
      return 0;
    b1 = p[i + 1];
    b2 = p[i + 2];
    if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u)
      return 0;
    if (b0 == 0xE0u && b1 < 0xA0u)
      return 0; /* overlong */
    if (b0 == 0xEDu && b1 >= 0xA0u)
      return 0; /* surrogate */
    *out = ((uint32_t)(b0 & 0x0Fu) << 12) |
           ((uint32_t)(b1 & 0x3Fu) << 6) | (uint32_t)(b2 & 0x3Fu);
    *width = 3;
    return 1;
  }
  if (b0 >= 0xF0u && b0 <= 0xF4u) {
    if (i + 3 >= len)
      return 0;
    b1 = p[i + 1];
    b2 = p[i + 2];
    b3 = p[i + 3];
    if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u ||
        (b3 & 0xC0u) != 0x80u)
      return 0;
    if (b0 == 0xF0u && b1 < 0x90u)
      return 0; /* overlong */
    if (b0 == 0xF4u && b1 > 0x8Fu)
      return 0; /* > U+10FFFF */
    *out = ((uint32_t)(b0 & 0x07u) << 18) |
           ((uint32_t)(b1 & 0x3Fu) << 12) |
           ((uint32_t)(b2 & 0x3Fu) << 6) | (uint32_t)(b3 & 0x3Fu);
    *width = 4;
    return 1;
  }
  return 0;
}

bool cvn_utf8_validate(cvn_string s) {
  int64_t i = 0;
  if (s.len < 0 || (s.len > 0 && s.ptr == NULL))
    return false;
  while (i < s.len) {
    uint32_t r;
    int64_t w;
    if (!cvn_utf8_decode((const unsigned char *)s.ptr, s.len, i, &r, &w))
      return false;
    i += w;
  }
  return true;
}

static cvn_result_u32 err_u32(int32_t code) {
  cvn_result_u32 res;
  memset(&res, 0, sizeof res);
  res.tag = 1u;
  res.u.err = make_error(code, 0);
  return res;
}

static cvn_result_i64 err_i64(int32_t code) {
  cvn_result_i64 res;
  memset(&res, 0, sizeof res);
  res.tag = 1u;
  res.u.err = make_error(code, 0);
  return res;
}

cvn_result_u32 cvn_str_rune_at(cvn_string s, int64_t byte_idx) {
  uint32_t r;
  int64_t w;
  cvn_result_u32 res;
  if (s.len < 0 || byte_idx < 0 || byte_idx >= s.len)
    return err_u32(CVN_ERR_BOUNDS);
  if (!cvn_utf8_decode((const unsigned char *)s.ptr, s.len, byte_idx, &r, &w))
    return err_u32(CVN_ERR_INVALID);
  memset(&res, 0, sizeof res);
  res.tag = 0u;
  res.u.ok = r;
  return res;
}

cvn_result_i64 cvn_str_rune_offset(cvn_string s, int64_t rune_idx) {
  int64_t i = 0;
  int64_t k = 0;
  cvn_result_i64 res;
  if (rune_idx < 0 || s.len < 0)
    return err_i64(CVN_ERR_BOUNDS);
  while (k < rune_idx) {
    uint32_t r;
    int64_t w;
    if (i >= s.len)
      return err_i64(CVN_ERR_BOUNDS);
    if (!cvn_utf8_decode((const unsigned char *)s.ptr, s.len, i, &r, &w))
      return err_i64(CVN_ERR_INVALID);
    i += w;
    k++;
  }
  memset(&res, 0, sizeof res);
  res.tag = 0u;
  res.u.ok = i;
  return res;
}

int64_t cvn_str_rune_len(cvn_string s) {
  int64_t i = 0;
  int64_t n = 0;
  if (s.len < 0)
    return 0;
  while (i < s.len) {
    uint32_t r;
    int64_t w;
    (void)cvn_utf8_decode((const unsigned char *)s.ptr, s.len, i, &r, &w);
    i += w;
    n++;
  }
  return n;
}

cvn_result_u32 cvn_rune_checked(int64_t x) {
  cvn_result_u32 res;
  if (x < 0 || x > 0x10FFFF)
    return err_u32(CVN_ERR_INVALID);
  if (!cvn_rune_is_scalar((uint32_t)x))
    return err_u32(CVN_ERR_INVALID);
  memset(&res, 0, sizeof res);
  res.tag = 0u;
  res.u.ok = (uint32_t)x;
  return res;
}

cvn_result_string cvn_str_from_rune(cvn_allocator a, uint32_t r) {
  unsigned char buf[4];
  int n;
  char *p;
  cvn_result_string res;
  if (!cvn_rune_is_scalar(r))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (r < 0x80u) {
    buf[0] = (unsigned char)r;
    n = 1;
  } else if (r < 0x800u) {
    buf[0] = (unsigned char)(0xC0u | (r >> 6));
    buf[1] = (unsigned char)(0x80u | (r & 0x3Fu));
    n = 2;
  } else if (r < 0x10000u) {
    buf[0] = (unsigned char)(0xE0u | (r >> 12));
    buf[1] = (unsigned char)(0x80u | ((r >> 6) & 0x3Fu));
    buf[2] = (unsigned char)(0x80u | (r & 0x3Fu));
    n = 3;
  } else {
    buf[0] = (unsigned char)(0xF0u | (r >> 18));
    buf[1] = (unsigned char)(0x80u | ((r >> 12) & 0x3Fu));
    buf[2] = (unsigned char)(0x80u | ((r >> 6) & 0x3Fu));
    buf[3] = (unsigned char)(0x80u | (r & 0x3Fu));
    n = 4;
  }
  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return error_result(make_error(CVN_ERR_NO_ALLOC, 0));
  p = (char *)a.vtable->alloc(a.state, (size_t)n + 1, 1);
  if (p == NULL)
    return error_result(make_error(CVN_ERR_OOM, 0));
  memcpy(p, buf, (size_t)n);
  p[n] = '\0';
  memset(&res, 0, sizeof res);
  res.tag = 0u;
  res.u.ok.ptr = p;
  res.u.ok.len = n;
  res.u.ok.cap = n + 1;
  res.u.ok.alloc = a;
  return res;
}