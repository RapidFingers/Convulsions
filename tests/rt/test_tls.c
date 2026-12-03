/* C-юнит TLS: рукопожатия, обмен >16 КБ, close_notify, обрыв, проверка CA. */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_net.h"
#include "cvnrt_tls.h"
#include "cvnrt_tls_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg)                                                    \
  do {                                                                      \
    if (!(cond)) {                                                          \
      fprintf(stderr, "FAIL: %s\n", msg);                                   \
      failures++;                                                           \
    }                                                                       \
  } while (0)

static cvn_string lit(const char *s) {
  cvn_string r;
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  memset(&r.alloc, 0, sizeof r.alloc);
  return r;
}

static const char *CERT = "tests/fixtures/tls/server.crt";
static const char *KEY = "tests/fixtures/tls/server.key";

/* ---------------------------------------------------------- тестовый сервер --- */

typedef struct {
  int64_t port;
  int mode; /* 0 — эхо + close_notify, 1 — ответ и обрыв TCP */
  volatile int ready;
  volatile int done;
  int32_t server_code;
} srv_shared;

typedef struct {
  srv_shared *sh;
} srv_env;

static int32_t serve_conn(srv_shared *sh, cvn_socket *cs) {
  char buf[8192];
  cvn_result_i64 r;

  if (cvn_tls_accept(cs).code != CVN_OK)
    return CVN_ERR_INVALID;
  for (;;) {
    r = cvn_net_read_into(*cs, buf, (int64_t)sizeof buf);
    if (r.tag != 0u)
      return r.u.err.code == CVN_ERR_CLOSED ? CVN_OK : r.u.err.code;
    if (cvn_net_write_bytes(*cs, buf, r.u.ok).code != CVN_OK)
      return CVN_ERR_IO;
    if (sh->mode == 1) {
      cvn_tls_test_abort(cs); /* обрыв без close_notify */
      return CVN_OK;
    }
  }
}

static void server_task(void *p) {
  srv_env *env = (srv_env *)p;
  srv_shared *sh = env->sh;
  cvn_result_obj_cvn_socket lr = cvn_net_listen(lit("127.0.0.1"), 0);
  int32_t code = CVN_OK;

  if (lr.tag != 0u) {
    sh->server_code = CVN_ERR_IO;
    sh->done = 1;
    cvn_task_finish_current(&code, (int64_t)sizeof code);
    return;
  }
  sh->port = cvn_net_local_port(lr.u.ok);
  sh->ready = 1;
  {
    cvn_result_obj_cvn_socket ar = cvn_net_accept(lr.u.ok);
    if (ar.tag == 0u) {
      cvn_socket conn = ar.u.ok;
      code = serve_conn(sh, &conn);
      cvn_net_close(conn);
    } else {
      code = ar.u.err.code;
    }
  }
  cvn_net_close(lr.u.ok);
  sh->server_code = code;
  sh->done = 1;
  cvn_task_finish_current(&code, (int64_t)sizeof code);
}

typedef struct {
  srv_shared sh;
  srv_env env;
  cvn_task *task;
} peer_srv;

static void peer_start(peer_srv *p, int mode) {
  int64_t waited = 0;
  memset(&p->sh, 0, sizeof p->sh);
  p->sh.mode = mode;
  p->env.sh = &p->sh;
  p->task = cvn_task_spawn(server_task, &p->env, (int64_t)sizeof p->env, 4);
  while (!p->sh.ready && waited < 5000) {
    cvn_sleep_ms(1);
    waited++;
  }
}

static void peer_join(peer_srv *p) {
  int64_t waited = 0;
  while (!p->sh.done && waited < 5000) {
    cvn_sleep_ms(1);
    waited++;
  }
  (void)cvn_task_await(p->task);
}

static int32_t client_open(int64_t port, const char *host, cvn_socket *out) {
  cvn_result_obj_cvn_socket cr = cvn_net_connect(lit(host), port);
  int32_t code;
  if (cr.tag != 0u)
    return cr.u.err.code;
  *out = cr.u.ok;
  code = cvn_tls_upgrade_client(out, lit(host)).code;
  if (code != CVN_OK)
    cvn_net_close(*out);
  return code;
}

static void print_tls_error(void) {
  cvn_string e = cvn_tls_last_error();
  if (e.len > 0)
    fprintf(stderr, "  tls: %.*s\n", (int)e.len, e.ptr);
}

/* ---------------------------------------------------------------- тесты --- */

static void test_echo(void) {
  peer_srv p;
  cvn_socket s;
  int32_t code;
  char *payload = (char *)malloc(40000);
  char *got = (char *)malloc(40000);
  int64_t received = 0;
  int i;

  peer_start(&p, 0);
  CHECK(p.sh.ready, "echo: сервер слушает");  CHECK(cvn_tls_server_init(lit(CERT), lit(KEY)).code == CVN_OK,
        "echo: server init");
  CHECK(cvn_tls_client_init(lit(CERT), true).code == CVN_OK,
        "echo: client init (verify on)");
  code = client_open(p.sh.port, "localhost", &s);
  CHECK(code == CVN_OK, "echo: handshake с проверкой сертификата");
  if (code != CVN_OK) {
    print_tls_error();
    peer_join(&p);
    free(payload);
    free(got);
    return;
  }
  CHECK(cvn_tls_active(s), "echo: tls active");
  CHECK(cvn_tls_version(s).len > 0, "echo: версия TLS непуста");
  CHECK(cvn_tls_cipher(s).len > 0, "echo: шифр непуст");
  CHECK(cvn_tls_peer_name(s).len > 0, "echo: subject пира непуст");

  if (payload == NULL || got == NULL) {
    CHECK(0, "echo: память теста");
  } else {
    for (i = 0; i < 40000; i++)
      payload[i] = (char)('a' + (i % 26));
    CHECK(cvn_net_write_bytes(s, payload, 40000).code == CVN_OK,
          "echo: запись 40000 байт");
    while (received < 40000) {
      cvn_result_i64 r = cvn_net_read_into(s, got + received,
                                           40000 - received);
      if (r.tag != 0u) {
        print_tls_error();
        break;
      }
      received += r.u.ok;
    }
    CHECK(received == 40000, "echo: прочитано 40000 байт");
    CHECK(received == 40000 && memcmp(payload, got, 40000) == 0,
          "echo: данные совпали");
  }
  cvn_net_close(s);
  peer_join(&p);
  CHECK(p.sh.server_code == CVN_OK, "echo: сервер завершился чисто");
  free(payload);
  free(got);
}

