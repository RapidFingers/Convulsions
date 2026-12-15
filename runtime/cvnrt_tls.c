/* TLS-транспорт на mbedtls: конфиги ролей, BIO поверх асинхронных сокетов.
 *
 * Каждое соединение получает собственные ssl/ssl_config/entropy/drbg, поэтому
 * рукопожатия разных фибер не делят состояние (наши фиберы мигрируют между
 * воркерами). Сертификаты и CA разбираются один раз и дальше только читаются.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_tls.h"
#include "cvnrt_net_internal.h"
#include "cvnrt_tls_internal.h"
#include "cvnrt_internal.h"

#include <mbedtls/version.h>

#if !defined(MBEDTLS_VERSION_MAJOR) || MBEDTLS_VERSION_MAJOR < 3
#error "нужен mbedtls 3.x: обновите библиотеку или укажите CVN_MBEDTLS_DIR"
#endif

#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/error.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CVN_TLS_PATH_MAX 1024
#define CVN_TLS_PEER_MAX 256
#define CVN_TLS_ERR_MAX 512

typedef struct cvn_tls_conn {
  mbedtls_ssl_context ssl;
  mbedtls_ssl_config conf;
  mbedtls_entropy_context entropy;
  mbedtls_ctr_drbg_context drbg;
  int64_t fd;
  int handshaked;
  size_t live_slot;
  char peer[CVN_TLS_PEER_MAX];
} cvn_tls_conn;

/* Конфигурация ролей — только чтение после init. */
static mbedtls_x509_crt g_server_cert;
static mbedtls_pk_context g_server_key;
static int g_server_ready = 0;

static mbedtls_x509_crt g_client_ca;
static int g_client_ca_ready = 0;
static int g_client_verify = 1;
static int g_client_ready = 0;

static atomic_flag g_init_lock = ATOMIC_FLAG_INIT;
static atomic_flag g_err_lock = ATOMIC_FLAG_INIT;
static char g_last_error[CVN_TLS_ERR_MAX];
static const char g_pers[] = "cvn-tls";

/* Реестр живых TLS-состояний: cvn_socket — value-тип, поэтому копия сокета
   может закрыться ещё раз после того, как соединение уже освобождено
   (например, HttpConn владеет сокетом и закрывает его сам). Повторный close
   по «мёртвому» указателю не должен освобождать память второй раз.
   Шардирован по хэшу указателя; индекс соединения хранится в live_slot. */
#define CVN_TLS_SHARDS 64
#define CVN_L1 ATOMIC_FLAG_INIT
#define CVN_L2 CVN_L1, CVN_L1
#define CVN_L4 CVN_L2, CVN_L2
#define CVN_L8 CVN_L4, CVN_L4
#define CVN_L16 CVN_L8, CVN_L8
#define CVN_L32 CVN_L16, CVN_L16
#define CVN_L64 CVN_L32, CVN_L32

typedef struct live_shard {
  cvn_tls_conn **items;
  size_t n;
  size_t cap;
} live_shard;

static live_shard g_shards[CVN_TLS_SHARDS];
static atomic_flag g_shard_lock[CVN_TLS_SHARDS] = {CVN_L64};

static void lock_enter(void) {
  while (atomic_flag_test_and_set(&g_init_lock)) {
  }
}

static void lock_leave(void) { atomic_flag_clear(&g_init_lock); }

static void err_enter(void) {
  while (atomic_flag_test_and_set(&g_err_lock)) {
  }
}

static void err_leave(void) { atomic_flag_clear(&g_err_lock); }

static size_t shard_of(const cvn_tls_conn *c) {
  uintptr_t x = (uintptr_t)c;
  x ^= x >> 16;
  x *= (uintptr_t)0x9E3779B97F4A7C15ull;
  x ^= x >> 32;
  return (size_t)(x & (CVN_TLS_SHARDS - 1));
}

static void shard_enter(size_t h) {
  while (atomic_flag_test_and_set(&g_shard_lock[h])) {
  }
}

static void shard_leave(size_t h) { atomic_flag_clear(&g_shard_lock[h]); }

/* --- реестр живых соединений --- */

