/* AFD-опрос готовности дескрипторов Windows: реализация (см. cvnrt_afd.h). */
#define _WIN32_WINNT 0x0601

#ifdef _WIN32

#include "cvnrt_afd.h"

#include "cvnrt_stats.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef NTSTATUS(NTAPI *cvn_ntcreatefile_fn)(PHANDLE, ACCESS_MASK,
                                              POBJECT_ATTRIBUTES,
                                              PIO_STATUS_BLOCK,
                                              PLARGE_INTEGER, ULONG, ULONG,
                                              ULONG, ULONG, PVOID, ULONG);
typedef NTSTATUS(NTAPI *cvn_ntdevioctl_fn)(HANDLE, HANDLE, PIO_APC_ROUTINE,
                                           PVOID, PIO_STATUS_BLOCK, ULONG,
                                           PVOID, ULONG, PVOID, ULONG);
typedef NTSTATUS(NTAPI *cvn_ntcancelioex_fn)(HANDLE, PIO_STATUS_BLOCK,
                                             PIO_STATUS_BLOCK);
typedef ULONG(NTAPI *cvn_rtlstatus_fn)(NTSTATUS);

/* NTSTATUS-коды: имена свои, чтобы не зависеть от макросов winternl.h. */
#define CVN_STATUS_OK ((NTSTATUS)0x00000000L)
#define CVN_STATUS_PENDING ((NTSTATUS)0x00000103L)
#define CVN_STATUS_CANCELLED ((NTSTATUS)0xC0000120L)

static HANDLE g_afd = NULL;
static void *g_iocp = NULL;
static CRITICAL_SECTION g_lock;
static int g_lock_ready = 0;
static int g_available = 0;
static cvn_afd_poll *g_active = NULL;

static cvn_ntcreatefile_fn p_nt_create_file = NULL;
static cvn_ntdevioctl_fn p_nt_device_ioctl = NULL;
static cvn_ntcancelioex_fn p_nt_cancel_io_ex = NULL;

static const WCHAR k_afd_name[] = L"\\Device\\Afd\\CvnPoll";

static int afd_resolve(void) {
  HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
  if (ntdll == NULL)
    ntdll = LoadLibraryW(L"ntdll.dll");
  if (ntdll == NULL)
    return -1;
  p_nt_create_file =
      (cvn_ntcreatefile_fn)(void *)GetProcAddress(ntdll, "NtCreateFile");
  p_nt_device_ioctl =
      (cvn_ntdevioctl_fn)(void *)GetProcAddress(ntdll, "NtDeviceIoControlFile");
  p_nt_cancel_io_ex =
      (cvn_ntcancelioex_fn)(void *)GetProcAddress(ntdll, "NtCancelIoFileEx");
  if (p_nt_create_file == NULL || p_nt_device_ioctl == NULL ||
      p_nt_cancel_io_ex == NULL)
    return -1;
  return 0;
}

static ULONG afd_events(uint32_t events) {
  ULONG ev = (ULONG)(CVN_AFD_POLL_LOCAL_CLOSE | CVN_AFD_POLL_ABORT |
                     CVN_AFD_POLL_CONNECT_FAIL);
  if ((events & CVN_IO_READ) != 0)
    ev |= (ULONG)(CVN_AFD_POLL_RECEIVE | CVN_AFD_POLL_ACCEPT |
                  CVN_AFD_POLL_DISCONNECT);
  if ((events & CVN_IO_WRITE) != 0)
    ev |= (ULONG)CVN_AFD_POLL_SEND;
  return ev;
}

static uint32_t afd_ready(const cvn_afd_poll *p) {
  ULONG ev = p->info.Handles[0].Events;
  uint32_t out = 0;
  if ((ev & CVN_AFD_POLL_RECEIVE) != 0)
    out |= CVN_IO_READ;
  if ((ev & CVN_AFD_POLL_SEND) != 0)
    out |= CVN_IO_WRITE;
  if ((ev & (CVN_AFD_POLL_DISCONNECT | CVN_AFD_POLL_ABORT |
             CVN_AFD_POLL_LOCAL_CLOSE | CVN_AFD_POLL_CONNECT_FAIL)) != 0)
    out |= CVN_IO_ERR;
  if (out == 0)
    out = CVN_IO_ERR;
  return out;
}

