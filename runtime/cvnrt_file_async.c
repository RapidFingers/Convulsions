/* Асинхронные файлы: overlapped I/O + порт завершения event loop'а.
 *
 * Конвейер: фибра занимает хэндл -> submit (ReadFile/WriteFile с OVERLAPPED и
 * явным смещением) -> парковка в cvn_io_wait. Пакет завершения забирает поток
 * event loop'а (он же владелец IOCP) и вызывает done-колбэк операции, который
 * двигает позицию, снимает занятость хэндла и будит фиберу.
 *
 * Пакет ставится в порт даже при синхронном завершении операции, поэтому путь
 * один: после submit всегда ждём пакет. Ошибка, при которой операция вообще не
 * началась (например ERROR_HANDLE_EOF), завершается на месте.
 *
 * FlushFileBuffers не поддерживает overlapped, поэтому сброс на диск уходит в
 * отдельный поток; фибра при этом тоже паркуется.
 *
 * Для других платформ здесь заглушка: синхронный путь живёт в cvnrt_file.c,
 * а сюда добавляется io_uring-поток с тем же контрактом submit/cancel/reap
 * (см. cvn_async_op и cvn_io_* в cvnrt_internal.h).
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_file_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

static cvn_result_ptr ptr_error(int32_t code, uintptr_t payload) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = make_error(code, (int32_t)payload);
  return r;
}

#ifdef _WIN32

#include <windows.h>
#include "cvnrt_async.h"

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

enum { CVN_OP_READ = 1, CVN_OP_WRITE = 2, CVN_OP_FLUSH = 3 };

typedef struct cvn_file_op {
  cvn_async_op hdr; /* первое поле: пакет из порта указывает на него */
  cvn_file *file;
  cvn_task *task;
  int kind;
  void *buf;
  int64_t len;
  int64_t offset;
  struct cvn_file_op *next;
} cvn_file_op;

static CRITICAL_SECTION g_io_lock;
static INIT_ONCE g_io_once = INIT_ONCE_STATIC_INIT;
static CONDITION_VARIABLE g_flush_cv;

static HANDLE g_flush_thread = NULL;
static int g_flush_stop = 0;
static int g_started = 0;
static cvn_file_op *g_flush_head = NULL;
static cvn_file_op *g_flush_tail = NULL;
static volatile LONG g_pending = 0;

static void io_shutdown(void);

static void file_op_done(cvn_async_op *hop, int64_t bytes, int32_t code);

static BOOL CALLBACK io_once_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  InitializeCriticalSection(&g_io_lock);
  InitializeConditionVariable(&g_flush_cv);
  return TRUE;
}

static void io_lock_enter(void) {
  (void)InitOnceExecuteOnce(&g_io_once, io_once_cb, NULL, NULL);
  EnterCriticalSection(&g_io_lock);
}

static void io_lock_leave(void) { LeaveCriticalSection(&g_io_lock); }

static cvn_file_op *op_alloc(cvn_file *f, int kind) {
  cvn_result_ptr r =
      cvn_alloc_aligned(f->alloc, (int64_t)sizeof(cvn_file_op), 8);
  cvn_file_op *op;
  if (r.tag != 0u)
    return NULL;
  op = (cvn_file_op *)r.u.ok;
  memset(op, 0, sizeof *op);
  op->hdr.done = file_op_done;
  op->hdr.handle = f->handle;
  op->file = f;
  op->kind = kind;
  op->task = cvn_task_current();
  op->offset = f->pos;
  return op;
}

/* done-колбэк операции (поток loop'а или submitting-поток при немедленной
   ошибке). Порядок важен: занятость хэндла снимается ДО публикации, иначе
   разбуженная фибра успевает начать следующую операцию и получает
   WOULD_BLOCK. */
static void file_op_done(cvn_async_op *hop, int64_t bytes, int32_t code) {
  cvn_file_op *op = (cvn_file_op *)hop;
  cvn_file *f = op->file;
  cvn_allocator a = f != NULL ? f->alloc : cvn_c_allocator();
  cvn_task *task = op->task;

  cvn_async_op_end(hop);
  (void)InterlockedDecrement(&g_pending);
  if (f != NULL && code == CVN_OK && op->kind != CVN_OP_FLUSH)
    f->pos = op->offset + bytes;
  if (f != NULL)
    cvn_file_op_done(f);
  cvn_io_complete(task, bytes, code);
  cvn_free_bytes(a, op, (int64_t)sizeof *op);
}

/* --------------------------------------------- поток сброса на диск --- */