static int live_add(cvn_tls_conn *c) {
  size_t h = shard_of(c);
  live_shard *sh = &g_shards[h];
  shard_enter(h);
  if (sh->n == sh->cap) {
    size_t nc = sh->cap == 0 ? 16 : sh->cap * 2;
    cvn_tls_conn **np =
        (cvn_tls_conn **)realloc(sh->items, nc * sizeof *np);
    if (np == NULL) {
      shard_leave(h);
      return 0;
    }
    sh->items = np;
    sh->cap = nc;
  }
  c->live_slot = sh->n;
  sh->items[sh->n++] = c;
  shard_leave(h);
  return 1;
}

/* 1 — соединение было живым и убрано из реестра; 0 — уже освобождено. */
static int live_take(cvn_tls_conn *c) {
  size_t h = shard_of(c);
  live_shard *sh = &g_shards[h];
  size_t slot;
  shard_enter(h);
  slot = c->live_slot;
  if (slot >= sh->n || sh->items[slot] != c) {
    shard_leave(h);
    return 0;
  }
  sh->n--;
  if (slot != sh->n) {
    cvn_tls_conn *moved = sh->items[sh->n];
    sh->items[slot] = moved;
    moved->live_slot = slot;
  }
  shard_leave(h);
  return 1;
}

static void remember_error_locked(int ret) {
  if (ret == 0) {
    g_last_error[0] = '\0';
    return;
  }
  /* В mbedtls 3.x mbedtls_strerror возвращает void. */
  mbedtls_strerror(ret, g_last_error, sizeof g_last_error);
  if (g_last_error[0] == '\0')
    (void)snprintf(g_last_error, sizeof g_last_error, "mbedtls error -0x%04x",
                   (unsigned)(0 - ret));
}

static void remember_error(int ret) {
  err_enter();
  remember_error_locked(ret);
  err_leave();
}

/* Копия cvn_string в NUL-терминированный буфер (для путей mbedtls). */
static int copy_path(cvn_string s, char *dst, size_t cap) {
  if (s.ptr == NULL || s.len <= 0 || s.len >= (int64_t)cap)
    return 0;
  memcpy(dst, s.ptr, (size_t)s.len);
  dst[s.len] = '\0';
  return 1;
}

static cvn_error tls_err(int32_t code) { return cvn_error_make(code); }

static cvn_string borrow_str(const char *p) {
  cvn_string s;
  memset(&s, 0, sizeof s);
  if (p == NULL)
    return cvn_str_empty;
  s.ptr = (char *)p;
  s.len = (int64_t)strlen(p);
  s.cap = s.len + 1;
  return s;
}

/* ------------------------------------------------------ BIO поверх сокета --- */

static int bio_send(void *ctx, const unsigned char *buf, size_t len) {
  cvn_tls_conn *c = (cvn_tls_conn *)ctx;
  int32_t code;
  if (c == NULL)
    return MBEDTLS_ERR_NET_SEND_FAILED;
  code = cvn_net_raw_write(c->fd, buf, (int64_t)len);
  if (code == CVN_OK)
    return (int)len;
  if (code == CVN_ERR_CLOSED || code == CVN_ERR_CANCELLED)
    return MBEDTLS_ERR_NET_CONN_RESET;
  return MBEDTLS_ERR_NET_SEND_FAILED;
}

static int bio_recv(void *ctx, unsigned char *buf, size_t len) {
  cvn_tls_conn *c = (cvn_tls_conn *)ctx;
  int64_t n;
  if (c == NULL)
    return MBEDTLS_ERR_NET_RECV_FAILED;
  n = cvn_net_raw_read(c->fd, buf, (int64_t)len);
  if (n == -CVN_ERR_CANCELLED || n == -CVN_ERR_CLOSED)
    return MBEDTLS_ERR_NET_CONN_RESET;
  if (n < 0)
    return MBEDTLS_ERR_NET_RECV_FAILED;
  if (n == 0)
    return MBEDTLS_ERR_NET_CONN_RESET; /* обрыв TCP без close_notify */
  return (int)n;
}

/* -------------------------------------------------- хуки для cvnrt_net.c --- */

