/* Внутреннее устройство файлового хэндла; не публичный ABI. */
#ifndef CVNRT_FILE_INTERNAL_H
#define CVNRT_FILE_INTERNAL_H

#include "cvnrt.h"
#include "cvnrt_internal.h"
#include "cvnrt_file.h"

#include <stdatomic.h>

typedef struct cvn_file cvn_file;
typedef struct cvn_file_async_ops cvn_file_async_ops;

struct cvn_file {
  void *handle;   /* Windows: HANDLE (FILE_FLAG_OVERLAPPED), NULL = закрыт. */
  intptr_t fd;    /* POSIX: дескриптор, -1 = закрыт. */
  int64_t pos;    /* Текущая позиция; обновляется после каждой операции. */
  int can_read;
  int can_write;
  int append;
  atomic_int pending;   /* 1 — операция в полёте. */
  atomic_int closed;    /* логическое закрытие. */
  atomic_int os_closed; /* ОС-хэндл уже закрыт. */
  atomic_int refs;      /* владелец + по одной на каждую операцию в полёте. */
  cvn_allocator alloc;
  const cvn_file_async_ops *aops; /* NULL = синхронный хэндл. */
};

struct cvn_file_async_ops {
  /* Реализация сама занимает хэндл (cvn_file_enter) и освобождает его
     на завершении операции; при немедленной ошибке — тоже освобождает. */
  cvn_result_i64 (*read)(cvn_file *f, void *buf, int64_t max_bytes);
  cvn_error      (*write)(cvn_file *f, void *buf, int64_t len);
  cvn_error      (*flush)(cvn_file *f);
};

/* --- Внутренний API ядра (cvnrt_file.c) для async-юнита --------------- */

#define CVN_FILE_MAX_IO ((int64_t)0x40000000) /* 1 ГиБ за одну операцию */

cvn_file *cvn_file_state_new(cvn_allocator a, void *handle, intptr_t fd,
                             int64_t pos, int can_read, int can_write,
                             int append);
/* Открывает файл; при ошибке возвращает NULL, код — в *code_out (CVN_ERR_*),
   платформенная деталь (errno/GetLastError) — в *payload_out. */
cvn_file *cvn_file_open_state(cvn_allocator a, cvn_string path,
                              cvn_string mode, int32_t *code_out,
                              uintptr_t *payload_out);

int  cvn_file_enter(cvn_file *f);   /* 1 — хэндл занят нами, 0 — занят/закрыт. */
void cvn_file_leave(cvn_file *f);
void cvn_file_release(cvn_file *f); /* drop ref; последняя ссылка освобождает. */
int64_t cvn_file_size(cvn_file *f); /* размер файла, -1 при ошибке. */

/* Завершение асинхронной операции: снять pending, закрыть OS-хэндл при
   необходимости, отпустить ссылку операции. */
void cvn_file_op_done(cvn_file *f);

cvn_error cvn_file_exec_read(cvn_file *f, void *buf, int64_t max_bytes,
                             int64_t *bytes_out);
cvn_error cvn_file_exec_write(cvn_file *f, void *buf, int64_t len);
cvn_error cvn_file_exec_flush(cvn_file *f);

#endif /* CVNRT_FILE_INTERNAL_H */