static void test_clean_eof(void) {
  peer_srv p;
  cvn_socket s;

  peer_start(&p, 0);
  CHECK(cvn_tls_server_init(lit(CERT), lit(KEY)).code == CVN_OK,
        "eof: server init");
  CHECK(cvn_tls_client_init(lit(CERT), true).code == CVN_OK,
        "eof: client init");
  if (client_open(p.sh.port, "localhost", &s) != CVN_OK) {
    CHECK(0, "eof: handshake");
    peer_join(&p);
    return;
  }
  cvn_net_close(s); /* клиент уходит с close_notify */
  peer_join(&p);
  CHECK(p.sh.server_code == CVN_OK, "eof: сервер увидел конец потока");
}

static void test_truncation(void) {
  peer_srv p;
  cvn_socket s;
  char buf[4096];
  int32_t code;

  peer_start(&p, 1);
  CHECK(cvn_tls_server_init(lit(CERT), lit(KEY)).code == CVN_OK,
        "trunc: server init");
  CHECK(cvn_tls_client_init(lit(CERT), true).code == CVN_OK,
        "trunc: client init");
  code = client_open(p.sh.port, "localhost", &s);
  CHECK(code == CVN_OK, "trunc: handshake");
  if (code != CVN_OK) {
    peer_join(&p);
    return;
  }
  CHECK(cvn_net_write_bytes(s, "hello", 5).code == CVN_OK, "trunc: запись");
  /* Сервер успевает отдать эхо и рвёт TCP без close_notify: сначала приходят
     данные, затем чтение обязано дать ошибку (не EOF). */
  {
    int sawError = 0;
    int32_t errCode = CVN_OK;
    int i;
    for (i = 0; i < 8 && !sawError; i++) {
      cvn_result_i64 r = cvn_net_read_into(s, buf, (int64_t)sizeof buf);
      if (r.tag != 0u) {
        sawError = 1;
        errCode = r.u.err.code;
      }
    }
    CHECK(sawError, "trunc: обрыв виден как ошибка чтения");
    if (sawError)
      CHECK(errCode == CVN_ERR_IO, "trunc: код IO, а не CLOSED");
  }
  cvn_net_close(s);
  peer_join(&p);
}

static void test_mismatch(void) {
  cvn_result_obj_cvn_socket lr = cvn_net_listen(lit("127.0.0.1"), 0);
  cvn_socket plain;
  cvn_result_obj_cvn_socket cr;
  cvn_result_obj_cvn_socket ar;
  int32_t code;

  CHECK(lr.tag == 0u, "mismatch: слушатель");
  if (lr.tag != 0u)
    return;
  CHECK(cvn_tls_client_init(lit(CERT), true).code == CVN_OK,
        "mismatch: client init");
  cr = cvn_net_connect(lit("127.0.0.1"), cvn_net_local_port(lr.u.ok));
  CHECK(cr.tag == 0u, "mismatch: TCP-соединение");
  if (cr.tag != 0u) {
    cvn_net_close(lr.u.ok);
    return;
  }
  plain = cr.u.ok;
  ar = cvn_net_accept(lr.u.ok);
  CHECK(ar.tag == 0u, "mismatch: accept");
  if (ar.tag == 0u) {
    /* Обычный TCP-сервер, который сразу закрывает соединение. */
    cvn_net_close(ar.u.ok);
  }
  code = cvn_tls_upgrade_client(&plain, lit("localhost")).code;
  CHECK(code != CVN_OK, "mismatch: TLS поверх обычного TCP падает");
  cvn_net_close(plain);
  cvn_net_close(lr.u.ok);
}

static void test_repeat(void) {
  int i;
  int ok = 0;
  CHECK(cvn_tls_server_init(lit(CERT), lit(KEY)).code == CVN_OK,
        "repeat: server init");
  CHECK(cvn_tls_client_init(lit(CERT), true).code == CVN_OK,
        "repeat: client init");
  for (i = 0; i < 15; i++) {
    peer_srv p;
    cvn_socket s;
    peer_start(&p, 0);
    if (client_open(p.sh.port, "localhost", &s) == CVN_OK) {
      ok++;
      cvn_net_close(s);
    }
    peer_join(&p);
  }
  CHECK(ok == 15, "repeat: 15 рукопожатий подряд");
}

static cvn_error run_tests(void) {
  test_echo();
  test_clean_eof();
  test_truncation();
  test_mismatch();
  test_repeat();
  return cvn_error_make(CVN_OK);
}

int main(void) {
  cvn_error e;
  cvn_rt_init();
  e = cvn_exec_run(run_tests, 2, 256);
  if (e.code != CVN_OK) {
    fprintf(stderr, "c-tls-fail exec=%d\n", (int)e.code);
    return 1;
  }
  if (failures != 0) {
    fprintf(stderr, "c-tls-fail failures=%d\n", failures);
    return 1;
  }
  printf("c-tls-ok\n");
  return 0;
}
