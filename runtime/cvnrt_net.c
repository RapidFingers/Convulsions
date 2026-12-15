/* TCP IPv4 сокеты поверх fiber event loop.
 *
 * Windows: сокеты ассоциированы с IOCP event loop'а, операции — overlapped
 * (AcceptEx/ConnectEx/WSARecv/WSASend): фибра паркуется до пакета завершения,
 * WSAPoll не используется.
 * POSIX: дескрипторы ждут готовности через epoll (cvn_task_wait_fd), после
 * чего системный вызов повторяется.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_net.h"
#include "cvnrt_internal.h"
#include "cvnrt_net_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <time.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mswsock.h>
#include <windows.h>
#include "cvnrt_async.h"
typedef SOCKET cvn_fd_t;
#define CVN_INVALID_FD INVALID_SOCKET
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <poll.h>
#include <unistd.h>
typedef int cvn_fd_t;
#define CVN_INVALID_FD (-1)
#endif

#define CVN_NET_MAX_READ (16 * 1024 * 1024)
#define CVN_NET_BACKLOG 1024

static cvn_error net_err(int32_t code) {
  return cvn_error_make(code);
}

/* TLS-транспорт регистрирует core/fiber/tls; без него сокеты остаются обычным TCP. */
static const cvn_tls_hooks *g_tls_hooks = NULL;

void cvn_net_set_tls_hooks(const cvn_tls_hooks *hooks) { g_tls_hooks = hooks; }

static int tls_ready(cvn_socket s) {
  return s.tls != NULL && g_tls_hooks != NULL;
}

static cvn_result_obj_cvn_socket sock_ok(cvn_socket s) {  cvn_result_obj_cvn_socket r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = s;
  return r;
}

static cvn_result_obj_cvn_socket sock_err(int32_t code) {
  cvn_result_obj_cvn_socket r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = net_err(code);
  return r;
}

static cvn_result_string str_ok(cvn_string s) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = s;
  return r;
}

static cvn_result_string str_err(int32_t code) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = net_err(code);
  return r;
}

static cvn_result_i64 i64_ok(int64_t v) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = v;
  return r;
}

static cvn_result_i64 i64_err(int32_t code) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = net_err(code);
  return r;
}

static int host_to_addr(cvn_string host, struct sockaddr_in *addr) {
  char buf[256];
  if (host.ptr == NULL || host.len <= 0 || host.len >= (int64_t)sizeof buf)
    return -1;
  memcpy(buf, host.ptr, (size_t)host.len);
  buf[host.len] = '\0';
  memset(addr, 0, sizeof *addr);
  addr->sin_family = AF_INET;
  if (strcmp(buf, "localhost") == 0) {
    if (inet_pton(AF_INET, "127.0.0.1", &addr->sin_addr) != 1)
      return -1;
    return 0;
  }
  if (inet_pton(AF_INET, buf, &addr->sin_addr) != 1)
    return -1;
  return 0;
}

static bool valid_socket(cvn_socket s, int kind) {
  return s.fd >= 0 && s.kind == kind;
}

#ifdef _WIN32
static int win_set_nonblock(SOCKET s) {
  u_long mode = 1;
  return ioctlsocket(s, FIONBIO, &mode) == 0 ? 0 : -1;
}
#endif

/* -------- cooperative readiness polling (timeout path) -------------------- */

static int64_t net_now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

/* 0 — timeout, 1 — ready, -1 — error/closed. */
static int wait_ready_timeout(cvn_socket s, int reading, int64_t ms) {
  int64_t deadline = net_now_ms() + ms;
  int backoff = 1;
  for (;;) {
    int revents = 0;
#ifdef _WIN32
    fd_set fds;
    struct timeval tv;
    int r;
    FD_ZERO(&fds);
    FD_SET((SOCKET)(uintptr_t)s.fd, &fds);
    tv.tv_sec = 0;
    tv.tv_usec = 0;
    r = select(0, reading ? &fds : NULL, reading ? NULL : &fds, NULL, &tv);
    if (r > 0)
      return 1;
    if (r < 0) {
      int e = WSAGetLastError();
      if (e != WSAEINTR)
        return -1;
    }
    (void)revents;
#else
    struct pollfd p;
    int r;
    memset(&p, 0, sizeof p);
    p.fd = (int)s.fd;
    p.events = reading ? POLLIN : POLLOUT;
    r = poll(&p, 1, 0);
    if (r > 0) {
      revents = p.revents;
      if (revents & (short)p.events)
        return 1;
      if (revents & (POLLERR | POLLHUP | POLLNVAL))
        return -1;
    } else if (r < 0) {
      return -1;
    }
#endif
    if (net_now_ms() >= deadline)
      return 0;
    cvn_sleep_ms(backoff);
    if (backoff < 10)
      backoff = backoff * 2;
    if (backoff > 10)
      backoff = 10;
  }
}

