/* Внутренние helper-ы рантайма; не публичный ABI. */
#ifndef CVNRT_INTERNAL_H
#define CVNRT_INTERNAL_H

#include "cvnrt.h"
#include <stdint.h>
#include <string.h>

static inline cvn_error cvn_make_error_payload(int32_t code,
                                               uintptr_t payload) {
  cvn_error e;
  e.code = code;
  e._pad = 0;
  e.payload = payload;
  e.ctx = NULL;
  return e;
}

static inline cvn_result_string cvn_error_result(cvn_error e) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

static inline cvn_error make_error(int32_t code, uintptr_t payload) {
  return cvn_make_error_payload(code, payload);
}

static inline cvn_result_string error_result(cvn_error e) {
  return cvn_error_result(e);
}

/* --- Контракт fiber-рантайма для асинхронного ввода-вывода ------------
 * Реализация — cvnrt_fiber.c. Прототипы не тянут единицу в сборку:
 * driver выбирает runtime-файлы по определениям, а не по объявлениям. */

cvn_task *cvn_task_current(void);          /* задача текущей фибры, NULL вне. */
int32_t   cvn_io_wait(int64_t *bytes_out); /* парковка до завершения операции. */
void      cvn_io_complete(cvn_task *t, int64_t bytes, int32_t code);
void      cvn_io_set_shutdown_hook(void (*fn)(void));

/* --- События (одноразовые): парковка нескольких фибер до «наступило» ---- */

typedef struct cvn_event cvn_event;

cvn_event *cvn_event_new(void);
void       cvn_event_free(cvn_event *e);
void       cvn_event_set(cvn_event *e);
bool       cvn_event_is_set(cvn_event *e);
/* Парковка текущей фиберы; вне фиберы возвращается сразу. */
void       cvn_event_wait(cvn_event *e);

/* --- Парковка для каналов и синхронизации -----------------------------
 * Проверка условия и парковка обязаны быть под одним замком, иначе
 * пробуждение теряется. Владелец объекта держит cvn_rt_lock на время проверки,
 * паркуется через cvn_rt_park_locked и отпускает замок перед cvn_rt_switch. */

void cvn_rt_lock(void);
void cvn_rt_unlock(void);
void cvn_rt_switch(void);  /* переключение к планировщику; замок уже отпущен */
bool cvn_rt_in_task(void);

/* Текущая задача встаёт в ожидание и попадает в *list. Под cvn_rt_lock. */
void cvn_rt_park_locked(cvn_task **list);
/* Снять с учёта и разбудить одного ждущего (идёт по списку мимо тех, кого уже
   разбудил таймаут). Возвращает 1, если разбудил. Под cvn_rt_lock. */
int  cvn_rt_wake_one_locked(cvn_task **list);
void cvn_rt_wake_all_locked(cvn_task **list);

/* Ожидание события с дедлайном: ms < 0 — без ограничения.
   Возвращает true, если событие наступило, false по таймауту. */
bool cvn_event_wait_timeout(cvn_event *e, int64_t ms);

/* --- Пробуждение и обход event loop'а из внешних потоков ---------------
 * cvn_loop_wake_async безопасен в обработчике сигнала (POSIX: write в
 * wake-pipe; Windows: PostQueuedCompletionStatus).
 * Poll-hook вызывается в потоке loop'а на каждой итерации. */

void cvn_loop_wake_async(void);
void cvn_loop_set_poll_hook(void (*fn)(void));

#endif
