/* Файлы: состояние хэндла, синхронные операции, платформенный слой.
 *
 * Windows: хэндл открывается с FILE_FLAG_OVERLAPPED, операция строится по
 * явному смещению (позиция ведётся нами). «Синхронный» путь — тот же submit
 * плюс ожидание результата на месте через GetOverlappedResult(bWait).
 * POSIX: pread/pwrite по смещению. Асинхронный backend — cvnrt_file_async.c.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_file_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#define CVN_FILE_PATH_CHARS 1024

typedef struct {
  int rd;
  int wr;
  int ap;
  int plus;
} cvn_file_mode;

static cvn_result_ptr ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr ptr_error(int32_t code, uintptr_t payload) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = make_error(code, payload);
  return r;
}

static cvn_result_i64 i64_ok(int64_t v) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = v;
  return r;
}

static cvn_result_i64 i64_error(cvn_error e) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

static int parse_mode(cvn_string s, cvn_file_mode *md) {
  int64_t i = 0;
  if (s.ptr == NULL || s.len <= 0 || s.len > 4)
    return -1;
  memset(md, 0, sizeof *md);
  switch (s.ptr[0]) {
    case 'r':
      md->rd = 1;
      break;
    case 'w':
      md->wr = 1;
      break;
    case 'a':
      md->ap = 1;
      break;
    default:
      return -1;
  }
  for (i = 1; i < s.len; i++) {
    char c = s.ptr[i];
    if (c == '+')
      md->plus = 1;
    else if (c == 'b')
      ; /* бинарный режим: единственный поддерживаемый */
    else
      return -1;
  }
  return 0;
}

static void close_platform_once(cvn_file *f);
static void maybe_close_platform(cvn_file *f);

/* ------------------------------------------------------------- Windows --- */

#ifdef _WIN32

static cvn_error win_map_error(DWORD err) {
  if (err == ERROR_HANDLE_EOF)
    return make_error(CVN_OK, 0);
  if (err == ERROR_OPERATION_ABORTED)
    return make_error(CVN_ERR_CANCELLED, 0);
  return make_error(CVN_ERR_IO, (uintptr_t)err);
}

static void *platform_open(cvn_string path, const cvn_file_mode *md,
                           int64_t *pos_out, uintptr_t *errcode) {
  wchar_t wpath[CVN_FILE_PATH_CHARS];
  int n;
  DWORD access;
  DWORD disposition;
  HANDLE h;
  int64_t pos = 0;

  *errcode = 0;
  *pos_out = 0;
  if (path.ptr == NULL || path.len <= 0 || path.len >= 0x7FFFFFFF) {
    *errcode = (uintptr_t)ERROR_INVALID_PARAMETER;
    return NULL;
  }
  n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.ptr,
                          (int)path.len, wpath, CVN_FILE_PATH_CHARS - 1);
  if (n <= 0) {
    *errcode = (uintptr_t)GetLastError();
    return NULL;
  }
  wpath[n] = L'\0';

  if (md->plus) {
    access = GENERIC_READ | GENERIC_WRITE;
    disposition = md->wr ? CREATE_ALWAYS
                         : (md->ap ? OPEN_ALWAYS : OPEN_EXISTING);
  } else if (md->rd) {
    access = GENERIC_READ;
    disposition = OPEN_EXISTING;
  } else {
    access = GENERIC_WRITE;
    disposition = md->ap ? OPEN_ALWAYS : CREATE_ALWAYS;
  }

  /* Разделяем чтение/запись/удаление: файл можно читать, пока его пишут
     (типичный случай — лог-файл), и удалить, пока он открыт. */
  h = CreateFileW(wpath, access,
                  FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                  disposition,
                  FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL);
  if (h == INVALID_HANDLE_VALUE) {
    *errcode = (uintptr_t)GetLastError();
    return NULL;
  }
  if (md->ap) {
    LARGE_INTEGER size;
    if (GetFileSizeEx(h, &size))
      pos = (int64_t)size.QuadPart;
  }
  *pos_out = pos;
  return (void *)h;
}