int cvn_afd_init(void *iocp) {
  IO_STATUS_BLOCK iosb;
  UNICODE_STRING name;
  OBJECT_ATTRIBUTES attr;
  HANDLE h = INVALID_HANDLE_VALUE;
  NTSTATUS st;
  const char *no_afd;

  no_afd = getenv("CVN_NO_AFD");
  if (no_afd != NULL && no_afd[0] != '\0' && no_afd[0] != '0')
    return -1;
  g_iocp = iocp;
  if (!g_lock_ready) {
    InitializeCriticalSection(&g_lock);
    g_lock_ready = 1;
  }
  if (afd_resolve() != 0)
    return -1;

  memset(&iosb, 0, sizeof iosb);
  memset(&name, 0, sizeof name);
  memset(&attr, 0, sizeof attr);
  name.Length = (USHORT)(sizeof(k_afd_name) - sizeof(WCHAR));
  name.MaximumLength = (USHORT)sizeof(k_afd_name);
  name.Buffer = (PWSTR)k_afd_name;
  attr.Length = (ULONG)sizeof attr;
  attr.RootDirectory = NULL;
  attr.ObjectName = &name;
  attr.Attributes = 0;
  attr.SecurityDescriptor = NULL;
  attr.SecurityQualityOfService = NULL;

  st = p_nt_create_file(&h, SYNCHRONIZE, &attr, &iosb, NULL, 0,
                        FILE_SHARE_READ | FILE_SHARE_WRITE, FILE_OPEN, 0, NULL,
                        0);
  if (st != CVN_STATUS_OK)
    return -1;
  if (CreateIoCompletionPort(h, (HANDLE)g_iocp, CVN_IOCP_AFD, 0) == NULL) {
    CloseHandle(h);
    return -1;
  }
  /* Синхронно завершённый опрос не должен порождать пакет: иначе узел можно
     разбудить дважды (сразу и пакетом). */
  if (!SetFileCompletionNotificationModes(
          h, FILE_SKIP_SET_EVENT_ON_HANDLE |
                 FILE_SKIP_COMPLETION_PORT_ON_SUCCESS)) {
    CloseHandle(h);
    return -1;
  }
  g_afd = h;
  g_available = 1;
  return 0;
}

int cvn_afd_available(void) { return g_available; }

int cvn_afd_pending(void) {
  cvn_afd_poll *p;
  int n = 0;
  if (!g_lock_ready)
    return 0;
  EnterCriticalSection(&g_lock);
  for (p = g_active; p != NULL; p = p->next)
    n++;
  LeaveCriticalSection(&g_lock);
  return n;
}

static void afd_deactivate(cvn_afd_poll *p) {
  cvn_afd_poll **pp;
  if (!g_lock_ready)
    return;
  EnterCriticalSection(&g_lock);
  pp = &g_active;
  while (*pp != NULL) {
    if (*pp == p) {
      *pp = p->next;
      break;
    }
    pp = &(*pp)->next;
  }
  p->active = 0;
  LeaveCriticalSection(&g_lock);
}

