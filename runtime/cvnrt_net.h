/* Сетевые сокеты Convulsions: value-сокет, TCP IPv4, fibers, TLS-транспорт.
 *
 * TLS подключается через хуки (cvn_net_set_tls_hooks): сама сеть не знает
 * про mbedtls, поэтому программа без core/fiber/tls не тянет TLS-единицу и не
 * требует библиотеку. Если у сокета поднят TLS (поле `tls`), чтение, запись,
 * закрытие и shutdown_write уходят в хуки.
 */
#ifndef CVNRT_NET_H
#define CVNRT_NET_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

enum { CVN_SOCK_INVALID = 0, CVN_SOCK_LISTENER = 1, CVN_SOCK_CONN = 2 };

/* Хуки TLS-транспорта. Коды — CVN_ERR_*, состояние принадлежит TLS-единице. */
typedef struct cvn_tls_hooks {
  /* >= 0 — прочитано байт; < 0 — -код CVN_ERR_* (конец потока — -CLOSED). */
  int64_t (*read)(void *state, void *buf, int64_t max_bytes);
  /* 0 — успех, иначе код CVN_ERR_*. */
  int32_t (*write)(void *state, const void *buf, int64_t n);
  /* Освобождает TLS-состояние (fd закрывает сеть). */
  int32_t (*close)(void *state);
  int32_t (*shutdown_write)(void *state);
} cvn_tls_hooks;

typedef struct cvn_socket {
  int64_t fd;
  int32_t kind;
  int32_t _pad;
  void *tls; /* NULL — обычный TCP; иначе состояние TLS-транспорта */
} cvn_socket;

/* cgen ожидает именно это имя для !Socket (opaque object result). */
typedef struct cvn_result_obj_cvn_socket {
  uint32_t tag;
  uint32_t _pad;
  union {
    cvn_socket ok;
    cvn_error err;
  } u;
} cvn_result_obj_cvn_socket;

cvn_result_obj_cvn_socket cvn_net_listen(cvn_string host, int64_t port);
cvn_result_obj_cvn_socket cvn_net_listen_backlog(cvn_string host,
                                                  int64_t port,
                                                  int64_t backlog);
cvn_result_obj_cvn_socket cvn_net_accept(cvn_socket s);
cvn_result_obj_cvn_socket cvn_net_accept_timeout(cvn_socket s, int64_t ms);
cvn_result_obj_cvn_socket cvn_net_connect(cvn_string host, int64_t port);

cvn_result_string cvn_net_read(cvn_socket s, cvn_allocator a,
                               int64_t max_bytes);
cvn_result_i64    cvn_net_read_into(cvn_socket s, void *buf,
                                    int64_t max_bytes);
cvn_result_i64    cvn_net_read_into_timeout(cvn_socket s, void *buf,
                                            int64_t max_bytes, int64_t ms);
cvn_error         cvn_net_write(cvn_socket s, cvn_string data);
cvn_error         cvn_net_write_bytes(cvn_socket s, void *buf, int64_t n);
cvn_error         cvn_net_write2(cvn_socket s, void *a, int64_t an,
                                 void *b, int64_t bn);
void              cvn_net_set_nodelay(cvn_socket s, bool on);
void              cvn_net_set_keepalive(cvn_socket s, bool on);

void              cvn_net_close(cvn_socket s);
void              cvn_net_shutdown(cvn_socket s);
void              cvn_net_shutdown_write(cvn_socket s);
int64_t           cvn_net_local_port(cvn_socket s);

/* IPv4-адрес удалённой стороны соединения ("a.b.c.d"); a — аллокатор строки.
 * Только для CVN_SOCK_CONN; иначе CVN_ERR_INVALID, сбой getpeername —
 * CVN_ERR_IO. */
cvn_result_string cvn_net_peer_addr(cvn_allocator a, cvn_socket s);

/* Реестр активных соединений для graceful shutdown. */
typedef struct cvn_socket_set cvn_socket_set;

cvn_socket_set   *cvn_net_socketset_new(void);
void              cvn_net_socketset_free(cvn_socket_set *set);
cvn_error         cvn_net_socketset_add(cvn_socket_set *set, cvn_socket s);
void              cvn_net_socketset_remove(cvn_socket_set *set, cvn_socket s);
void              cvn_net_socketset_shutdown_all(cvn_socket_set *set);
int32_t           cvn_net_socketset_count(cvn_socket_set *set);

/* Регистрация TLS-транспорта (вызывает core/fiber/tls при первом использовании). */
void cvn_net_set_tls_hooks(const cvn_tls_hooks *hooks);

#ifdef __cplusplus
}
#endif

#endif