static int64_t hooks_read(void *state, void *buf, int64_t max_bytes) {
  cvn_tls_conn *c = (cvn_tls_conn *)state;
  int ret;
  if (c == NULL || buf == NULL || max_bytes <= 0)
    return -CVN_ERR_INVALID;
  ret = mbedtls_ssl_read(&c->ssl, (unsigned char *)buf, (size_t)max_bytes);
  if (ret > 0)
    return ret;
  if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY)
    return -CVN_ERR_CLOSED; /* чистое закрытие */
  if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE)
    return -CVN_ERR_WOULD_BLOCK;
  return -CVN_ERR_IO; /* в т.ч. обрыв без close_notify */
}

static int32_t hooks_write(void *state, const void *buf, int64_t n) {
  cvn_tls_conn *c = (cvn_tls_conn *)state;
  const unsigned char *p = (const unsigned char *)buf;
  int64_t off = 0;
  if (c == NULL || (buf == NULL && n > 0) || n < 0)
    return CVN_ERR_INVALID;
  /* mbedtls_ssl_write пишет по одному TLS-рекорду и может вернуть меньше,
     чем просили: дописываем остаток. */
  while (off < n) {
    int ret = mbedtls_ssl_write(&c->ssl, p + off, (size_t)(n - off));
    if (ret > 0) {
      off += ret;
      continue;
    }
    if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE)
      continue; /* транспорт блокирующий: повтор безопасен */
    if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY)
      return CVN_ERR_CLOSED;
    remember_error(ret);
    return CVN_ERR_IO;
  }
  return CVN_OK;
}

static void conn_free(cvn_tls_conn *c) {
  if (c == NULL)
    return;
  if (c->handshaked)
    (void)mbedtls_ssl_close_notify(&c->ssl);
  mbedtls_ssl_free(&c->ssl);
  mbedtls_ssl_config_free(&c->conf);
  mbedtls_ctr_drbg_free(&c->drbg);
  mbedtls_entropy_free(&c->entropy);
  memset(c, 0, sizeof *c);
  free(c);
}

static int32_t hooks_close(void *state) {
  cvn_tls_conn *c = (cvn_tls_conn *)state;
  if (c == NULL)
    return CVN_OK;
  if (!live_take(c)) /* уже закрыто: копия сокета с устаревшим указателем */
    return CVN_OK;
  conn_free(c);
  return CVN_OK;
}

static int32_t hooks_shutdown_write(void *state) {
  cvn_tls_conn *c = (cvn_tls_conn *)state;
  if (c == NULL || !c->handshaked)
    return CVN_OK;
  /* В TLS половинного закрытия нет: отправляем close_notify. */
  (void)mbedtls_ssl_close_notify(&c->ssl);
  return CVN_OK;
}

static const cvn_tls_hooks g_hooks = {hooks_read, hooks_write, hooks_close,
                                      hooks_shutdown_write};

/* --------------------------------------------------------- инициализация --- */

cvn_error cvn_tls_server_init(cvn_string cert_file, cvn_string key_file) {
  char cert[CVN_TLS_PATH_MAX];
  char key[CVN_TLS_PATH_MAX];
  int ret;

  lock_enter();
  if (g_server_ready) {
    lock_leave();
    return tls_err(CVN_OK);
  }
  if (!copy_path(cert_file, cert, sizeof cert) ||
      !copy_path(key_file, key, sizeof key)) {
    lock_leave();
    return tls_err(CVN_ERR_INVALID);
  }
  mbedtls_x509_crt_init(&g_server_cert);
  mbedtls_pk_init(&g_server_key);
  ret = mbedtls_x509_crt_parse_file(&g_server_cert, cert);
  if (ret != 0)
    goto fail;
  ret = mbedtls_pk_parse_keyfile(&g_server_key, key, NULL, NULL, NULL);
  if (ret != 0)
    goto fail;
  g_server_ready = 1;
  cvn_net_set_tls_hooks(&g_hooks);
  remember_error(0);
  lock_leave();
  return tls_err(CVN_OK);

fail:
  remember_error(ret);
  mbedtls_pk_free(&g_server_key);
  mbedtls_x509_crt_free(&g_server_cert);
  lock_leave();
  return tls_err(CVN_ERR_INVALID);
}