static DWORD WINAPI flusher_proc(LPVOID param) {
  (void)param;
  for (;;) {
    cvn_file_op *op;
    io_lock_enter();
    while (g_flush_head == NULL && !g_flush_stop)
      (void)SleepConditionVariableCS(&g_flush_cv, &g_io_lock, INFINITE);
    if (g_flush_head == NULL && g_flush_stop) {
      io_lock_leave();
      break;
    }
    op = g_flush_head;
    g_flush_head = op->next;
    if (g_flush_head == NULL)
      g_flush_tail = NULL;
    op->next = NULL;
    io_lock_leave();
    {
      cvn_error e = cvn_file_exec_flush(op->file);
      file_op_done(&op->hdr, 0, e.code);
    }
  }
  return 0;
}

static cvn_error backend_start(void) {
  cvn_error e = make_error(CVN_OK, 0);
  io_lock_enter();
  if (g_started) {
    io_lock_leave();
    return e;
  }
  if (cvn_iocp_handle() == NULL) {
    /* executor не запущен: асинхронный файл работать не может */
    io_lock_leave();
    return make_error(CVN_ERR_IO, 0);
  }
  g_flush_stop = 0;
  g_flush_thread = CreateThread(NULL, 0, flusher_proc, NULL, 0, NULL);
  if (g_flush_thread == NULL) {
    io_lock_leave();
    return make_error(CVN_ERR_IO, (int32_t)GetLastError());
  }
  g_started = 1;
  io_lock_leave();
  cvn_io_set_shutdown_hook(io_shutdown);
  return make_error(CVN_OK, 0);
}

/* Операции в полёте отменяет и разбирает loop (общий список cvn_async_op);
   здесь останавливаем только поток сброса. */
static void io_shutdown(void) {
  if (!g_started)
    return;
  io_lock_enter();
  g_flush_stop = 1;
  WakeAllConditionVariable(&g_flush_cv);
  io_lock_leave();
  if (g_flush_thread != NULL) {
    (void)WaitForSingleObject(g_flush_thread, INFINITE);
    (void)CloseHandle(g_flush_thread);
    g_flush_thread = NULL;
  }
  g_started = 0;
}

/* ------------------------------------------------------------ операции --- */

static void fill_ov(OVERLAPPED *ov, int64_t pos) {
  memset(ov, 0, sizeof *ov);
  ov->Offset = (DWORD)((uint64_t)pos & 0xFFFFFFFFu);
  ov->OffsetHigh = (DWORD)(((uint64_t)pos >> 32) & 0xFFFFFFFFu);
}

/* Возвращает 1, если операция принята ядром и пакет завершения будет;
   0 — операция завершилась/не началась сразу, результат в *err. */
static int submit_read(cvn_file_op *op, cvn_error *err) {
  cvn_file *f = op->file;
  DWORD want = (DWORD)op->len;

  fill_ov(&op->hdr.ov, op->offset);
  if (!ReadFile((HANDLE)f->handle, op->buf, want, NULL, &op->hdr.ov)) {
    DWORD e = GetLastError();
    if (e != ERROR_IO_PENDING) {
      *err = make_error(e == ERROR_HANDLE_EOF ? CVN_OK : CVN_ERR_IO,
                        (uintptr_t)e);
      return 0;
    }
  }
  *err = make_error(CVN_OK, 0);
  return 1;
}

static int submit_write(cvn_file_op *op, cvn_error *err) {
  cvn_file *f = op->file;
  DWORD want = (DWORD)op->len;

  if (f->append) {
    int64_t size = cvn_file_size(f);
    if (size < 0) {
      *err = make_error(CVN_ERR_IO, (int32_t)GetLastError());
      return 0;
    }
    op->offset = size;
  }
  fill_ov(&op->hdr.ov, op->offset);
  if (!WriteFile((HANDLE)f->handle, op->buf, want, NULL, &op->hdr.ov)) {
    DWORD e = GetLastError();
    if (e != ERROR_IO_PENDING) {
      *err = make_error(CVN_ERR_IO, (int32_t)e);
      return 0;
    }
  }
  *err = make_error(CVN_OK, 0);
  return 1;
}

