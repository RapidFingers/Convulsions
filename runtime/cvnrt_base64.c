/* Base64 (RFC 4648): кодирование/строгое декодирование.
 *
 * Без переносов строк; алфавит A-Z a-z 0-9 + / и '=' только в конце.
 * Декодер не проверяет незначащие биты последней четвёрки (RFC это допускает),
 * но отвергает пробелы, неверную длину и padding не на месте.
 */
#include "cvnrt_base64.h"
#include "cvnrt_internal.h"

#include <string.h>

static const char b64_alphabet[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static int b64_value(uint8_t c) {
  if (c >= 'A' && c <= 'Z')
    return (int)(c - 'A');
  if (c >= 'a' && c <= 'z')
    return (int)(c - 'a') + 26;
  if (c >= '0' && c <= '9')
    return (int)(c - '0') + 52;
  if (c == '+')
    return 62;
  if (c == '/')
    return 63;
  return -1;
}

cvn_result_string cvn_base64_encode(cvn_allocator a, const uint8_t *p,
                                    int64_t n) {
  cvn_result_ptr buf;
  cvn_result_string s;
  uint8_t *out;
  int64_t out_len;
  int64_t i, j;

  if (n < 0 || (n > 0 && p == NULL))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (n > ((int64_t)1 << 40))
    return error_result(make_error(CVN_ERR_BOUNDS, 0));
  out_len = ((n + 2) / 3) * 4;
  if (out_len == 0)
    return cvn_str_from_bytes_len(a, "", 0);

  buf = cvn_alloc_bytes(a, out_len);
  if (buf.tag != 0u)
    return error_result(buf.u.err);
  out = (uint8_t *)buf.u.ok;

  j = 0;
  i = 0;
  while (i + 2 < n) {
    uint32_t v = ((uint32_t)p[i] << 16) | ((uint32_t)p[i + 1] << 8) |
                 (uint32_t)p[i + 2];
    out[j] = (uint8_t)b64_alphabet[(v >> 18) & 0x3Fu];
    out[j + 1] = (uint8_t)b64_alphabet[(v >> 12) & 0x3Fu];
    out[j + 2] = (uint8_t)b64_alphabet[(v >> 6) & 0x3Fu];
    out[j + 3] = (uint8_t)b64_alphabet[v & 0x3Fu];
    i += 3;
    j += 4;
  }
  if (n - i == 1) {
    uint32_t v = (uint32_t)p[i] << 16;
    out[j] = (uint8_t)b64_alphabet[(v >> 18) & 0x3Fu];
    out[j + 1] = (uint8_t)b64_alphabet[(v >> 12) & 0x3Fu];
    out[j + 2] = '=';
    out[j + 3] = '=';
  } else if (n - i == 2) {
    uint32_t v = ((uint32_t)p[i] << 16) | ((uint32_t)p[i + 1] << 8);
    out[j] = (uint8_t)b64_alphabet[(v >> 18) & 0x3Fu];
    out[j + 1] = (uint8_t)b64_alphabet[(v >> 12) & 0x3Fu];
    out[j + 2] = (uint8_t)b64_alphabet[(v >> 6) & 0x3Fu];
    out[j + 3] = '=';
  }

  s = cvn_str_from_bytes_len(a, (const char *)out, out_len);
  cvn_free_bytes(a, out, out_len);
  return s;
}

cvn_result_string cvn_base64_decode(cvn_allocator a, const uint8_t *p,
                                    int64_t n) {
  cvn_result_ptr buf;
  cvn_result_string s;
  uint8_t *out;
  int64_t out_len;
  int64_t i, j;
  int64_t pad = 0;

  if (n < 0 || (n > 0 && p == NULL))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (n == 0)
    return cvn_str_from_bytes_len(a, "", 0);
  if (n % 4 != 0)
    return error_result(make_error(CVN_ERR_INVALID, 0));

  if (p[n - 1] == '=')
    pad = 1;
  if (n >= 2 && p[n - 2] == '=')
    pad = 2;
  if (pad > 0 && n < 4)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  /* '=' допустим только в последних pad позициях */
  for (i = 0; i < n - pad; i++) {
    if (p[i] == '=' || b64_value((uint8_t)p[i]) < 0)
      return error_result(make_error(CVN_ERR_INVALID, 0));
  }
  for (i = n - pad; i < n; i++) {
    if (p[i] != '=')
      return error_result(make_error(CVN_ERR_INVALID, 0));
  }
  if (pad == 1 && p[n - 2] == '=')
    return error_result(make_error(CVN_ERR_INVALID, 0));

  out_len = (n / 4) * 3 - pad;
  if (out_len == 0)
    return cvn_str_from_bytes_len(a, "", 0);

  buf = cvn_alloc_bytes(a, out_len);
  if (buf.tag != 0u)
    return error_result(buf.u.err);
  out = (uint8_t *)buf.u.ok;

  j = 0;
  i = 0;
  while (i + 4 <= n) {
    int v0 = b64_value((uint8_t)p[i]);
    int v1 = b64_value((uint8_t)p[i + 1]);
    int v2 = p[i + 2] == '=' ? 0 : b64_value((uint8_t)p[i + 2]);
    int v3 = p[i + 3] == '=' ? 0 : b64_value((uint8_t)p[i + 3]);
    uint32_t v;
    if (v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0) {
      cvn_free_bytes(a, out, out_len);
      return error_result(make_error(CVN_ERR_INVALID, 0));
    }
    v = ((uint32_t)v0 << 18) | ((uint32_t)v1 << 12) | ((uint32_t)v2 << 6) |
        (uint32_t)v3;
    if (j < out_len)
      out[j++] = (uint8_t)(v >> 16);
    if (j < out_len)
      out[j++] = (uint8_t)(v >> 8);
    if (j < out_len)
      out[j++] = (uint8_t)v;
    i += 4;
  }

  s = cvn_str_from_bytes_len(a, (const char *)out, out_len);
  cvn_free_bytes(a, out, out_len);
  return s;
}