/* ===================================================================== Windows */

#ifdef _WIN32

enum { CVN_SK_ACCEPT = 1, CVN_SK_CONNECT = 2, CVN_SK_RECV = 3, CVN_SK_SEND = 4 };

typedef struct cvn_sock_op {
  cvn_async_op hdr; /* первое поле: пакет из порта указывает на него */
  int kind;
  cvn_task *task;
  SOCKET sock;      /* сокет операции (accept — принятый, connect — новый) */
  char *addr_buf;   /* буфер AcceptEx */
  WSABUF wsa;
} cvn_sock_op;

static LPFN_ACCEPTEX g_acceptex = NULL;
static LPFN_CONNECTEX g_connectex = NULL;
static INIT_ONCE g_ext_once = INIT_ONCE_STATIC_INIT;
static int g_ext_ok = 0;

static BOOL CALLBACK load_extensions_cb(PINIT_ONCE once, PVOID param,
                                        PVOID *ctx) {
  GUID accept_guid = WSAID_ACCEPTEX;
  GUID connect_guid = WSAID_CONNECTEX;
  DWORD bytes = 0;
  SOCKET s;
  (void)once;
  (void)param;
  (void)ctx;
  s = WSASocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED);
  if (s == INVALID_SOCKET)
    return TRUE;
  if (WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, &accept_guid,
               (DWORD)sizeof accept_guid, &g_acceptex,
               (DWORD)sizeof g_acceptex, &bytes, NULL, NULL) != 0)
    g_acceptex = NULL;
  if (WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, &connect_guid,
               (DWORD)sizeof connect_guid, &g_connectex,
               (DWORD)sizeof g_connectex, &bytes, NULL, NULL) != 0)
    g_connectex = NULL;
  closesocket(s);
  g_ext_ok = (g_acceptex != NULL && g_connectex != NULL) ? 1 : 0;
  return TRUE;
}

static int have_extensions(void) {
  (void)InitOnceExecuteOnce(&g_ext_once, load_extensions_cb, NULL, NULL);
  return g_ext_ok;
}

static int associate(int64_t fd) {
  return CreateIoCompletionPort((HANDLE)(uintptr_t)fd,
                                (HANDLE)cvn_iocp_handle(), 0, 0) != NULL;
}

static void op_free(cvn_sock_op *op) {
  free(op->addr_buf);
  free(op);
}

/* Пакет завершения: публикуем результат в задачу и освобождаем операцию. */
static void sock_op_done(cvn_async_op *h, int64_t bytes, int32_t code) {
  cvn_sock_op *op = (cvn_sock_op *)h;
  cvn_task *task = op->task;
  int64_t payload = bytes;

  cvn_async_op_end(h);
  if (op->kind == CVN_SK_ACCEPT) {
    if (code == CVN_OK) {
      payload = (int64_t)(uintptr_t)op->sock;
    } else {
      closesocket(op->sock);
      payload = 0;
    }
  } else if (op->kind == CVN_SK_CONNECT) {
    if (code == CVN_OK) {
      payload = (int64_t)(uintptr_t)op->sock;
    } else {
      closesocket(op->sock);
      payload = 0;
    }
  }
  cvn_io_complete(task, payload, code);
  op_free(op);
}

static cvn_sock_op *op_new(int kind, SOCKET sock) {
  cvn_sock_op *op = (cvn_sock_op *)calloc(1, sizeof *op);
  if (op == NULL)
    return NULL;
  op->hdr.done = sock_op_done;
  op->hdr.handle = (HANDLE)sock;
  op->kind = kind;
  op->sock = sock;
  op->task = cvn_task_current();
  return op;
}

/* Принятый сокет: принимаем контекст и заводим на порт. */
static int accept_finalize(SOCKET c, SOCKET listener) {
  if (setsockopt(c, SOL_SOCKET, SO_UPDATE_ACCEPT_CONTEXT,
                 (const char *)&listener, (int)sizeof listener) != 0)
    return -1;
  return associate((int64_t)c) ? 0 : -1;
}

static int connect_finalize(SOCKET s) {
  if (setsockopt(s, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, NULL, 0) != 0)
    return -1;
  return 0;
}

