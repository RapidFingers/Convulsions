/* C-юнит crypto: SHA-1 по векторам FIPS 180-1/RFC 3174 и hex-форма. */
#include "cvnrt_crypto.h"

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

static void check_hex(cvn_allocator a, const void *data, int64_t n,
                      const char *want, const char *msg) {
  cvn_result_string r =
      cvn_sha1_hex(a, (const uint8_t *)data, n);
  CHECK(r.tag == 0u, msg);
  if (r.tag != 0u)
    return;
  CHECK(r.u.ok.len == 40, msg);
  CHECK(memcmp(r.u.ok.ptr, want, 40) == 0, msg);
  cvn_str_destroy(&r.u.ok);
}

int main(void) {
  cvn_allocator a = cvn_c_allocator();
  cvn_result_string r;
  uint8_t big[1000];

  cvn_rt_init();

  check_hex(a, NULL, 0, "da39a3ee5e6b4b0d3255bfef95601890afd80709",
            "sha1 empty");
  check_hex(a, "abc", 3, "a9993e364706816aba3e25717850c26c9cd0d89d",
            "sha1 abc");
  check_hex(a, "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
            56, "84983e441c3bd26ebaae4aa1f95129e5e54670f1", "sha1 56 bytes");
  check_hex(a, "abcdefghijklmnopqrstuvwxyz0123456789"
               "ABCDEFGHIJKLMNOPQRSTUVWXY",
            61, "aab3e756c3301ec5d8bdfe1d0af3c49bc9e6151d", "sha1 61 bytes");

  memset(big, 'a', sizeof big);
  check_hex(a, big, 1000, "291e9a6c66994949b57ba5e650361e98fc36b1ba",
            "sha1 1000 bytes");

  {
    static const uint8_t with_nul[3] = {0x61, 0x00, 0x62};
    check_hex(a, with_nul, 3, "4a3dec2d1f8245280855c42db0ee4239f917fdb8",
              "sha1 embedded NUL");
  }

  /* Дайджест — 20 байт, NUL внутри допустим. */
  {
    static const uint8_t with_nul[3] = {0x61, 0x00, 0x62};
    r = cvn_sha1(a, with_nul, 3);
    CHECK(r.tag == 0u, "sha1 digest");
    if (r.tag == 0u) {
      CHECK(r.u.ok.len == 20, "sha1 digest length");
      CHECK((unsigned char)r.u.ok.ptr[20] == 0u, "sha1 digest NUL-terminated");
      cvn_str_destroy(&r.u.ok);
    }
  }

  r = cvn_sha1(a, NULL, 1);
  CHECK(r.tag == 1u, "sha1(NULL,1) invalid");
  r = cvn_sha1(a, NULL, -1);
  CHECK(r.tag == 1u, "sha1(NULL,-1) invalid");
  r = cvn_sha1_hex(a, NULL, 1);
  CHECK(r.tag == 1u, "sha1_hex(NULL,1) invalid");

  if (failures != 0) {
    fprintf(stderr, "c-crypto-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-crypto-ok\n");
  return 0;
}
