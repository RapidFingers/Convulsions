/* Поток-локальные блоки для Windows без pthread/emutls.
 *
 * На POSIX модули держат _Thread_local-структуры напрямую; на Windows
 * используется Win32 TLS (TlsAlloc/TlsGetValue/TlsSetValue). Это именно
 * thread-local, а не fiber-local (FLS): fiber-рантайм переключает фибры
 * внутри одного потока, и состояние потока должно переживать SwitchToFiber. */
#ifndef CVNRT_THREAD_TLS_H
#define CVNRT_THREAD_TLS_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Идентификаторы слотов: один слот на модуль runtime. */
typedef enum cvnrt_tls_slot_id {
  CVN_TLS_SLOT_PANIC = 0,
  CVN_TLS_SLOT_TIME,
  CVN_TLS_SLOT_REPORT,
  CVN_TLS_SLOT_DYNLIB,
  CVN_TLS_SLOT_HTTP,
  CVN_TLS_SLOT_PROF,
  CVN_TLS_SLOT_TRACK,
  CVN_TLS_SLOT_DEBUG,
  CVN_TLS_SLOT_FIBER,
  CVN_TLS_SLOT_FIBER_WAKE,
  CVN_TLS_SLOT_COUNT
} cvnrt_tls_slot_id;

/* Блок потока для слота id (не менее size байт). При первом обращении в
   потоке создаётся нулевой блок; индекс TLS выделяется лениво. */
void *cvn_thread_tls_get(int id, size_t size);

/* Как cvn_thread_tls_get, но не создаёт блок: NULL, если поток ещё не
   обращался к слоту. Нужен для чтения из обработчиков аварий (без calloc). */
void *cvn_thread_tls_peek(int id);

/* Освобождает все блоки текущего потока. Вызывается в конце потоков,
   созданных рантаймом: у Win32 TLS нет деструкторов. */
void cvn_thread_tls_cleanup(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_THREAD_TLS_H */