static cvn_error plat_listen(const struct sockaddr_in *addr, int backlog,
                             int64_t *fd_out) {
  SOCKET s;
  int opt = 1;
  if (!have_extensions())
    return net_err(CVN_ERR_IO);
  s = WSASocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED);
  if (s == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  (void)setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&opt,
                   (int)sizeof opt);
  if (bind(s, (const struct sockaddr *)addr, (int)sizeof *addr) != 0 ||
      listen(s, backlog) != 0 || !associate((int64_t)s)) {
    closesocket(s);
    return net_err(CVN_ERR_IO);
  }
  *fd_out = (int64_t)s;
  return net_err(CVN_OK);
}

static cvn_error plat_accept(int64_t s, int64_t *out) {
  SOCKET listener = (SOCKET)(uintptr_t)s;
  SOCKET c = WSASocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0,
                       WSA_FLAG_OVERLAPPED);
  cvn_sock_op *op;
  const DWORD addr_len = (DWORD)sizeof(struct sockaddr_in) + 16;
  DWORD bytes = 0;
  int64_t payload = 0;
  int32_t code;

  if (c == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  op = op_new(CVN_SK_ACCEPT, c);
  if (op == NULL) {
    closesocket(c);
    return net_err(CVN_ERR_IO);
  }
  op->hdr.handle = (HANDLE)listener; /* отменять — по слушающему сокету */
  op->addr_buf = (char *)malloc((size_t)addr_len * 2);
  if (op->addr_buf == NULL) {
    closesocket(c);
    op_free(op);
    return net_err(CVN_ERR_OOM);
  }
  cvn_async_op_begin(&op->hdr);
  if (!g_acceptex(listener, c, op->addr_buf, 0, addr_len, addr_len, &bytes,
                  &op->hdr.ov)) {
    int e = WSAGetLastError();
    if (e != ERROR_IO_PENDING) {
      cvn_async_op_end(&op->hdr);
      closesocket(c);
      op_free(op);
      return net_err(CVN_ERR_IO);
    }
  }
  code = cvn_io_wait(&payload);
  if (code != CVN_OK)
    return net_err(code);
  c = (SOCKET)(uintptr_t)payload;
  if (c == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  if (accept_finalize(c, listener) != 0) {
    closesocket(c);
    return net_err(CVN_ERR_IO);
  }
  *out = (int64_t)c;
  return net_err(CVN_OK);
}

static cvn_error plat_connect(const struct sockaddr_in *addr, int64_t *out) {
  SOCKET s;
  struct sockaddr_in local;
  cvn_sock_op *op;
  DWORD bytes = 0;
  int64_t payload = 0;
  int32_t code;

  s = WSASocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED);
  if (s == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  /* ConnectEx требует предварительный bind. */
  memset(&local, 0, sizeof local);
  local.sin_family = AF_INET;
  local.sin_addr.s_addr = htonl(INADDR_ANY);
  local.sin_port = 0;
  if (bind(s, (const struct sockaddr *)&local, (int)sizeof local) != 0) {
    closesocket(s);
    return net_err(CVN_ERR_IO);
  }
  /* ConnectEx завершается пакетом в порт, поэтому сокет должен быть на порту
     ДО submit: пакет иначе некуда положить. */
  if (!associate((int64_t)s)) {
    closesocket(s);
    return net_err(CVN_ERR_IO);
  }
  op = op_new(CVN_SK_CONNECT, s);
  if (op == NULL) {
    closesocket(s);
    return net_err(CVN_ERR_IO);
  }
  cvn_async_op_begin(&op->hdr);
  if (!g_connectex(s, (const struct sockaddr *)addr, (int)sizeof *addr, NULL, 0,
                   &bytes, &op->hdr.ov)) {
    int e = WSAGetLastError();
    if (e != ERROR_IO_PENDING) {
      cvn_async_op_end(&op->hdr);
      closesocket(s);
      op_free(op);
      return net_err(CVN_ERR_IO);
    }
  }
  code = cvn_io_wait(&payload);
  if (code != CVN_OK)
    return net_err(code);
  s = (SOCKET)(uintptr_t)payload;
  if (s == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  if (connect_finalize(s) != 0) {
    closesocket(s);
    return net_err(CVN_ERR_IO);
  }
  *out = (int64_t)s;
  return net_err(CVN_OK);
}

/* Возвращает число прочитанных байт, 0 на EOF, -1 на ошибку. */
static int64_t plat_read(int64_t s, char *buf, int64_t max_bytes) {
  SOCKET sock = (SOCKET)(uintptr_t)s;
  cvn_sock_op *op = op_new(CVN_SK_RECV, sock);
  DWORD flags = 0;
  int64_t got = 0;
  int32_t code;

  if (op == NULL || max_bytes <= 0 || buf == NULL) {
    op_free(op);
    return -1;
  }
  op->wsa.buf = buf;
  op->wsa.len = (ULONG)max_bytes;
  cvn_async_op_begin(&op->hdr);
  if (WSARecv(sock, &op->wsa, 1, NULL, &flags, &op->hdr.ov, NULL) ==
      SOCKET_ERROR) {
    int e = WSAGetLastError();
    if (e != WSA_IO_PENDING) {
      cvn_async_op_end(&op->hdr);
      op_free(op);
      return -1;
    }
  }
  code = cvn_io_wait(&got);
  if (code != CVN_OK)
    return -1;
  return got;
}

static cvn_error plat_write_all(int64_t s, const char *buf, int64_t len) {
  SOCKET sock = (SOCKET)(uintptr_t)s;
  int64_t off = 0;

  while (off < len) {
    cvn_sock_op *op = op_new(CVN_SK_SEND, sock);
    int64_t sent = 0;
    int32_t code;
    if (op == NULL)
      return net_err(CVN_ERR_OOM);
    op->wsa.buf = (char *)buf + off;
    op->wsa.len = (ULONG)(len - off);
    cvn_async_op_begin(&op->hdr);
    if (WSASend(sock, &op->wsa, 1, NULL, 0, &op->hdr.ov, NULL) ==
        SOCKET_ERROR) {
      int e = WSAGetLastError();
      if (e != WSA_IO_PENDING) {
        cvn_async_op_end(&op->hdr);
        op_free(op);
        return net_err(CVN_ERR_IO);
      }
    }
    code = cvn_io_wait(&sent);
    if (code != CVN_OK)
      return net_err(code);
    if (sent <= 0)
      return net_err(CVN_ERR_IO);
    off += sent;
  }
  return net_err(CVN_OK);
}

static void plat_close(int64_t fd) {
  if (fd >= 0)
    closesocket((SOCKET)(uintptr_t)fd);
}

static void plat_shutdown_write(int64_t fd) {
  (void)shutdown((SOCKET)(uintptr_t)fd, SD_SEND);
}

static int64_t plat_local_port(int64_t fd) {
  struct sockaddr_in addr;
  int len = (int)sizeof addr;
  if (fd < 0)
    return -1;
  memset(&addr, 0, sizeof addr);
  if (getsockname((SOCKET)(uintptr_t)fd, (struct sockaddr *)&addr, &len) != 0)
    return -1;
  return (int64_t)ntohs(addr.sin_port);
}

static int plat_peer_addr(int64_t fd, struct sockaddr_in *out) {
  int len = (int)sizeof *out;
  if (fd < 0)
    return -1;
  memset(out, 0, sizeof *out);
  if (getpeername((SOCKET)(uintptr_t)fd, (struct sockaddr *)out, &len) != 0)
    return -1;
  return 0;
}

static void plat_set_bool(int64_t fd, int level, int opt, int on) {
  int v = on ? 1 : 0;
  if (fd >= 0)
    (void)setsockopt((SOCKET)(uintptr_t)fd, level, opt, (const char *)&v,
                     (int)sizeof v);
}

/* ======================================================================= POSIX */

#else

static int set_nonblock(cvn_fd_t fd) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0)
    return -1;
  return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 ? 0 : -1;
}