cvn_error cvn_tls_client_init(cvn_string ca_file, bool verify) {
  char ca[CVN_TLS_PATH_MAX];
  int ret;

  lock_enter();
  if (ca_file.len > 0) {
    if (!copy_path(ca_file, ca, sizeof ca)) {
      lock_leave();
      return tls_err(CVN_ERR_INVALID);
    }
    if (!g_client_ca_ready) {
      mbedtls_x509_crt_init(&g_client_ca);
      ret = mbedtls_x509_crt_parse_file(&g_client_ca, ca);
      if (ret != 0) {
        remember_error(ret);
        mbedtls_x509_crt_free(&g_client_ca);
        lock_leave();
        return tls_err(CVN_ERR_INVALID);
      }
      g_client_ca_ready = 1;
    }
  }
  g_client_verify = verify ? 1 : 0;
  g_client_ready = 1;
  cvn_net_set_tls_hooks(&g_hooks);
  remember_error(0);
  lock_leave();
  return tls_err(CVN_OK);
}

/* ------------------------------------------------------- рукопожатия --- */

/* Копия subject пира в строку conn->peer (для tlsPeerName). */
static void capture_peer(cvn_tls_conn *c) {
  const mbedtls_x509_crt *crt = mbedtls_ssl_get_peer_cert(&c->ssl);
  int n;
  if (crt == NULL)
    return;
  n = mbedtls_x509_dn_gets(c->peer, sizeof c->peer, &crt->subject);
  if (n < 0)
    c->peer[0] = '\0';
}

static cvn_error map_handshake_error(cvn_tls_conn *c, int ret, int was_setup) {
  uint32_t vr = mbedtls_ssl_get_verify_result(&c->ssl);
  err_enter();
  remember_error_locked(ret);
  if (vr != 0)
    (void)mbedtls_x509_crt_verify_info(g_last_error, sizeof g_last_error,
                                       "verify: ", vr);
  err_leave();
  if (vr != 0)
    return tls_err(CVN_ERR_INVALID);
  if (ret == MBEDTLS_ERR_X509_CERT_VERIFY_FAILED ||
      ret == MBEDTLS_ERR_SSL_BAD_CERTIFICATE ||
      ret == MBEDTLS_ERR_SSL_FATAL_ALERT_MESSAGE)
    return tls_err(CVN_ERR_INVALID);
  if (ret == MBEDTLS_ERR_SSL_ALLOC_FAILED)
    return tls_err(CVN_ERR_OOM);
  if (was_setup)
    return tls_err(CVN_ERR_INVALID);
  return tls_err(CVN_ERR_IO);
}

