/* C-юнит WebSocket-кодека: заголовки, canonical-длины, маска, ошибки. */
#include "cvnrt_ws.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static void expect_head(const uint8_t *h, int64_t n, int64_t want_len,
                        int64_t want_payload, const char *msg) {
  CHECK(cvn_ws_head_len(h, n) == want_len, msg);
  CHECK(cvn_ws_head_payload(h, n) == want_payload, msg);
}

int main(void) {
  static const uint8_t mask[4] = {0x37, 0xFA, 0x21, 0x3D};
  static const uint8_t rfc_masked[6] = {0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D};
  static const uint8_t rfc_payload[5] = {0x7F, 0x9F, 0x4D, 0x51, 0x58};
  uint8_t hdr[16];
  uint8_t payload[8];
  int64_t n;
  cvn_error e;

  cvn_rt_init();

  /* canonical-заголовки без маски */
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 1, 0, 1, 0, NULL);
  CHECK(n == 2 && hdr[0] == 0x81 && hdr[1] == 0x00, "head text len 0");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 1, 5, 1, 0, NULL);
  CHECK(n == 2 && hdr[1] == 0x05, "head text len 5");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 2, 125, 1, 0, NULL);
  CHECK(n == 2 && hdr[1] == 0x7D, "head binary len 125");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 1, 126, 1, 0, NULL);
  CHECK(n == 4 && hdr[1] == 0x7E && hdr[2] == 0x00 && hdr[3] == 0x7E,
        "head text len 126");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 1, 65535, 1, 0, NULL);
  CHECK(n == 4 && hdr[2] == 0xFF && hdr[3] == 0xFF, "head len 65535");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 2, 65536, 1, 0, NULL);
  CHECK(n == 10 && hdr[1] == 0x7F && hdr[7] == 0x01 && hdr[8] == 0x00,
        "head len 65536");
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 9, 2, 1, 0, NULL);
  CHECK(n == 2 && hdr[0] == 0x89, "head ping len 2");

  /* маскированный заголовок и разбор */
  n = cvn_ws_put_head(hdr, (int64_t)sizeof hdr, 1, 5, 1, 1, mask);
  CHECK(n == 6, "head masked len");
  CHECK(memcmp(hdr, rfc_masked, sizeof rfc_masked) == 0, "head masked bytes");
  expect_head(hdr, n, 6, 5, "parse masked header");
  CHECK(cvn_ws_head_fin(hdr) == 1, "parse fin");
  CHECK(cvn_ws_head_opcode(hdr) == 1, "parse opcode");
  CHECK(cvn_ws_head_masked(hdr) == 1, "parse masked");

  memcpy(payload, "Hello", 5);
  e = cvn_ws_apply_mask(payload, 5, hdr, n);
  CHECK(e.code == CVN_OK, "apply mask");
  CHECK(memcmp(payload, rfc_payload, 5) == 0, "apply mask RFC vector");
  e = cvn_ws_apply_mask(payload, 5, hdr, n);
  CHECK(e.code == CVN_OK, "apply mask twice");
  CHECK(memcmp(payload, "Hello", 5) == 0, "apply mask restores");

  e = cvn_ws_apply_mask(payload, 5, hdr, 2);
  CHECK(e.code == CVN_ERR_INVALID, "apply mask without key invalid");
  e = cvn_ws_apply_mask(NULL, 5, hdr, n);
  CHECK(e.code == CVN_ERR_INVALID, "apply mask NULL invalid");

  /* протокольные ошибки */
  expect_head((const uint8_t *)"\x81", 1, -1, -1, "short header");
  expect_head((const uint8_t *)"\x81\x7E\x00", 3, -1, -1, "short length");
  expect_head((const uint8_t *)"\xC1\x00", 2, -2, -2, "rsv bits set");
  expect_head((const uint8_t *)"\x83\x00", 2, -2, -2, "bad opcode");
  expect_head((const uint8_t *)"\x08\x00", 2, -2, -2, "control not fin");
  expect_head((const uint8_t *)"\x89\x7E\x00\x02", 4, -2, -2,
              "control too long");
  expect_head((const uint8_t *)"\x81\x7E\x00\x05", 4, -2, -2,
              "non canonical 16-bit len");
  expect_head((const uint8_t *)"\x81\x7F\x80\x00\x00\x00\x00\x00\x00\x00",
              10, -2, -2, "high bit in 64-bit len");
  expect_head((const uint8_t *)"\x81\x7F\x00\x00\x00\x00\x00\x01\x00\x00",
              10, 10, 65536, "64-bit len ok");

  /* put_head: ошибки */
  CHECK(cvn_ws_put_head(hdr, 1, 1, 0, 1, 0, NULL) == -1, "cap too small");
  CHECK(cvn_ws_put_head(hdr, 16, 3, 0, 1, 0, NULL) == -1, "bad opcode put");
  CHECK(cvn_ws_put_head(hdr, 16, 1, 0, 2, 0, NULL) == -1, "bad fin put");
  CHECK(cvn_ws_put_head(hdr, 16, 1, 0, 1, 1, NULL) == -1,
        "masked without key");
  CHECK(cvn_ws_put_head(hdr, 16, 1, -1, 1, 0, NULL) == -1,
        "negative len put");

  if (failures != 0) {
    fprintf(stderr, "c-ws-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-ws-ok\n");
  return 0;
}