static int would_block(void) {
  return errno == EAGAIN || errno == EWOULDBLOCK;
}

static cvn_error plat_listen(const struct sockaddr_in *addr, int backlog,
                             int64_t *fd_out) {
  cvn_fd_t fd;
  int opt = 1;
  fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (fd == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, (const char *)&opt,
                   (socklen_t)sizeof opt);
  if (bind(fd, (const struct sockaddr *)addr, sizeof *addr) != 0 ||
      listen(fd, backlog) != 0 || set_nonblock(fd) != 0) {
    close(fd);
    return net_err(CVN_ERR_IO);
  }
  *fd_out = (int64_t)fd;
  return net_err(CVN_OK);
}

static cvn_error plat_accept(int64_t s, int64_t *out) {
  cvn_fd_t listener = (cvn_fd_t)s;
  for (;;) {
    cvn_fd_t c = accept(listener, NULL, NULL);
    if (c != CVN_INVALID_FD) {
      if (set_nonblock(c) != 0) {
        close(c);
        return net_err(CVN_ERR_IO);
      }
      *out = (int64_t)c;
      return net_err(CVN_OK);
    }
    if (would_block()) {
      (void)cvn_task_wait_fd((int)listener, CVN_IO_READ);
      continue;
    }
    if (errno == EBADF || errno == ENOTSOCK)
      return net_err(CVN_ERR_CLOSED);
    return net_err(CVN_ERR_IO);
  }
}

