/* CSPRNG: Windows rand_s (RtlGenRandom), POSIX /dev/urandom.
 *
 * Никаких rand()/time()/SQLite-fallback: если OS-источник недоступен,
 * возвращается CVN_ERR_IO.
 */
#define _WIN32_WINNT 0x0601
#ifdef _WIN32
#define _CRT_RAND_S
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_random.h"
#include "cvnrt_internal.h"

#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#include <stdlib.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#endif

static cvn_result_i64 i64_ok(int64_t v) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = v;
  return r;
}

static cvn_result_i64 i64_err(cvn_error e) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

cvn_error cvn_random_bytes(uint8_t *buf, int64_t n) {
  if (n < 0 || (n > 0 && buf == NULL))
    return make_error(CVN_ERR_INVALID, 0);
  if (n == 0)
    return make_error(CVN_OK, 0);

#ifdef _WIN32
  {
    uint8_t *p = buf;
    int64_t left = n;
    while (left > 0) {
      unsigned int v = 0;
      size_t take;
      if (rand_s(&v) != 0)
        return make_error(CVN_ERR_IO, 0);
      take = left < 4 ? (size_t)left : 4u;
      memcpy(p, &v, take);
      p += take;
      left -= (int64_t)take;
    }
  }
#else
  {
    int fd;
    uint8_t *p = buf;
    int64_t left = n;
    do {
      fd = open("/dev/urandom", O_RDONLY);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0)
      return make_error(CVN_ERR_IO, (uintptr_t)errno);
    while (left > 0) {
      ssize_t got = read(fd, p, (size_t)left);
      if (got < 0) {
        int e = errno;
        if (e == EINTR)
          continue;
        (void)close(fd);
        return make_error(CVN_ERR_IO, (uintptr_t)e);
      }
      if (got == 0) {
        (void)close(fd);
        return make_error(CVN_ERR_IO, 0);
      }
      p += got;
      left -= (int64_t)got;
    }
    (void)close(fd);
  }
#endif
  return make_error(CVN_OK, 0);
}

cvn_result_i64 cvn_random_i64(void) {
  int64_t v = 0;
  cvn_error e = cvn_random_bytes((uint8_t *)&v, (int64_t)sizeof v);
  if (e.code != CVN_OK)
    return i64_err(e);
  return i64_ok(v);
}

cvn_result_string cvn_random_str_from_bytes(cvn_allocator a,
                                            const uint8_t *p, int64_t n) {
  if (n < 0 || (n > 0 && p == NULL))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  return cvn_str_from_bytes_len(a, (const char *)p, n);
}
