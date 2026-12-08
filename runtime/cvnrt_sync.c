/* WaitGroup и Cancel: событие вместо опроса (этап 4).
 *
 * Раньше ожидание было активным: поток проверял атомарный счётчик с паузой
 * 1 мс, каждый раз проходя круг через event loop. Теперь счётчик, дошедший до
 * нуля, взводит одноразовое событие, а ожидающие на нём паркуются.
 *
 * WaitGroup одноразовый: после обнуления повторный add не поддерживается —
 * событие к тому моменту уже взведено. В репозитории так и используется
 * (один счётчик на все соединения за всё время жизни сервера).
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_sync.h"
#include "cvnrt_internal.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

struct cvn_waitgroup {
  atomic_int count;
  cvn_event *zero; /* взводится, когда счётчик дошёл до нуля */
};

struct cvn_cancel {
  atomic_int requested;
};

cvn_waitgroup *cvn_waitgroup_new(void) {
  cvn_waitgroup *wg = (cvn_waitgroup *)calloc(1, sizeof *wg);
  if (wg == NULL)
    return NULL;
  atomic_init(&wg->count, 0);
  wg->zero = cvn_event_new();
  if (wg->zero == NULL) {
    free(wg);
    return NULL;
  }
  return wg;
}

void cvn_waitgroup_free(cvn_waitgroup *wg) {
  if (wg == NULL)
    return;
  cvn_event_free(wg->zero);
  free(wg);
}

void cvn_waitgroup_add(cvn_waitgroup *wg, int32_t n) {
  if (wg == NULL || n <= 0)
    return;
  (void)atomic_fetch_add(&wg->count, n);
}

void cvn_waitgroup_done(cvn_waitgroup *wg) {
  if (wg == NULL)
    return;
  /* Ноль достигнут именно этим вызовом — взводим событие один раз. */
  if (atomic_fetch_sub(&wg->count, 1) == 1)
    cvn_event_set(wg->zero);
}

int32_t cvn_waitgroup_count(cvn_waitgroup *wg) {
  if (wg == NULL)
    return 0;
  return atomic_load(&wg->count);
}

bool cvn_waitgroup_wait(cvn_waitgroup *wg, int64_t ms) {
  if (wg == NULL)
    return true;
  if (atomic_load(&wg->count) <= 0)
    return true;
  if (ms == 0) {
    /* «Подождать 0 мс» — это проверка без парковки. */
    return atomic_load(&wg->count) <= 0;
  }
  if (ms < 0) {
    /* Бесконечное ожидание: парковка, без опроса. */
    cvn_event_wait(wg->zero);
    return atomic_load(&wg->count) <= 0;
  }
  /* Ожидание с дедлайном: парковка на событии плюс таймер. */
  if (!cvn_event_wait_timeout(wg->zero, ms))
    return atomic_load(&wg->count) <= 0;
  return true;
}

cvn_cancel *cvn_cancel_new(void) {
  cvn_cancel *c = (cvn_cancel *)calloc(1, sizeof *c);
  if (c == NULL)
    return NULL;
  atomic_init(&c->requested, 0);
  return c;
}

void cvn_cancel_free(cvn_cancel *c) { free(c); }

void cvn_cancel_request(cvn_cancel *c) {
  if (c != NULL)
    atomic_store(&c->requested, 1);
}

bool cvn_cancel_requested(cvn_cancel *c) {
  return c != NULL && atomic_load(&c->requested) != 0;
}
