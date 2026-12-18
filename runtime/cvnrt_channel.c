/* Ограниченный fiber-aware канал строк (v0.12; парковка с этапа 4).
 *
 * Всё состояние канала — кольцо и списки ждущих — под собственным atomic_flag
 * lock канала. Это принципиально: проверка условия и парковка должны быть
 * под одним замком, иначе пробуждение теряется между «буфер пуст» и «задача
 * легла спать». Парковка и пробуждение ждущих используют task->lock, поэтому
 * g_lock на блокирующих путях канала больше не берётся.
 *
 * Списки ждущих живут на поле wait_next самой задачи: задача ждёт ровно один
 * объект за раз, отдельной модели ожидания не нужно. */
#include "cvnrt.h"
#include "cvnrt_internal.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct cvn_channel {
  atomic_flag lock;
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

static void chan_enter(cvn_channel *c) {
  while (atomic_flag_test_and_set_explicit(&c->lock, memory_order_acquire)) {
  }
}

static void chan_leave(cvn_channel *c) {
  atomic_flag_clear_explicit(&c->lock, memory_order_release);
}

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
  atomic_flag_clear(&c->lock);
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
    chan_enter(c);
    if (c->closed) {
      chan_leave(c);
      return cvn_error_make(CVN_ERR_CLOSED);
    }
    if (c->count < c->capacity) {
      tail = (c->head + c->count) % c->capacity;
      c->slots[tail] = value;
      c->count++;
      if (cvn_trace_enabled()) {
        char tb[64];
        snprintf(tb, sizeof tb, "cap=%lld len=%lld", (long long)c->capacity,
                 (long long)c->count);
        cvn_trace_event("chan-send", tb);
      }
      /* Появилось значение — будим одного получателя только если он есть. */
      if (c->recv_waiters != NULL)
        (void)cvn_rt_wake_one_locked(&c->recv_waiters);
      chan_leave(c);
      return cvn_error_make(CVN_OK);
    }
    /* Буфер полон: паркуемся до освобождения места или закрытия. */
    cvn_rt_park_locked(&c->send_waiters);
    chan_leave(c);
    cvn_rt_switch();
  }
}

cvn_result_string cvn_channel_recv(void *state) {
  cvn_channel *c = (cvn_channel *)state;
  if (c == NULL || c->slots == NULL)
    return chan_str_err(CVN_ERR_INVALID);
  for (;;) {
    chan_enter(c);
    if (c->count > 0) {
      cvn_string v = c->slots[c->head];
      memset(&c->slots[c->head], 0, sizeof(cvn_string));
      c->head = (c->head + 1) % c->capacity;
      c->count--;
      if (cvn_trace_enabled()) {
        char tb[64];
        snprintf(tb, sizeof tb, "cap=%lld len=%lld", (long long)c->capacity,
                 (long long)c->count);
        cvn_trace_event("chan-recv", tb);
      }
      /* Освободилось место — будим одного отправителя только если он есть. */
      if (c->send_waiters != NULL)
        (void)cvn_rt_wake_one_locked(&c->send_waiters);
      chan_leave(c);
      return chan_str_ok(v);
    }
    if (c->closed) {
      chan_leave(c);
      return chan_str_err(CVN_ERR_CLOSED);
    }
    /* Буфер пуст: паркуемся до появления значения или закрытия. */
    cvn_rt_park_locked(&c->recv_waiters);
    chan_leave(c);
    cvn_rt_switch();
  }
}

void cvn_channel_close(void *state) {
  cvn_channel *c = (cvn_channel *)state;
  if (c == NULL || c->slots == NULL)
    return;
  chan_enter(c);
  c->closed = true;
  if (c->recv_waiters != NULL || c->send_waiters != NULL) {
    /* Будим всех: и получатели, и отправители увидят closed на следующей
       итерации своего цикла и получат error.Closed. */
    cvn_rt_wake_all_locked(&c->recv_waiters);
    cvn_rt_wake_all_locked(&c->send_waiters);
  }
  chan_leave(c);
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