static cvn_error plat_connect(const struct sockaddr_in *addr, int64_t *out) {
  cvn_fd_t fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (fd == CVN_INVALID_FD)
    return net_err(CVN_ERR_IO);
  if (set_nonblock(fd) != 0) {
    close(fd);
    return net_err(CVN_ERR_IO);
  }
  if (connect(fd, (const struct sockaddr *)addr, sizeof *addr) != 0) {
    if (errno != EINPROGRESS && !would_block()) {
      close(fd);
      return net_err(CVN_ERR_IO);
    }
    for (;;) {
      int soerr = 0;
      socklen_t slen = (socklen_t)sizeof soerr;
      int r = cvn_task_wait_fd((int)fd, CVN_IO_WRITE);
      if (r == 0)
        continue;
      if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) != 0 ||
          soerr != 0) {
        close(fd);
        return net_err(CVN_ERR_IO);
      }
      break;
    }
  }
  *out = (int64_t)fd;
  return net_err(CVN_OK);
}

/* Возвращает число прочитанных байт, 0 на EOF, -1 на ошибку. */
static int64_t plat_read(int64_t s, char *buf, int64_t max_bytes) {
  cvn_fd_t fd = (cvn_fd_t)s;
  if (buf == NULL || max_bytes <= 0)
    return -1;
  for (;;) {
    ssize_t n = recv(fd, buf, (size_t)max_bytes, 0);
    if (n > 0)
      return (int64_t)n;
    if (n == 0)
      return 0;
    if (would_block()) {
      (void)cvn_task_wait_fd((int)fd, CVN_IO_READ);
      continue;
    }
    return -1;
  }
}

static cvn_error plat_write_all(int64_t s, const char *buf, int64_t len) {
  cvn_fd_t fd = (cvn_fd_t)s;
  int64_t off = 0;
  if (buf == NULL || len < 0)
    return net_err(CVN_ERR_INVALID);
  while (off < len) {
    ssize_t sent = send(fd, buf + off, (size_t)(len - off), 0);
    if (sent > 0) {
      off += (int64_t)sent;
      continue;
    }
    if (sent < 0) {
      if (would_block()) {
        (void)cvn_task_wait_fd((int)fd, CVN_IO_WRITE);
        continue;
      }
      return net_err(CVN_ERR_IO);
    }
  }
  return net_err(CVN_OK);
}

static void plat_close(int64_t fd) {
  if (fd >= 0)
    close((cvn_fd_t)fd);
}

static void plat_shutdown_write(int64_t fd) {
  (void)shutdown((cvn_fd_t)fd, SHUT_WR);
}

static int64_t plat_local_port(int64_t fd) {
  struct sockaddr_in addr;
  socklen_t len = (socklen_t)sizeof addr;
  if (fd < 0)
    return -1;
  memset(&addr, 0, sizeof addr);
  if (getsockname((cvn_fd_t)fd, (struct sockaddr *)&addr, &len) != 0)
    return -1;
  return (int64_t)ntohs(addr.sin_port);
}

static int plat_peer_addr(int64_t fd, struct sockaddr_in *out) {
  socklen_t len = (socklen_t)sizeof *out;
  if (fd < 0)
    return -1;
  memset(out, 0, sizeof *out);
  if (getpeername((cvn_fd_t)fd, (struct sockaddr *)out, &len) != 0)
    return -1;
  return 0;
}

static void plat_set_bool(int64_t fd, int level, int opt, int on) {
  int v = on ? 1 : 0;
  if (fd >= 0)
    (void)setsockopt((cvn_fd_t)fd, level, opt, &v, (socklen_t)sizeof v);
}

#endif

/* ================================================================= общий API */

cvn_result_obj_cvn_socket cvn_net_listen_backlog(cvn_string host,
                                                 int64_t port,
                                                 int64_t backlog) {
  struct sockaddr_in addr;
  int64_t fd = -1;
  cvn_socket s;
  cvn_error e;

  if (port < 0 || port > 65535 || backlog <= 0 || backlog > 65535)
    return sock_err(CVN_ERR_INVALID);
  if (host_to_addr(host, &addr) != 0)
    return sock_err(CVN_ERR_INVALID);
  addr.sin_port = htons((unsigned short)port);
  e = plat_listen(&addr, (int)backlog, &fd);
  if (e.code != 0)
    return sock_err(e.code);
  s.fd = fd;
  s.kind = CVN_SOCK_LISTENER;
  s._pad = 0;
  s.tls = NULL;
  return sock_ok(s);
}

