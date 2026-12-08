/* AFD-опрос готовности дескрипторов Windows (этап 6.2, техника wepoll).
 *
 * Сокеты на Windows обслуживает IOCP (overlapped-операции), а сырые
 * дескрипторы (пайпы, консоль, сокеты в тестах) ждут готовности через
 * \Device\Afd: один IOCTL_AFD_POLL на ожидание, завершение приходит пакетом в
 * тот же порт завершения, что и асинхронные операции. Это заменяет
 * WSAPoll+sleep(1), который до этапа 6.2 опрашивал готовность.
 *
 * Заголовок внутренний, не публичный ABI. На POSIX файл не участвует.
 */
#ifndef CVNRT_AFD_H
#define CVNRT_AFD_H

#ifdef _WIN32

#include "cvnrt.h"

#include <windows.h>
#include <winternl.h>

#define CVN_IOCP_AFD ((ULONG_PTR)3)
#define CVN_AFD_IOCTL_POLL 0x00012024

/* AFD_POLL_* из afd.h DDK (значения совпадают с wepoll). */
#define CVN_AFD_POLL_RECEIVE 0x0001
#define CVN_AFD_POLL_RECEIVE_EXPEDITED 0x0002
#define CVN_AFD_POLL_SEND 0x0004
#define CVN_AFD_POLL_DISCONNECT 0x0008
#define CVN_AFD_POLL_ABORT 0x0010
#define CVN_AFD_POLL_LOCAL_CLOSE 0x0020
#define CVN_AFD_POLL_ACCEPT 0x0080
#define CVN_AFD_POLL_CONNECT_FAIL 0x0100

typedef struct {
  HANDLE Handle;
  ULONG Events;
  NTSTATUS Status;
} cvn_afd_handle_info;

typedef struct {
  LARGE_INTEGER Timeout;
  ULONG NumberOfHandles;
  ULONG Exclusive;
  cvn_afd_handle_info Handles[1];
} cvn_afd_poll_info;

/* Узел одного ожидания. `iosb` — первое поле: завершение приходит с
   lpOverlapped, равным указателю, который передавался и как ApcContext, и как
   IO_STATUS_BLOCK (так делает wepoll); поэтому узел приводится к указателю
   напрямую. Узел встраивается в запись задачи: у задачи не больше одного
   ожидания fd одновременно. */
typedef struct cvn_afd_poll {
  IO_STATUS_BLOCK iosb;
  cvn_afd_poll_info info;
  int fd;
  uint32_t events; /* запрошенные CVN_IO_* */
  uint32_t ready;  /* готовность при синхронном завершении */
  void *owner;     /* задача-владелец */
  int active;      /* опрос в полёте */
  struct cvn_afd_poll *next;
} cvn_afd_poll;

/* Создаёт AFD-handle и привязывает его к порту завершения loop'а.
   Возвращает 0 при успехе; при любой ошибке остаётся legacy-путь WSAPoll. */
int cvn_afd_init(void *iocp);
void cvn_afd_shutdown(void);
int cvn_afd_available(void);
int cvn_afd_pending(void);

/* 0 — опрос поставлен, завершение придёт пакетом;
   1 — готовность известна сразу (p->ready), пакета не будет;
   -2 — на этом fd уже кто-то ждёт;
   <0 — ошибка, опрос не поставлен. */
int cvn_afd_arm(cvn_afd_poll *p, int fd, uint32_t events, void *owner);

/* Отмена ожидания на fd (закрытие): завершение придёт как CANCELLED. */
void cvn_afd_cancel_fd(int fd);
void cvn_afd_cancel_all(void);

/* Разбор пакета завершения. 1 — пакет наш, owner/events заполнены;
   0 — чужой или уже разобранный. */
int cvn_afd_dispatch(void *overlapped, void **owner_out, uint32_t *events_out);

#else /* !_WIN32 */

/* Пустая единица трансляции не нужна: на POSIX файл не подхватывается. */
typedef int cvn_afd_unused_posix;

#endif /* _WIN32 */

#endif /* CVNRT_AFD_H */
