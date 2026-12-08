/* Ограниченный fiber-aware канал строк (v0.12; парковка с этапа 4).
 *
 * Всё состояние канала — кольцо и списки ждущих — под замком рантайма
 * (cvn_rt_lock). Это принципиально: проверка условия и парковка должны быть
 * под одним замком, иначе пробуждение теряется между «буфер пуст» и «задача
 * легла спать». Своего замка у канала больше нет — прежний давал ровно эту
 * щель, и ожидание приходилось делать активным циклом с уступкой.
 *
 * Списки ждущих живут на поле wait_next самой задачи: задача ждёт ровно один
 * объект за раз, отдельной модели ожидания не нужно. */
#include "cvnrt.h"
#include "cvnrt_internal.h"

#include <stdlib.h>
#include <string.h>

typedef struct cvn_channel {
  cvn_allocator alloc;
  cvn_string *slots;
  int64_t slot_bytes;
  int64_t capacity;
  int64_t head;
  int64_t count;
  bool closed;
  cvn_task *recv_waiters; /* ждут, когда появится значение */
  cvn_task *send_waiters; /* ждут, когда освободится место */
} cvn_channel;

static cvn_result_ptr chan_ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr chan_ptr_err(int32_t code) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}

static cvn_result_string chan_str_ok(cvn_string s) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = s;
  return r;
}

static cvn_result_string chan_str_err(int32_t code) {
  cvn_result_string r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = cvn_error_make(code);
  return r;
}

cvn_result_ptr cvn_channel_new(cvn_allocator a, int64_t capacity) {
  cvn_channel *c;
  cvn_result_ptr cr;
  cvn_result_ptr sr;
  int64_t slot_bytes;
  if (capacity <= 0 || capacity > 1000000)
    return chan_ptr_err(CVN_ERR_INVALID);
  if (capacity > INT64_MAX / (int64_t)sizeof(cvn_string))
    return chan_ptr_err(CVN_ERR_INVALID);
  cr = cvn_alloc_aligned(a, (int64_t)sizeof(cvn_channel),
                         (int64_t)_Alignof(cvn_channel));
  if (cr.tag != 0u)
    return chan_ptr_err(cr.u.err.code);
  c = (cvn_channel *)cr.u.ok;
  memset(c, 0, sizeof *c);
  slot_bytes = capacity * (int64_t)sizeof(cvn_string);
  sr = cvn_alloc_aligned(a, slot_bytes, (int64_t)_Alignof(cvn_string));
  if (sr.tag != 0u) {
    cvn_free_bytes(a, c, (int64_t)sizeof *c);
    return chan_ptr_err(sr.u.err.code);
  }
  c->alloc = a;
  c->slots = (cvn_string *)sr.u.ok;
  memset(c->slots, 0, (size_t)slot_bytes);
  c->slot_bytes = slot_bytes;
  c->capacity = capacity;
  c->head = 0;
  c->count = 0;
  c->closed = false;
  c->recv_waiters = NULL;
  c->send_waiters = NULL;
  return chan_ptr_ok(c);
}

cvn_error cvn_channel_send(void *state, cvn_string value) {
  cvn_channel *c = (cvn_channel *)state;
  if (c == NULL || c->slots == NULL)
    return cvn_error_make(CVN_ERR_INVALID);
  for (;;) {
    int64_t tail;
    cvn_rt_lock();
    if (c->closed) {
      cvn_rt_unlock();
      return cvn_error_make(CVN_ERR_CLOSED);
    }
    if (c->count < c->capacity) {
      tail = (c->head + c->count) % c->capacity;
      c->slots[tail] = value;
      c->count++;
      /* Появилось значение — будим одного получателя. */
      (void)cvn_rt_wake_one_locked(&c->recv_waiters);
      cvn_rt_unlock();
      return cvn_error_make(CVN_OK);
    }
    /* Буфер полон: паркуемся до освобождения места или закрытия. */
    cvn_rt_park_locked(&c->send_waiters);
    cvn_rt_unlock();
    cvn_rt_switch();
  }
}

cvn_result_string cvn_channel_recv(void *state) {
  cvn_channel *c = (cvn_channel *)state;
  if (c == NULL || c->slots == NULL)
    return chan_str_err(CVN_ERR_INVALID);
  for (;;) {
    cvn_rt_lock();
    if (c->count > 0) {
      cvn_string v = c->slots[c->head];
      memset(&c->slots[c->head], 0, sizeof(cvn_string));
      c->head = (c->head + 1) % c->capacity;
      c->count--;
      /* Освободилось место — будим одного отправителя. */
      (void)cvn_rt_wake_one_locked(&c->send_waiters);
      cvn_rt_unlock();
      return chan_str_ok(v);
    }
    if (c->closed) {
      cvn_rt_unlock();
      return chan_str_err(CVN_ERR_CLOSED);
    }
    /* Буфер пуст: паркуемся до появления значения или закрытия. */
    cvn_rt_park_locked(&c->recv_waiters);
    cvn_rt_unlock();
    cvn_rt_switch();
  }
}

void cvn_channel_close(void *state) {
  cvn_channel *c = (cvn_channel *)state;
  if (c == NULL || c->slots == NULL)
    return;
  cvn_rt_lock();
  c->closed = true;
  /* Будим всех: и получатели, и отправители увидят closed на следующей
     итерации своего цикла и получат error.Closed. */
  cvn_rt_wake_all_locked(&c->recv_waiters);
  cvn_rt_wake_all_locked(&c->send_waiters);
  cvn_rt_unlock();
}

void cvn_channel_free(void *state) {
  cvn_channel *c = (cvn_channel *)state;
  int64_t i;
  if (c == NULL)
    return;
  /* Уничтожать канал, на котором кто-то ждёт, нельзя: объект исчез бы из-под
     припаркованной задачи. Это контракт владельца канала (как и для любого
     объекта синхронизации), проверять его в рантайме нечем. */
  if (c->slots != NULL) {
    for (i = 0; i < c->count; i++) {
      int64_t idx = (c->head + i) % c->capacity;
      cvn_str_destroy(&c->slots[idx]);
    }
    cvn_free_bytes(c->alloc, c->slots, c->slot_bytes);
  }
  cvn_free_bytes(c->alloc, c, (int64_t)sizeof *c);
}