cvn_result_obj_cvn_socket cvn_net_listen(cvn_string host, int64_t port) {
  return cvn_net_listen_backlog(host, port, CVN_NET_BACKLOG);
}

cvn_result_obj_cvn_socket cvn_net_accept(cvn_socket s) {
  int64_t fd = -1;
  cvn_error e;
  cvn_socket out;

  if (!valid_socket(s, CVN_SOCK_LISTENER))
    return sock_err(CVN_ERR_INVALID);
  e = plat_accept(s.fd, &fd);
  if (e.code != 0)
    return sock_err(e.code);
  out.fd = fd;
  out.kind = CVN_SOCK_CONN;
  out._pad = 0;
  out.tls = NULL;
  return sock_ok(out);
}

cvn_result_obj_cvn_socket cvn_net_accept_timeout(cvn_socket s, int64_t ms) {
  int r;
  if (!valid_socket(s, CVN_SOCK_LISTENER) || ms <= 0)
    return sock_err(CVN_ERR_INVALID);
  (void)r;
#ifdef _WIN32
  {
    SOCKET listener = (SOCKET)(uintptr_t)s.fd;
    int64_t deadline = net_now_ms() + ms;
    if (win_set_nonblock(listener) != 0)
      return sock_err(CVN_ERR_IO);
    for (;;) {
      SOCKET c = accept(listener, NULL, NULL);
      if (c != INVALID_SOCKET) {
        cvn_socket out;
        if (win_set_nonblock(c) != 0 || !associate((int64_t)c)) {
          closesocket(c);
          return sock_err(CVN_ERR_IO);
        }
        out.fd = (int64_t)(uintptr_t)c;
        out.kind = CVN_SOCK_CONN;
        out._pad = 0;
        out.tls = NULL;
        return sock_ok(out);
      }
      {
        int e = WSAGetLastError();
        if (e == WSAEWOULDBLOCK || e == WSAEINTR) {
          if (net_now_ms() >= deadline)
            return sock_err(CVN_ERR_TIMEOUT);
          cvn_sleep_ms(1);
          continue;
        }
        if (e == WSAENOTSOCK || e == WSAEINVAL)
          return sock_err(CVN_ERR_CLOSED);
        return sock_err(CVN_ERR_IO);
      }
    }
  }
#else
  r = wait_ready_timeout(s, 1, ms);
  if (r == 0)
    return sock_err(CVN_ERR_TIMEOUT);
  if (r < 0)
    return sock_err(CVN_ERR_CLOSED);
  return cvn_net_accept(s);
#endif
}

cvn_result_obj_cvn_socket cvn_net_connect(cvn_string host, int64_t port) {
  struct sockaddr_in addr;
  int64_t fd = -1;
  cvn_error e;
  cvn_socket s;

  if (port < 0 || port > 65535)
    return sock_err(CVN_ERR_INVALID);
  if (host_to_addr(host, &addr) != 0)
    return sock_err(CVN_ERR_INVALID);
  addr.sin_port = htons((unsigned short)port);
  e = plat_connect(&addr, &fd);
  if (e.code != 0)
    return sock_err(e.code);
  s.fd = fd;
  s.kind = CVN_SOCK_CONN;
  s._pad = 0;
  s.tls = NULL;
  return sock_ok(s);
}

cvn_result_i64 cvn_net_read_into(cvn_socket s, void *buf,
                                 int64_t max_bytes) {
  int64_t n;
  if (!valid_socket(s, CVN_SOCK_CONN) || buf == NULL || max_bytes <= 0)
    return i64_err(CVN_ERR_INVALID);
  if (tls_ready(s)) {
    n = g_tls_hooks->read(s.tls, buf, max_bytes);
    if (n < 0)
      return i64_err((int32_t)(0 - n));
    if (n == 0)
      return i64_err(CVN_ERR_CLOSED);
    return i64_ok(n);
  }
  n = plat_read(s.fd, (char *)buf, max_bytes);
  if (n < 0)
    return i64_err(CVN_ERR_IO);
  if (n == 0)
    return i64_err(CVN_ERR_CLOSED);
  return i64_ok(n);
}

