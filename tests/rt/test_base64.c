/* C-юнит base64: векторы RFC 4648, бинарные данные, строгий разбор. */
#include "cvnrt_base64.h"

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

static void check_enc(cvn_allocator a, const void *data, int64_t n,
                      const char *want, const char *msg) {
  cvn_result_string r =
      cvn_base64_encode(a, (const uint8_t *)data, n);
  CHECK(r.tag == 0u, msg);
  if (r.tag != 0u)
    return;
  CHECK(r.u.ok.len == (int64_t)strlen(want), msg);
  CHECK(memcmp(r.u.ok.ptr, want, (size_t)r.u.ok.len) == 0, msg);
  cvn_str_destroy(&r.u.ok);
}

static void check_dec(cvn_allocator a, const char *text, const void *want,
                      int64_t want_n, const char *msg) {
  cvn_result_string r =
      cvn_base64_decode(a, (const uint8_t *)text, (int64_t)strlen(text));
  CHECK(r.tag == 0u, msg);
  if (r.tag != 0u)
    return;
  CHECK(r.u.ok.len == want_n, msg);
  if (want_n > 0)
    CHECK(memcmp(r.u.ok.ptr, want, (size_t)want_n) == 0, msg);
  cvn_str_destroy(&r.u.ok);
}

static void check_bad(cvn_allocator a, const char *text, const char *msg) {
  cvn_result_string r =
      cvn_base64_decode(a, (const uint8_t *)text, (int64_t)strlen(text));
  CHECK(r.tag == 1u, msg);
  if (r.tag == 1u)
    CHECK(r.u.err.code == CVN_ERR_INVALID, msg);
}

int main(void) {
  cvn_allocator a = cvn_c_allocator();
  cvn_result_string r;
  static const uint8_t bin[4] = {0x00, 0x01, 0x02, 0xFF};

  cvn_rt_init();

  check_enc(a, NULL, 0, "", "encode empty");
  check_enc(a, "f", 1, "Zg==", "encode f");
  check_enc(a, "fo", 2, "Zm8=", "encode fo");
  check_enc(a, "foo", 3, "Zm9v", "encode foo");
  check_enc(a, "foob", 4, "Zm9vYg==", "encode foob");
  check_enc(a, "fooba", 5, "Zm9vYmE=", "encode fooba");
  check_enc(a, "foobar", 6, "Zm9vYmFy", "encode foobar");
  check_enc(a, bin, 4, "AAEC/w==", "encode binary");

  check_dec(a, "", NULL, 0, "decode empty");
  check_dec(a, "Zg==", "f", 1, "decode f");
  check_dec(a, "Zm8=", "fo", 2, "decode fo");
  check_dec(a, "Zm9v", "foo", 3, "decode foo");
  check_dec(a, "Zm9vYmFy", "foobar", 6, "decode foobar");
  check_dec(a, "AAEC/w==", bin, 4, "decode binary");

  r = cvn_base64_decode(a, (const uint8_t *)"Zg==", 4);
  CHECK(r.tag == 0u && r.u.ok.len == 1 && r.u.ok.ptr[0] == 'f',
        "decode returns one byte");
  if (r.tag == 0u)
    cvn_str_destroy(&r.u.ok);

  check_bad(a, "A", "bad length");
  check_bad(a, "AA=A", "padding in middle");
  check_bad(a, "****", "bad alphabet");
  check_bad(a, "AA===", "too much padding");
  check_bad(a, "AAAA ", "trailing space");
  check_bad(a, "AA\nAA", "newline inside");
  check_bad(a, "=AAA", "padding first");

  r = cvn_base64_encode(a, NULL, 1);
  CHECK(r.tag == 1u, "encode(NULL,1) invalid");
  r = cvn_base64_decode(a, NULL, 4);
  CHECK(r.tag == 1u, "decode(NULL,4) invalid");

  if (failures != 0) {
    fprintf(stderr, "c-base64-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-base64-ok\n");
  return 0;
}