/* Общая часть: создать конфиг+ssl, сделать handshake, повесить на сокет. */
static cvn_error tls_handshake(cvn_socket *s, const char *host, int server) {
  cvn_tls_conn *c;
  int ret;
  int setup_done = 0;

  if (s == NULL || s->fd < 0 || s->tls != NULL)
    return tls_err(CVN_ERR_INVALID);
  if (server ? !g_server_ready : !g_client_ready)
    return tls_err(CVN_ERR_INVALID);

  c = (cvn_tls_conn *)calloc(1, sizeof *c);
  if (c == NULL)
    return tls_err(CVN_ERR_OOM);
  c->fd = s->fd;
  mbedtls_ssl_init(&c->ssl);
  mbedtls_ssl_config_init(&c->conf);
  mbedtls_entropy_init(&c->entropy);
  mbedtls_ctr_drbg_init(&c->drbg);

  ret = mbedtls_ctr_drbg_seed(&c->drbg,
                              mbedtls_entropy_func, &c->entropy,
                              (const unsigned char *)g_pers, sizeof g_pers - 1);
  if (ret != 0)
    goto fail;

  ret = mbedtls_ssl_config_defaults(&c->conf,
                                    server ? MBEDTLS_SSL_IS_SERVER
                                           : MBEDTLS_SSL_IS_CLIENT,
                                    MBEDTLS_SSL_TRANSPORT_STREAM,
                                    MBEDTLS_SSL_PRESET_DEFAULT);
  if (ret != 0)
    goto fail;
  setup_done = 1;
  mbedtls_ssl_conf_rng(&c->conf, mbedtls_ctr_drbg_random, &c->drbg);
  mbedtls_ssl_conf_min_tls_version(&c->conf, MBEDTLS_SSL_VERSION_TLS1_2);
  if (server) {
    mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE);
    ret = mbedtls_ssl_conf_own_cert(&c->conf, &g_server_cert, &g_server_key);
    if (ret != 0)
      goto fail;
  } else {
    mbedtls_ssl_conf_authmode(&c->conf, g_client_verify
                                                 ? MBEDTLS_SSL_VERIFY_REQUIRED
                                                 : MBEDTLS_SSL_VERIFY_NONE);
    if (g_client_ca_ready)
      mbedtls_ssl_conf_ca_chain(&c->conf, &g_client_ca, NULL);
  }

  ret = mbedtls_ssl_setup(&c->ssl, &c->conf);
  if (ret != 0)
    goto fail;
  mbedtls_ssl_set_bio(&c->ssl, c, bio_send, bio_recv, NULL);
  if (!server) {
    if (host == NULL || host[0] == '\0') {
      ret = MBEDTLS_ERR_SSL_BAD_INPUT_DATA;
      goto fail;
    }
    ret = mbedtls_ssl_set_hostname(&c->ssl, host);
    if (ret != 0)
      goto fail;
  }

  ret = mbedtls_ssl_handshake(&c->ssl);
  if (ret != 0)
    goto fail;

  c->handshaked = 1;
  capture_peer(c);
  remember_error(0);
  if (!live_add(c)) {
    conn_free(c);
    return tls_err(CVN_ERR_OOM);
  }
  s->tls = c;
  return tls_err(CVN_OK);

fail:
  {
    cvn_error e = map_handshake_error(c, ret, !setup_done);
    conn_free(c); /* handshaked == 0: close_notify не шлём */
    return e;
  }
}

cvn_error cvn_tls_accept(cvn_socket *s) { return tls_handshake(s, NULL, 1); }

cvn_error cvn_tls_upgrade_client(cvn_socket *s, cvn_string host) {
  char hn[CVN_TLS_PEER_MAX];
  if (!copy_path(host, hn, sizeof hn))
    return tls_err(CVN_ERR_INVALID);
  return tls_handshake(s, hn, 0);
}

bool cvn_tls_active(cvn_socket s) { return s.tls != NULL; }

cvn_string cvn_tls_version(cvn_socket s) {
  if (s.tls == NULL)
    return cvn_str_empty;
  return borrow_str(mbedtls_ssl_get_version(&((cvn_tls_conn *)s.tls)->ssl));
}

cvn_string cvn_tls_cipher(cvn_socket s) {
  if (s.tls == NULL)
    return cvn_str_empty;
  return borrow_str(mbedtls_ssl_get_ciphersuite(&((cvn_tls_conn *)s.tls)->ssl));
}

cvn_string cvn_tls_peer_name(cvn_socket s) {
  cvn_tls_conn *c;
  if (s.tls == NULL)
    return cvn_str_empty;
  c = (cvn_tls_conn *)s.tls;
  if (c->peer[0] == '\0')
    return cvn_str_empty;
  return borrow_str(c->peer);
}

cvn_string cvn_tls_last_error(void) {
  cvn_string out;
  err_enter();
  out = g_last_error[0] == '\0' ? cvn_str_empty : borrow_str(g_last_error);
  err_leave();
  return out;
}

void cvn_tls_test_abort(cvn_socket *s) {
  cvn_tls_conn *c;
  if (s == NULL || s->tls == NULL)
    return;
  c = (cvn_tls_conn *)s->tls;
  if (!live_take(c)) {
    s->tls = NULL;
    return;
  }
  /* Как conn_free, но без close_notify: имитируем обрыв TCP. */
  c->handshaked = 0;
  conn_free(c);
  s->tls = NULL;
}