cvn_result_i64 cvn_net_read_into_timeout(cvn_socket s, void *buf,
                                         int64_t max_bytes, int64_t ms) {
  int r;
  if (!valid_socket(s, CVN_SOCK_CONN) || buf == NULL || max_bytes <= 0 ||
      ms <= 0)
    return i64_err(CVN_ERR_INVALID);
#ifdef _WIN32
  if (!tls_ready(s)) {
    SOCKET sock = (SOCKET)(uintptr_t)s.fd;
    int64_t deadline = net_now_ms() + ms;
    if (win_set_nonblock(sock) != 0)
      return i64_err(CVN_ERR_IO);
    for (;;) {
      int n = recv(sock, (char *)buf, (int)max_bytes, 0);
      if (n > 0)
        return i64_ok((int64_t)n);
      if (n == 0)
        return i64_err(CVN_ERR_CLOSED);
      {
        int e = WSAGetLastError();
        if (e == WSAEWOULDBLOCK || e == WSAEINTR) {
          if (net_now_ms() >= deadline)
            return i64_err(CVN_ERR_TIMEOUT);
          cvn_sleep_ms(1);
          continue;
        }
        if (e == WSAENOTSOCK || e == WSAEINVAL)
          return i64_err(CVN_ERR_CLOSED);
        return i64_err(CVN_ERR_IO);
      }
    }
  }
#endif
  (void)r;
  r = wait_ready_timeout(s, 1, ms);
  if (r == 0)
    return i64_err(CVN_ERR_TIMEOUT);
  if (r < 0)
    return i64_err(CVN_ERR_CLOSED);
  return cvn_net_read_into(s, buf, max_bytes);
}

cvn_result_string cvn_net_read(cvn_socket s, cvn_allocator a,
                               int64_t max_bytes) {
  cvn_result_ptr pr;
  cvn_result_i64 rr;
  char *buf;
  int64_t n;
  cvn_string out;

  if (max_bytes <= 0 || max_bytes > CVN_NET_MAX_READ)
    return str_err(CVN_ERR_INVALID);
  pr = cvn_alloc_aligned(a, max_bytes + 1, 8);
  if (pr.tag != 0u)
    return str_err(pr.u.err.code);
  buf = (char *)pr.u.ok;
  rr = cvn_net_read_into(s, buf, max_bytes);
  if (rr.tag != 0u) {
    cvn_free_bytes(a, buf, max_bytes + 1);
    return str_err(rr.u.err.code);
  }
  n = rr.u.ok;
  buf[n] = '\0';
  out.ptr = buf;
  out.len = n;
  out.cap = max_bytes + 1;
  out.alloc = a;
  return str_ok(out);
}

cvn_error cvn_net_write_bytes(cvn_socket s, void *buf, int64_t n) {
  if (!valid_socket(s, CVN_SOCK_CONN) || (buf == NULL && n > 0) || n < 0)
    return net_err(CVN_ERR_INVALID);
  if (tls_ready(s))
    return net_err(g_tls_hooks->write(s.tls, buf, n));
  return plat_write_all(s.fd, (const char *)buf, n);
}

cvn_error cvn_net_write2(cvn_socket s, void *a, int64_t an, void *b,
                         int64_t bn) {
  cvn_error e = cvn_net_write_bytes(s, a, an);
  if (e.code != 0)
    return e;
  return cvn_net_write_bytes(s, b, bn);
}

void cvn_net_set_nodelay(cvn_socket s, bool on) {
  plat_set_bool(s.fd, IPPROTO_TCP, TCP_NODELAY, on ? 1 : 0);
}

void cvn_net_set_keepalive(cvn_socket s, bool on) {
  plat_set_bool(s.fd, SOL_SOCKET, SO_KEEPALIVE, on ? 1 : 0);
}

cvn_error cvn_net_write(cvn_socket s, cvn_string data) {
  return cvn_net_write_bytes(s, data.ptr, data.len);
}

void cvn_net_close(cvn_socket s) {
#ifndef _WIN32
  cvn_task_notify_fd_close((int)s.fd);
#endif
  if (tls_ready(s))
    (void)g_tls_hooks->close(s.tls);
  plat_close(s.fd);
}

void cvn_net_shutdown(cvn_socket s) {
  if (s.fd < 0)
    return;
#ifdef _WIN32
  (void)shutdown((SOCKET)(uintptr_t)s.fd, SD_BOTH);
#else
  (void)shutdown((cvn_fd_t)s.fd, SHUT_RDWR);
#endif
}

void cvn_net_shutdown_write(cvn_socket s) {
  if (!valid_socket(s, CVN_SOCK_CONN))
    return;
  if (tls_ready(s)) {
    (void)g_tls_hooks->shutdown_write(s.tls);
    return;
  }
  plat_shutdown_write(s.fd);
}