/* Общая часть async-операции: занять хэндл, submit, дождаться завершения. */
static cvn_result_i64 run_io(cvn_file *f, int kind, void *buf, int64_t len) {
  cvn_file_op *op;
  cvn_error e = make_error(CVN_OK, 0);
  int64_t bytes = 0;
  int32_t code;
  int pending;

  if (len > CVN_FILE_MAX_IO)
    len = CVN_FILE_MAX_IO;
  if (cvn_task_current() == NULL)
    return i64_error(make_error(CVN_ERR_IO, 0));
  if (!cvn_file_enter(f))
    return i64_error(make_error(
        atomic_load(&f->closed) ? CVN_ERR_CLOSED : CVN_ERR_WOULD_BLOCK, 0));
  op = op_alloc(f, kind);
  if (op == NULL) {
    cvn_file_leave(f);
    return i64_error(make_error(CVN_ERR_OOM, 0));
  }
  op->buf = buf;
  op->len = len;
  (void)atomic_fetch_add(&f->refs, 1);
  (void)InterlockedIncrement(&g_pending);
  cvn_async_op_begin(&op->hdr);
  pending = (kind == CVN_OP_READ) ? submit_read(op, &e)
                                  : submit_write(op, &e);
  if (!pending)
    file_op_done(&op->hdr, 0, e.code);
  code = cvn_io_wait(&bytes);
  if (code != CVN_OK)
    return i64_error(make_error(code, 0));
  return i64_ok(bytes);
}

static cvn_result_i64 async_read(cvn_file *f, void *buf, int64_t max_bytes) {
  return run_io(f, CVN_OP_READ, buf, max_bytes);
}

static cvn_error async_write(cvn_file *f, void *buf, int64_t len) {
  cvn_result_i64 r;
  int64_t want = len > CVN_FILE_MAX_IO ? CVN_FILE_MAX_IO : len;
  if (want <= 0)
    return make_error(CVN_OK, 0);
  r = run_io(f, CVN_OP_WRITE, buf, len);
  if (r.tag != 0u)
    return r.u.err;
  if (r.u.ok != want)
    return make_error(CVN_ERR_IO, 0);
  return make_error(CVN_OK, 0);
}

static cvn_error async_flush(cvn_file *f) {
  cvn_file_op *op;
  int32_t code;

  if (cvn_task_current() == NULL)
    return make_error(CVN_ERR_IO, 0);
  if (!cvn_file_enter(f))
    return make_error(
        atomic_load(&f->closed) ? CVN_ERR_CLOSED : CVN_ERR_WOULD_BLOCK, 0);
  op = op_alloc(f, CVN_OP_FLUSH);
  if (op == NULL) {
    cvn_file_leave(f);
    return make_error(CVN_ERR_OOM, 0);
  }
  (void)atomic_fetch_add(&f->refs, 1);
  (void)InterlockedIncrement(&g_pending);
  io_lock_enter();
  op->next = NULL;
  if (g_flush_tail != NULL)
    g_flush_tail->next = op;
  else
    g_flush_head = op;
  g_flush_tail = op;
  WakeConditionVariable(&g_flush_cv);
  io_lock_leave();
  code = cvn_io_wait(NULL);
  return make_error(code, 0);
}

static const cvn_file_async_ops g_async_ops = {
    async_read, async_write, async_flush};

cvn_result_ptr cvn_file_open_async(cvn_allocator a, cvn_string path,
                                   cvn_string mode) {
  cvn_error e = backend_start();
  int32_t code = CVN_ERR_IO;
  uintptr_t payload = 0;
  cvn_file *f;
  if (e.code != CVN_OK)
    return ptr_error(CVN_ERR_IO, e.detail);
  f = cvn_file_open_state(a, path, mode, &code, &payload);
  if (f == NULL)
    return ptr_error(code, payload);
  if (CreateIoCompletionPort((HANDLE)f->handle, (HANDLE)cvn_iocp_handle(),
                             (ULONG_PTR)f, 0) == NULL) {
    uintptr_t err = (uintptr_t)GetLastError();
    cvn_file_free(f);
    return ptr_error(CVN_ERR_IO, err);
  }
  f->aops = &g_async_ops;
  {
    cvn_result_ptr r;
    memset(&r, 0, sizeof r);
    r.tag = 0u;
    r.u.ok = f;
    return r;
  }
}

int64_t cvn_file_pending(void) {
  return (int64_t)InterlockedCompareExchange(&g_pending, 0, 0);
}

#else /* не-Windows: асинхронный файловый путь не реализован */

cvn_result_ptr cvn_file_open_async(cvn_allocator a, cvn_string path,
                                   cvn_string mode) {
  (void)a;
  (void)path;
  (void)mode;
  /* Сюда добавляется backend: io_uring-поток (Linux) или пул блокирующих
     потоков; контракт — submit/cancel/reap и cvn_io_complete. */
  return ptr_error(CVN_ERR_IO, 0);
}

int64_t cvn_file_pending(void) { return 0; }

#endif