static void platform_close_handle(void *h) {
  if (h != NULL) {
    CancelIoEx((HANDLE)h, NULL);
    CloseHandle((HANDLE)h);
  }
}

static void platform_close(cvn_file *f) {
  if (f->handle != NULL) {
    platform_close_handle(f->handle);
    f->handle = NULL;
  }
}

static void platform_cancel(cvn_file *f) {
  if (f->handle != NULL)
    (void)CancelIoEx((HANDLE)f->handle, NULL);
}

static int64_t platform_size(cvn_file *f) {
  LARGE_INTEGER size;
  if (!GetFileSizeEx((HANDLE)f->handle, &size))
    return -1;
  return (int64_t)size.QuadPart;
}

static void fill_overlapped(OVERLAPPED *ov, int64_t pos) {
  memset(ov, 0, sizeof *ov);
  ov->Offset = (DWORD)((uint64_t)pos & 0xFFFFFFFFu);
  ov->OffsetHigh = (DWORD)(((uint64_t)pos >> 32) & 0xFFFFFFFFu);
}

cvn_error cvn_file_exec_read(cvn_file *f, void *buf, int64_t max_bytes,
                             int64_t *bytes_out) {
  OVERLAPPED ov;
  DWORD got = 0;
  DWORD want;
  DWORD err;

  *bytes_out = 0;
  if (max_bytes > CVN_FILE_MAX_IO)
    max_bytes = CVN_FILE_MAX_IO;
  want = (DWORD)max_bytes;
  fill_overlapped(&ov, f->pos);
  if (!ReadFile((HANDLE)f->handle, buf, want, &got, &ov)) {
    err = GetLastError();
    if (err != ERROR_IO_PENDING) {
      cvn_error e = win_map_error(err);
      if (e.code != 0)
        return e;
      return make_error(CVN_OK, 0); /* EOF */
    }
    if (!GetOverlappedResult((HANDLE)f->handle, &ov, &got, TRUE)) {
      cvn_error e = win_map_error(GetLastError());
      if (e.code != 0)
        return e;
      return make_error(CVN_OK, 0); /* EOF */
    }
  }
  *bytes_out = (int64_t)got;
  f->pos += (int64_t)got;
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_exec_write(cvn_file *f, void *buf, int64_t len) {
  OVERLAPPED ov;
  DWORD put = 0;
  DWORD want;
  DWORD err;

  if (len <= 0)
    return make_error(CVN_OK, 0);
  if (len > CVN_FILE_MAX_IO)
    len = CVN_FILE_MAX_IO;
  want = (DWORD)len;
  if (f->append) {
    int64_t size = platform_size(f);
    if (size < 0)
      return make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
    f->pos = size;
  }
  fill_overlapped(&ov, f->pos);
  if (!WriteFile((HANDLE)f->handle, buf, want, &put, &ov)) {
    err = GetLastError();
    if (err != ERROR_IO_PENDING)
      return win_map_error(err);
    if (!GetOverlappedResult((HANDLE)f->handle, &ov, &put, TRUE))
      return win_map_error(GetLastError());
  }
  f->pos += (int64_t)put;
  if (put != want)
    return make_error(CVN_ERR_IO, 0);
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_exec_flush(cvn_file *f) {
  if (!FlushFileBuffers((HANDLE)f->handle))
    return make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_remove(cvn_string path) {
  wchar_t wpath[CVN_FILE_PATH_CHARS];
  int n;
  if (path.ptr == NULL || path.len <= 0 || path.len >= 0x7FFFFFFF)
    return make_error(CVN_ERR_INVALID, 0);
  n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.ptr,
                          (int)path.len, wpath, CVN_FILE_PATH_CHARS - 1);
  if (n <= 0)
    return make_error(CVN_ERR_INVALID, (uintptr_t)GetLastError());
  wpath[n] = L'\0';
  if (!DeleteFileW(wpath))
    return make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
  return make_error(CVN_OK, 0);
}

/* --------------------------------------------------------------- POSIX --- */

#else

static void *platform_open(cvn_string path, const cvn_file_mode *md,
                           int64_t *pos_out, uintptr_t *errcode) {
  char buf[CVN_FILE_PATH_CHARS];
  int flags;
  int fd;
  int64_t pos = 0;

  *errcode = 0;
  *pos_out = 0;
  if (path.ptr == NULL || path.len <= 0 || path.len >= CVN_FILE_PATH_CHARS) {
    *errcode = (uintptr_t)EINVAL;
    return NULL;
  }
  memcpy(buf, path.ptr, (size_t)path.len);
  buf[path.len] = '\0';

  if (md->plus)
    flags = O_RDWR;
  else if (md->rd)
    flags = O_RDONLY;
  else
    flags = O_WRONLY;
  if (md->wr)
    flags |= O_CREAT | O_TRUNC;
  if (md->ap)
    flags |= O_CREAT;
  fd = open(buf, flags | O_CLOEXEC, 0644);
  if (fd < 0) {
    *errcode = (uintptr_t)errno;
    return NULL;
  }
  if (md->ap) {
    struct stat st;
    if (fstat(fd, &st) == 0)
      pos = (int64_t)st.st_size;
  }
  *pos_out = pos;
  return (void *)(intptr_t)fd;
}

static void platform_close_fd(intptr_t fd) {
  if (fd >= 0)
    close((int)fd);
}

static void platform_close(cvn_file *f) {
  if (f->fd >= 0) {
    platform_close_fd(f->fd);
    f->fd = -1;
  }
}

static void platform_cancel(cvn_file *f) {
  (void)f; /* синхронный путь отменять нечего */
}

static int64_t platform_size(cvn_file *f) {
  struct stat st;
  if (fstat((int)f->fd, &st) != 0)
    return -1;
  return (int64_t)st.st_size;
}

cvn_error cvn_file_exec_read(cvn_file *f, void *buf, int64_t max_bytes,
                             int64_t *bytes_out) {
  ssize_t n;
  *bytes_out = 0;
  if (max_bytes > CVN_FILE_MAX_IO)
    max_bytes = CVN_FILE_MAX_IO;
  do {
    n = pread((int)f->fd, buf, (size_t)max_bytes, (off_t)f->pos);
  } while (n < 0 && errno == EINTR);
  if (n < 0)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  *bytes_out = (int64_t)n;
  f->pos += (int64_t)n;
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_exec_write(cvn_file *f, void *buf, int64_t len) {
  int64_t off = 0;
  if (len <= 0)
    return make_error(CVN_OK, 0);
  if (len > CVN_FILE_MAX_IO)
    len = CVN_FILE_MAX_IO;
  if (f->append) {
    int64_t size = platform_size(f);
    if (size < 0)
      return make_error(CVN_ERR_IO, (uintptr_t)errno);
    f->pos = size;
  }
  while (off < len) {
    ssize_t n = pwrite((int)f->fd, (const char *)buf + off,
                       (size_t)(len - off), (off_t)(f->pos + off));
    if (n < 0) {
      if (errno == EINTR)
        continue;
      return make_error(CVN_ERR_IO, (uintptr_t)errno);
    }
    if (n == 0)
      break;
    off += (int64_t)n;
  }
  f->pos += off;
  if (off != len)
    return make_error(CVN_ERR_IO, 0);
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_exec_flush(cvn_file *f) {
  if (fsync((int)f->fd) != 0)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  return make_error(CVN_OK, 0);
}

cvn_error cvn_file_remove(cvn_string path) {
  char buf[CVN_FILE_PATH_CHARS];
  if (path.ptr == NULL || path.len <= 0 || path.len >= CVN_FILE_PATH_CHARS)
    return make_error(CVN_ERR_INVALID, 0);
  memcpy(buf, path.ptr, (size_t)path.len);
  buf[path.len] = '\0';
  if (unlink(buf) != 0)
    return make_error(CVN_ERR_IO, (uintptr_t)errno);
  return make_error(CVN_OK, 0);
}

#endif

/* ---------------------------------------------------------- состояние --- */

cvn_file *cvn_file_state_new(cvn_allocator a, void *handle, intptr_t fd,
                             int64_t pos, int can_read, int can_write,
                             int append) {
  cvn_result_ptr r = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_file), 8);
  cvn_file *f;
  if (r.tag != 0u)
    return NULL;
  f = (cvn_file *)r.u.ok;
  memset(f, 0, sizeof *f);
  f->handle = handle;
  f->fd = fd;
  f->pos = pos;
  f->can_read = can_read;
  f->can_write = can_write;
  f->append = append;
  f->alloc = a;
  f->aops = NULL;
  atomic_init(&f->pending, 0);
  atomic_init(&f->closed, 0);
  atomic_init(&f->os_closed, 0);
  atomic_init(&f->refs, 1);
  return f;
}

static void close_platform_once(cvn_file *f) {
  if (atomic_exchange(&f->os_closed, 1) != 0)
    return;
  platform_close(f);
}

/* Закрывает OS-хэндл, когда логически закрыто и операций в полёте нет. */
static void maybe_close_platform(cvn_file *f) {
  if (!atomic_load(&f->closed))
    return;
  if (atomic_load(&f->pending) != 0)
    return;
  close_platform_once(f);
}

int cvn_file_enter(cvn_file *f) {
  int expected = 0;
  if (atomic_load(&f->closed))
    return 0;
  return atomic_compare_exchange_strong(&f->pending, &expected, 1) ? 1 : 0;
}

void cvn_file_leave(cvn_file *f) {
  atomic_store(&f->pending, 0);
}

void cvn_file_release(cvn_file *f) {
  cvn_allocator a;
  if (f == NULL)
    return;
  if (atomic_fetch_sub(&f->refs, 1) != 1)
    return;
  a = f->alloc;
  close_platform_once(f);
  cvn_free_bytes(a, f, (int64_t)sizeof *f);
}

void cvn_file_op_done(cvn_file *f) {
  cvn_file_leave(f);
  maybe_close_platform(f);
  cvn_file_release(f);
}

int64_t cvn_file_size(cvn_file *f) {
  if (f == NULL || atomic_load(&f->closed))
    return -1;
  return platform_size(f);
}

/* ---------------------------------------------------- открытие и API --- */

cvn_file *cvn_file_open_state(cvn_allocator a, cvn_string path,
                              cvn_string mode, int32_t *code_out,
                              uintptr_t *payload_out) {
  cvn_file_mode md;
  void *handle;
  int64_t pos = 0;
  uintptr_t raw = 0;
  void *h;
  intptr_t fd;

  if (code_out != NULL)
    *code_out = CVN_ERR_IO;
  if (payload_out != NULL)
    *payload_out = 0;
  if (a.vtable == NULL || a.vtable->alloc == NULL) {
    if (code_out != NULL)
      *code_out = CVN_ERR_NO_ALLOC;
    return NULL;
  }
  if (parse_mode(mode, &md) != 0 || path.ptr == NULL || path.len <= 0) {
    if (code_out != NULL)
      *code_out = CVN_ERR_INVALID;
    return NULL;
  }
  handle = platform_open(path, &md, &pos, &raw);
  if (handle == NULL) {
    if (payload_out != NULL)
      *payload_out = raw;
    return NULL;
  }
#ifdef _WIN32
  h = handle;
  fd = -1;
#else
  h = NULL;
  fd = (intptr_t)handle;
#endif
  {
    cvn_file *f = cvn_file_state_new(a, h, fd, pos, md.rd || md.plus,
                                     md.wr || md.ap || md.plus, md.ap);
    if (f == NULL) {
      if (code_out != NULL)
        *code_out = CVN_ERR_OOM;
#ifdef _WIN32
      platform_close_handle(h);
#else
      platform_close_fd(fd);
#endif
      return NULL;
    }
    if (code_out != NULL)
      *code_out = CVN_OK;
    return f;
  }
}

cvn_result_ptr cvn_file_open(cvn_allocator a, cvn_string path,
                             cvn_string mode) {
  int32_t code = CVN_ERR_IO;
  uintptr_t payload = 0;
  cvn_file *f = cvn_file_open_state(a, path, mode, &code, &payload);
  if (f == NULL)
    return ptr_error(code, payload);
  return ptr_ok(f);
}

cvn_result_i64 cvn_file_read(void *state, void *buf, int64_t max_bytes) {
  cvn_file *f = (cvn_file *)state;
  cvn_error e;
  int64_t n = 0;

  if (f == NULL || buf == NULL || max_bytes <= 0)
    return i64_error(make_error(CVN_ERR_INVALID, 0));
  if (atomic_load(&f->closed))
    return i64_error(make_error(CVN_ERR_CLOSED, 0));
  if (!f->can_read)
    return i64_error(make_error(CVN_ERR_IO, 0));
  if (f->aops != NULL)
    return f->aops->read(f, buf, max_bytes);
  if (!cvn_file_enter(f))
    return i64_error(make_error(
        atomic_load(&f->closed) ? CVN_ERR_CLOSED : CVN_ERR_WOULD_BLOCK, 0));
  e = cvn_file_exec_read(f, buf, max_bytes, &n);
  cvn_file_leave(f);
  if (e.code != 0)
    return i64_error(e);
  return i64_ok(n);
}

cvn_error cvn_file_write(void *state, void *buf, int64_t len) {
  cvn_file *f = (cvn_file *)state;
  cvn_error e;

  if (f == NULL || buf == NULL || len < 0)
    return make_error(CVN_ERR_INVALID, 0);
  if (atomic_load(&f->closed))
    return make_error(CVN_ERR_CLOSED, 0);
  if (!f->can_write)
    return make_error(CVN_ERR_IO, 0);
  if (f->aops != NULL)
    return f->aops->write(f, buf, len);
  if (!cvn_file_enter(f))
    return make_error(
        atomic_load(&f->closed) ? CVN_ERR_CLOSED : CVN_ERR_WOULD_BLOCK, 0);
  e = cvn_file_exec_write(f, buf, len);
  cvn_file_leave(f);
  return e;
}

cvn_error cvn_file_flush(void *state) {
  cvn_file *f = (cvn_file *)state;
  cvn_error e;

  if (f == NULL)
    return make_error(CVN_ERR_INVALID, 0);
  if (atomic_load(&f->closed))
    return make_error(CVN_ERR_CLOSED, 0);
  if (f->aops != NULL)
    return f->aops->flush(f);
  if (!cvn_file_enter(f))
    return make_error(
        atomic_load(&f->closed) ? CVN_ERR_CLOSED : CVN_ERR_WOULD_BLOCK, 0);
  e = cvn_file_exec_flush(f);
  cvn_file_leave(f);
  return e;
}

cvn_error cvn_file_seek(void *state, int64_t offset) {
  cvn_file *f = (cvn_file *)state;
  if (f == NULL || offset < 0)
    return make_error(CVN_ERR_INVALID, 0);
  if (atomic_load(&f->closed))
    return make_error(CVN_ERR_CLOSED, 0);
  if (atomic_load(&f->pending) != 0)
    return make_error(CVN_ERR_WOULD_BLOCK, 0);
  f->pos = offset;
  return make_error(CVN_OK, 0);
}

int64_t cvn_file_tell(void *state) {
  cvn_file *f = (cvn_file *)state;
  if (f == NULL || atomic_load(&f->closed))
    return -1;
  return f->pos;
}

cvn_error cvn_file_close(void *state) {
  cvn_file *f = (cvn_file *)state;
  if (f == NULL)
    return make_error(CVN_ERR_INVALID, 0);
  if (atomic_exchange(&f->closed, 1) == 0)
    platform_cancel(f);
  maybe_close_platform(f);
  return make_error(CVN_OK, 0);
}

void cvn_file_free(void *state) {
  cvn_file *f = (cvn_file *)state;
  if (f == NULL)
    return;
  (void)cvn_file_close(state);
  cvn_file_release(f);
}