int cvn_afd_arm(cvn_afd_poll *p, int fd, uint32_t events, void *owner) {
  NTSTATUS st;
  cvn_afd_poll *q;
  if (!g_available || p == NULL || fd < 0)
    return -1;

  memset(p, 0, sizeof *p);
  p->fd = fd;
  p->events = events;
  p->owner = owner;
  p->info.Timeout.QuadPart = INT64_MAX;
  p->info.NumberOfHandles = 1;
  p->info.Exclusive = 0;
  p->info.Handles[0].Handle = (HANDLE)(uintptr_t)fd;
  p->info.Handles[0].Events = afd_events(events);
  p->info.Handles[0].Status = CVN_STATUS_PENDING;
  p->iosb.Status = CVN_STATUS_PENDING;
  p->iosb.Information = 0;

  EnterCriticalSection(&g_lock);
  /* Один ждущий на fd: иначе оба пакета разбудят обе задачи, а прочитает
     данные только одна. Список активных опросов мал (это только сырые
     дескрипторы), поэтому линейный поиск здесь допустим. */
  for (q = g_active; q != NULL; q = q->next) {
    if (q->fd == fd) {
      LeaveCriticalSection(&g_lock);
      return -2;
    }
  }
  p->active = 1;
  p->next = g_active;
  g_active = p;
  LeaveCriticalSection(&g_lock);

  cvn_stats_inc(CVN_ST_FD_REGS);
  st = p_nt_device_ioctl(g_afd, NULL, NULL, &p->iosb, &p->iosb,
                         CVN_AFD_IOCTL_POLL, &p->info,
                         (ULONG)sizeof p->info, &p->info,
                         (ULONG)sizeof p->info);
  if (st == CVN_STATUS_PENDING)
    return 0;
  if (st == CVN_STATUS_OK) {
    /* Пакета не будет (FILE_SKIP_COMPLETION_PORT_ON_SUCCESS): отдаём
       готовность сразу, чтобы задача не парковалась зря. */
    p->ready = afd_ready(p);
    afd_deactivate(p);
    return 1;
  }
  afd_deactivate(p);
  return -1;
}

void cvn_afd_cancel_fd(int fd) {
  cvn_afd_poll *p;
  if (!g_available || !g_lock_ready)
    return;
  EnterCriticalSection(&g_lock);
  for (p = g_active; p != NULL; p = p->next) {
    if (p->fd == fd)
      break;
  }
  if (p != NULL) {
    IO_STATUS_BLOCK cancel_iosb;
    memset(&cancel_iosb, 0, sizeof cancel_iosb);
    (void)p_nt_cancel_io_ex(g_afd, &p->iosb, &cancel_iosb);
  }
  LeaveCriticalSection(&g_lock);
}

void cvn_afd_cancel_all(void) {
  cvn_afd_poll *p;
  if (!g_available || !g_lock_ready)
    return;
  EnterCriticalSection(&g_lock);
  for (p = g_active; p != NULL; p = p->next) {
    IO_STATUS_BLOCK cancel_iosb;
    memset(&cancel_iosb, 0, sizeof cancel_iosb);
    (void)p_nt_cancel_io_ex(g_afd, &p->iosb, &cancel_iosb);
  }
  LeaveCriticalSection(&g_lock);
}

int cvn_afd_dispatch(void *overlapped, void **owner_out,
                     uint32_t *events_out) {
  cvn_afd_poll *p = (cvn_afd_poll *)overlapped;
  cvn_afd_poll *q;
  NTSTATUS st;
  uint32_t ready;
  int found = 0;

  if (owner_out == NULL || events_out == NULL)
    return 0;
  *owner_out = NULL;
  *events_out = 0;
  if (!g_available || !g_lock_ready || p == NULL)
    return 0;

  /* Пакет принадлежит нам, только если узел ещё в списке активных: запоздавший
     пакет отменённого опроса не должен будить задачу повторно. */
  EnterCriticalSection(&g_lock);
  for (q = g_active; q != NULL; q = q->next) {
    if (q == p) {
      found = 1;
      break;
    }
  }
  if (found)
    p->active = 0;
  LeaveCriticalSection(&g_lock);
  if (!found)
    return 0;

  st = p->iosb.Status;
  if (st == CVN_STATUS_PENDING)
    return 0;
  if (st == CVN_STATUS_OK)
    ready = afd_ready(p);
  else
    ready = CVN_IO_ERR;
  afd_deactivate(p);
  *owner_out = p->owner;
  *events_out = ready;
  return 1;
}

void cvn_afd_shutdown(void) {
  cvn_afd_cancel_all();
  if (g_afd != NULL) {
    CloseHandle(g_afd);
    g_afd = NULL;
  }
  g_available = 0;
  if (g_lock_ready) {
    DeleteCriticalSection(&g_lock);
    g_lock_ready = 0;
  }
  g_active = NULL;
}

#else /* !_WIN32 */

/* Файл попадает в общий список исходников рантайма и на POSIX; пустой
   единицы трансляции избегаем одним typedef'ом. */
typedef int cvn_afd_posix_unused;

#endif /* _WIN32 */
