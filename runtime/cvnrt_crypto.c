/* Криптографические хэши: SHA-1 (RFC 3174).
 *
 * Чистый C11 без OS-зависимостей: один блок дайджеста, никакого streaming
 * состояния наружу. Дайджест возвращается как cvn_string (20 байт, NUL внутри
 * допустим), hex-форма — как cvn_string из 40 символов.
 */
#include "cvnrt_crypto.h"
#include "cvnrt_internal.h"

#include <string.h>

static uint32_t rol32(uint32_t x, unsigned n) {
  return (uint32_t)((x << n) | (x >> (32u - n)));
}

static void sha1_compress(uint32_t h[5], const uint8_t block[64]) {
  uint32_t w[80];
  uint32_t a, b, c, d, e;
  int i;

  for (i = 0; i < 16; i++) {
    w[i] = ((uint32_t)block[i * 4] << 24) |
           ((uint32_t)block[i * 4 + 1] << 16) |
           ((uint32_t)block[i * 4 + 2] << 8) |
           (uint32_t)block[i * 4 + 3];
  }
  for (i = 16; i < 80; i++)
    w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);

  a = h[0];
  b = h[1];
  c = h[2];
  d = h[3];
  e = h[4];
  for (i = 0; i < 80; i++) {
    uint32_t f, k, t;
    if (i < 20) {
      f = (b & c) | ((~b) & d);
      k = 0x5A827999u;
    } else if (i < 40) {
      f = b ^ c ^ d;
      k = 0x6ED9EBA1u;
    } else if (i < 60) {
      f = (b & c) | (b & d) | (c & d);
      k = 0x8F1BBCDCu;
    } else {
      f = b ^ c ^ d;
      k = 0xCA62C1D6u;
    }
    t = rol32(a, 5) + f + e + k + w[i];
    e = d;
    d = c;
    c = rol32(b, 30);
    b = a;
    a = t;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
}

static cvn_error sha1_digest(const uint8_t *p, int64_t n, uint8_t out[20]) {
  uint32_t h[5] = {0x67452301u, 0xEFCDAB89u, 0x98BADCFEu,
                   0x10325476u, 0xC3D2E1F0u};
  uint8_t tail[128];
  uint64_t bits;
  int64_t left;
  size_t tl;
  int i;

  if (n < 0 || (n > 0 && p == NULL))
    return make_error(CVN_ERR_INVALID, 0);
  if ((uint64_t)n > (UINT64_MAX / 8u))
    return make_error(CVN_ERR_INVALID, 0);
  bits = (uint64_t)n * 8u;

  left = n;
  while (left >= 64) {
    sha1_compress(h, p);
    p += 64;
    left -= 64;
  }

  tl = (size_t)left;
  if (tl > 0)
    memcpy(tail, p, tl);
  tail[tl++] = 0x80;
  if (tl > 56) {
    memset(tail + tl, 0, 64 - tl);
    sha1_compress(h, tail);
    tl = 0;
  }
  memset(tail + tl, 0, 56 - tl);
  for (i = 0; i < 8; i++)
    tail[56 + i] = (uint8_t)(bits >> (56 - 8 * i));
  sha1_compress(h, tail);

  for (i = 0; i < 5; i++) {
    out[i * 4] = (uint8_t)(h[i] >> 24);
    out[i * 4 + 1] = (uint8_t)(h[i] >> 16);
    out[i * 4 + 2] = (uint8_t)(h[i] >> 8);
    out[i * 4 + 3] = (uint8_t)h[i];
  }
  return make_error(CVN_OK, 0);
}

cvn_result_string cvn_sha1(cvn_allocator a, const uint8_t *p, int64_t n) {
  uint8_t d[20];
  cvn_error e = sha1_digest(p, n, d);
  if (e.code != CVN_OK)
    return error_result(e);
  return cvn_str_from_bytes_len(a, (const char *)d, 20);
}

cvn_result_string cvn_sha1_hex(cvn_allocator a, const uint8_t *p, int64_t n) {
  static const char hex[] = "0123456789abcdef";
  uint8_t d[20];
  char out[40];
  cvn_error e;
  int i;

  e = sha1_digest(p, n, d);
  if (e.code != CVN_OK)
    return error_result(e);
  for (i = 0; i < 20; i++) {
    out[i * 2] = hex[d[i] >> 4];
    out[i * 2 + 1] = hex[d[i] & 0x0Fu];
  }
  return cvn_str_from_bytes_len(a, out, 40);
}