int64_t cvn_net_local_port(cvn_socket s) { return plat_local_port(s.fd); }

cvn_result_string cvn_net_peer_addr(cvn_allocator a, cvn_socket s) {
  char text[INET_ADDRSTRLEN];
  struct sockaddr_in peer;
  if (!valid_socket(s, CVN_SOCK_CONN))
    return str_err(CVN_ERR_INVALID);
  if (plat_peer_addr(s.fd, &peer) != 0)
    return str_err(CVN_ERR_IO);
  if (peer.sin_family != AF_INET)
    return str_err(CVN_ERR_INVALID);
  if (inet_ntop(AF_INET, &peer.sin_addr, text, sizeof text) == NULL)
    return str_err(CVN_ERR_IO);
  return cvn_str_from_cstr(a, text);
}

/* ------------------------------------------------------- SocketSet --- */

struct cvn_socket_set {
  atomic_flag lock;
  cvn_socket *items;
  int32_t count;
  int32_t cap;
};

static void socketset_lock(cvn_socket_set *set) {
  while (atomic_flag_test_and_set(&set->lock)) {
  }
}

static void socketset_unlock(cvn_socket_set *set) {
  atomic_flag_clear(&set->lock);
}

cvn_socket_set *cvn_net_socketset_new(void) {
  cvn_socket_set *set = (cvn_socket_set *)calloc(1, sizeof *set);
  if (set == NULL)
    return NULL;
  atomic_flag_clear(&set->lock);
  return set;
}

void cvn_net_socketset_free(cvn_socket_set *set) {
  if (set == NULL)
    return;
  free(set->items);
  free(set);
}

cvn_error cvn_net_socketset_add(cvn_socket_set *set, cvn_socket s) {
  int32_t i;
  if (set == NULL || s.fd < 0)
    return make_error(CVN_ERR_INVALID, 0);
  socketset_lock(set);
  for (i = 0; i < set->count; i++) {
    if (set->items[i].fd == s.fd) {
      socketset_unlock(set);
      return make_error(CVN_OK, 0);
    }
  }
  if (set->count == set->cap) {
    int32_t nc = set->cap == 0 ? 16 : set->cap * 2;
    cvn_socket *items = (cvn_socket *)realloc(
        set->items, (size_t)nc * sizeof(cvn_socket));
    if (items == NULL) {
      socketset_unlock(set);
      return make_error(CVN_ERR_OOM, 0);
    }
    set->items = items;
    set->cap = nc;
  }
  set->items[set->count++] = s;
  socketset_unlock(set);
  return make_error(CVN_OK, 0);
}

void cvn_net_socketset_remove(cvn_socket_set *set, cvn_socket s) {
  int32_t i;
  if (set == NULL)
    return;
  socketset_lock(set);
  for (i = 0; i < set->count; i++) {
    if (set->items[i].fd == s.fd) {
      set->items[i] = set->items[set->count - 1];
      set->count--;
      break;
    }
  }
  socketset_unlock(set);
}

void cvn_net_socketset_shutdown_all(cvn_socket_set *set) {
  int32_t i;
  if (set == NULL)
    return;
  socketset_lock(set);
  for (i = 0; i < set->count; i++) {
    cvn_socket s = set->items[i];
    if (s.fd >= 0) {
#ifdef _WIN32
      (void)shutdown((SOCKET)(uintptr_t)s.fd, SD_BOTH);
#else
      (void)shutdown((cvn_fd_t)s.fd, SHUT_RDWR);
#endif
    }
  }
  socketset_unlock(set);
}

int32_t cvn_net_socketset_count(cvn_socket_set *set) {
  int32_t n;
  if (set == NULL)
    return 0;
  socketset_lock(set);
  n = set->count;
  socketset_unlock(set);
  return n;
}

/* --- «Сырой» ввод-вывод для TLS-транспорта ----------------------------- */

int64_t cvn_net_raw_read(int64_t fd, void *buf, int64_t max_bytes) {
  int64_t n;
  if (fd < 0 || buf == NULL || max_bytes <= 0)
    return -CVN_ERR_INVALID;
  n = plat_read(fd, (char *)buf, max_bytes);
  if (n < 0)
    return -CVN_ERR_IO;
  return n; /* 0 — конец потока */
}

int32_t cvn_net_raw_write(int64_t fd, const void *buf, int64_t n) {
  cvn_error e;
  if (fd < 0 || (buf == NULL && n > 0) || n < 0)
    return CVN_ERR_INVALID;
  e = plat_write_all(fd, (const char *)buf, n);
  return e.code;
}
