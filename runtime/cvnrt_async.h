/* Общая асинхронная операция поверх IOCP (Windows).
 *
 * Event loop владеет портом завершения и сам разбирает пакеты: структура
 * операции начинается с OVERLAPPED, поэтому указатель из пакета — это
 * указатель на операцию. `done` вызывается в потоке loop'а: он публикует
 * результат (будит фиберу) и освобождает операцию.
 *
 * На POSIX этот слой не используется: там дескрипторы ждут готовности через
 * epoll (cvn_task_wait_fd), а файлы синхронны/заглушка.
 */
#ifndef CVNRT_ASYNC_H
#define CVNRT_ASYNC_H

#include "cvnrt.h"

#ifdef _WIN32

#include <windows.h>

typedef struct cvn_async_op cvn_async_op;

struct cvn_async_op {
  OVERLAPPED ov; /* первое поле: из порта приходит указатель на него */
  void (*done)(cvn_async_op *op, int64_t bytes, int32_t code);
  void *handle; /* хэндл для CancelIoEx при остановке (NULL — не отменять) */
  struct cvn_async_op *next;
};

/* Учёт операций в полёте: нужен, чтобы при остановке программы отменить их и
   не освобождать память под работающей операцией. */
void cvn_async_op_begin(cvn_async_op *op);
void cvn_async_op_end(cvn_async_op *op);

/* Порт завершения текущего event loop'а (NULL, если executor не запущен). */
void *cvn_iocp_handle(void);

#endif /* _WIN32 */

#endif /* CVNRT_ASYNC_H */
