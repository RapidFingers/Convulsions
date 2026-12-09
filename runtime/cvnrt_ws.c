/* WebSocket (RFC 6455): кадровый кодек без I/O.
 *
 * Разбор заголовка, каноничная длина, маскирование payload и сборка
 * серверного/клиентского заголовка. Сокеты, фибры и handshake — в core/fiber/http.
 */
#include "cvnrt_ws.h"
#include "cvnrt_internal.h"

#include <string.h>

static int ws_opcode_ok(int32_t opcode) {
  return opcode == 0 || opcode == 1 || opcode == 2 || opcode == 8 ||
         opcode == 9 || opcode == 10;
}

static int64_t read_be(const uint8_t *p, int bytes) {
  int64_t v = 0;
  int i;
  for (i = 0; i < bytes; i++)
    v = (v << 8) | (int64_t)p[i];
  return v;
}

static int64_t payload_len(const uint8_t *h, int64_t n, int *head_len) {
  int32_t opcode;
  int64_t len7;
  int64_t need;
  int64_t len;

  if (h == NULL || n < 0)
    return -2;
  if (n < 2)
    return -1;
  if ((h[0] & 0x70u) != 0u)
    return -2;
  opcode = (int32_t)(h[0] & 0x0Fu);
  if (!ws_opcode_ok(opcode))
    return -2;
  len7 = (int64_t)(h[1] & 0x7Fu);
  if (opcode >= 8) {
    if ((h[0] & 0x80u) == 0u || len7 > 125)
      return -2;
  }
  need = 2;
  if (len7 == 126)
    need += 2;
  else if (len7 == 127)
    need += 8;
  if ((h[1] & 0x80u) != 0u)
    need += 4;
  if (n < need)
    return -1;

  if (len7 == 126) {
    len = read_be(h + 2, 2);
    if (len < 126)
      return -2;
  } else if (len7 == 127) {
    if ((h[2] & 0x80u) != 0u)
      return -2;
    len = read_be(h + 2, 8);
    if (len < 65536)
      return -2;
  } else {
    len = len7;
  }
  if (head_len != NULL)
    *head_len = (int)need;
  return len;
}

int64_t cvn_ws_head_len(const uint8_t *h, int64_t n) {
  int hl = 0;
  int64_t len = payload_len(h, n, &hl);
  if (len < 0)
    return len;
  return hl;
}

int64_t cvn_ws_head_payload(const uint8_t *h, int64_t n) {
  return payload_len(h, n, NULL);
}

int32_t cvn_ws_head_fin(const uint8_t *h) {
  if (h == NULL)
    return 0;
  return (h[0] & 0x80u) != 0u ? 1 : 0;
}

int32_t cvn_ws_head_opcode(const uint8_t *h) {
  if (h == NULL)
    return 0;
  return (int32_t)(h[0] & 0x0Fu);
}

int32_t cvn_ws_head_masked(const uint8_t *h) {
  if (h == NULL)
    return 0;
  return (h[1] & 0x80u) != 0u ? 1 : 0;
}

cvn_error cvn_ws_apply_mask(uint8_t *p, int64_t n, const uint8_t *h,
                            int64_t head_len) {
  const uint8_t *key;
  int64_t i;

  if (n < 0 || (n > 0 && p == NULL) || h == NULL || head_len < 2)
    return make_error(CVN_ERR_INVALID, 0);
  if ((h[1] & 0x80u) == 0u)
    return make_error(CVN_ERR_INVALID, 0);
  if (head_len < 6)
    return make_error(CVN_ERR_INVALID, 0);
  key = h + head_len - 4;
  for (i = 0; i < n; i++)
    p[i] ^= key[i & 3];
  return make_error(CVN_OK, 0);
}

int64_t cvn_ws_put_head(uint8_t *out, int64_t cap, int32_t opcode, int64_t len,
                        int32_t fin, int32_t masked, const uint8_t *mask4) {
  int64_t need;
  int64_t pos;

  if (out == NULL || cap < 2 || len < 0)
    return -1;
  if (!ws_opcode_ok(opcode) || (fin != 0 && fin != 1) ||
      (masked != 0 && masked != 1))
    return -1;
  if (masked != 0 && mask4 == NULL)
    return -1;
  need = 2 + (len < 126 ? 0 : (len <= 65535 ? 2 : 8)) + (masked != 0 ? 4 : 0);
  if (cap < need)
    return -1;

  out[0] = (uint8_t)((fin != 0 ? 0x80u : 0u) | (uint32_t)(opcode & 0x0F));
  if (len < 126) {
    out[1] = (uint8_t)((masked != 0 ? 0x80u : 0u) | (uint8_t)len);
    pos = 2;
  } else if (len <= 65535) {
    out[1] = (uint8_t)((masked != 0 ? 0x80u : 0u) | 126u);
    out[2] = (uint8_t)(len >> 8);
    out[3] = (uint8_t)len;
    pos = 4;
  } else {
    int i;
    out[1] = (uint8_t)((masked != 0 ? 0x80u : 0u) | 127u);
    for (i = 0; i < 8; i++)
      out[2 + i] = (uint8_t)((uint64_t)len >> (56 - 8 * i));
    pos = 10;
  }
  if (masked != 0) {
    memcpy(out + pos, mask4, 4);
    pos += 4;
  }
  return pos;
}
