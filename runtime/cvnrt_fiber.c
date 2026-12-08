/* Fiber executor: M:N-пул воркеров, парковка/пробуждение, event loop. */
#ifdef _WIN32
#define _WIN32_WINNT 0x0601
#else
/* -std=c11 включает strict-ANSI режим glibc: без этого не видны MAP_ANONYMOUS,
   pthread_condattr_setclock и eventfd. */
#define _DEFAULT_SOURCE 1
#endif

#include "cvnrt.h"
#include "cvnrt_internal.h"
#include "cvnrt_panic.h"
#include "cvnrt_stats.h"

#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include "cvnrt_async.h"
#include "cvnrt_afd.h"
#else
#include <pthread.h>
#include <ucontext.h>
#include <unistd.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <time.h>
#include <fcntl.h>
#include <errno.h>
#if defined(__linux__)
#include <sys/eventfd.h>
#endif
#endif

#define CVN_MAX_WORKERS 64
/* Страховочный таймаут простоя воркера. Не опрос: в норме воркер спит до
   пробуждения от постановки задачи. */
#define CVN_IDLE_WAIT_MS 5000
#define CVN_DEFAULT_STACK_KB 256

typedef enum {
  CVN_TASK_READY = 0,
  CVN_TASK_RUNNING,
  CVN_TASK_WAITING,
  CVN_TASK_DONE
} cvn_task_state;

typedef struct cvn_worker cvn_worker;
typedef struct cvn_fiber cvn_fiber;

struct cvn_task {
  cvn_task_fn fn;
  void *env;
  int64_t env_size;
  void *result;
  int64_t result_size;
  /* Состояние задачи. Читается без лока в run_task и worker_loop, поэтому
     тип атомарный; записи, публикующие данные (result, DONE/READY), идут с
     release, разлоченные чтения — с acquire. Остальное — relaxed под g_lock. */
  _Atomic int state;
  int home;
  int no_lock;
  int32_t result_kind;
  int32_t panic_code;
  int worker_id; /* диагностика для отладчика; логика его не читает */
  int queued;
  /* Протокол парковки (см. wake_parked_locked):
     parked  — задача уже переключилась к планировщику и не исполняется;
     pending — её разбудили до переключения, планировщик поставит в очередь. */
  int parked;
  int pending;
  /* 1 — задача исполняется прямым вызовом на стеке воркера, без фибры.
     Допустимо только для калибра, про который доказано, что он не паркуется. */
  int stackless;
  int io_ready;
  void *panic_top; /* cvn_panic_frame текущей фибры */
  int64_t io_bytes;
  int32_t io_code;
  uint32_t io_events;
  cvn_task *next;
  cvn_task *prev; /* двусвязный локальный дек: вор берёт с хвоста */
  cvn_task *waiters;
  cvn_task *wait_next;
  cvn_task *all_next;
  cvn_task *all_prev; /* двусвязный список: освобождение требует O(1) отцепки */
  cvn_fiber *fiber;
  /* Windows: узел AFD-опроса встроен в задачу. Ожидание fd у задачи всегда
     одно, поэтому узел переиспользуется без аллокаций. */
#ifdef _WIN32
  cvn_afd_poll afd;
#endif
  /* Ссылки: исполнитель + хендл (если задача не отсоединена). Запись живёт до
     последней ссылки — иначе исполнитель и ожидающий гонялись бы за free. */
  _Atomic int refs;
  int detached;
  int32_t inline_bytes; /* env+result встроены в запись (тогда > 0) */
  unsigned char inline_data[];
};

struct cvn_fiber {
#ifdef _WIN32
  LPVOID handle;
#else
  ucontext_t ctx;
  void *map_base; /* начало mmap, включая guard-страницу снизу */
  size_t map_len; /* размер mmap: stack + страница */
#endif
  /* Цикл фибры: пока задача жива, фибра занята ею; после завершения задачи
     фибра возвращается в пул воркера и ждёт следующего назначения. */
  cvn_task *assigned;
  cvn_fiber *next; /* список свободных фибр воркера */
  /* Признак «задача завершилась» живёт в фибре, а не в записи задачи: к
     моменту, когда кадры задачи разматываются, ожидающий мог уже освободить
     запись, и читать t->state здесь нельзя. */
  int completed;
};

struct cvn_worker {
  int id;
  cvn_fiber *sched;
  cvn_fiber *free_fibers; /* пул фибр: создание фибры ушло из горячего пути */
  int free_count;
  cvn_task *local_head;
  cvn_task *local_tail;
  cvn_task *runnext;  /* слот «следующая своя задача»: пинг-понг без хопа */
  int sleeping;       /* воркер паркуется в condvar */
#ifdef _WIN32
  LPVOID sched_handle;
  CONDITION_VARIABLE cv;
  HANDLE thread;
#else
  pthread_cond_t cv;
  pthread_t thread;
  ucontext_t sched_ctx;
#endif
};

/* ----------------------------------------------------------- общий lock --- */

#ifdef _WIN32
static CRITICAL_SECTION g_lock;
static int g_lock_ready = 0;

static void lock_init(void) {
  if (g_lock_ready)
    return;
  g_lock_ready = 1;
  InitializeCriticalSection(&g_lock);
}
static void lock_enter(void) { EnterCriticalSection(&g_lock); }
static void lock_leave(void) { LeaveCriticalSection(&g_lock); }
static void cond_init(cvn_worker *w) {
  InitializeConditionVariable(&w->cv);
}
static void cond_wait(cvn_worker *w, int ms) {
  SleepConditionVariableCS(&w->cv, &g_lock, (DWORD)ms);
}
static void cond_wake(cvn_worker *w) { WakeConditionVariable(&w->cv); }
static void cond_wake_all(cvn_worker *w) { WakeAllConditionVariable(&w->cv); }
#else
static pthread_mutex_t g_lock;
/* Тайм-ауты condvar обязаны считаться по CLOCK_MONOTONIC, иначе скачок
   системных часов (NTP, ручной перевод) смещает простой воркеров.
   Флаг выставляется один раз в lock_init, до старта потоков. */
static int g_cond_monotonic = 0;
static int g_lock_ready = 0;

static void lock_init(void) {
  if (g_lock_ready)
    return;
  g_lock_ready = 1;
  pthread_mutex_init(&g_lock, NULL);
#if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
  {
    pthread_condattr_t attr;
    if (pthread_condattr_init(&attr) == 0) {
      g_cond_monotonic =
          pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0;
      (void)pthread_condattr_destroy(&attr);
    }
  }
#endif
}
static void lock_enter(void) { pthread_mutex_lock(&g_lock); }
static void lock_leave(void) { pthread_mutex_unlock(&g_lock); }
static void cond_init(cvn_worker *w) {
#if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
  if (g_cond_monotonic) {
    pthread_condattr_t attr;
    if (pthread_condattr_init(&attr) == 0) {
      (void)pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
      (void)pthread_cond_init(&w->cv, &attr);
      (void)pthread_condattr_destroy(&attr);
      return;
    }
  }
#endif
  pthread_cond_init(&w->cv, NULL);
}
static void cond_wait(cvn_worker *w, int ms) {
  struct timespec ts;
  clockid_t clk = CLOCK_REALTIME;
#if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
  if (g_cond_monotonic)
    clk = CLOCK_MONOTONIC;
#endif
  clock_gettime(clk, &ts);
  ts.tv_sec += ms / 1000;
  ts.tv_nsec += (long)(ms % 1000) * 1000000L;
  if (ts.tv_nsec >= 1000000000L) {
    ts.tv_sec++;
    ts.tv_nsec -= 1000000000L;
  }
  pthread_cond_timedwait(&w->cv, &g_lock, &ts);
}
static void cond_wake(cvn_worker *w) { pthread_cond_signal(&w->cv); }
static void cond_wake_all(cvn_worker *w) { pthread_cond_broadcast(&w->cv); }
#endif

static _Thread_local cvn_worker *tls_worker = NULL;
static _Thread_local cvn_task *tls_task = NULL;
/* Текущая фибра потока. Нужна отдельно от tls_task: в цикле фибры между
   задачами текущей задачи нет, а переключаться к планировщику надо. */
static _Thread_local cvn_fiber *tls_fiber = NULL;
/* Куда отметить завершение текущей задачи (поле фибры либо локальная
   переменная run_task для задачи без стека). */
static _Thread_local int *tls_completed = NULL;

static cvn_worker *g_workers = NULL;
static int g_worker_count = 0;
static int g_stop = 0;
static int g_serial_lane = 0;
static int g_stack_kb = CVN_DEFAULT_STACK_KB;
/* Сколько воркеров спит в condvar: нужно, чтобы будить только их. */
static int g_sleeping = 0;
static int g_wake_cursor = 0;
static cvn_task *g_ready_head = NULL;
static cvn_task *g_ready_tail = NULL;
static cvn_task *g_all_tasks = NULL;
/* Живые записи задач: растёт в task_alloc, убывает в task_destroy. */
static _Atomic int g_live_tasks = 0;
static cvn_task *g_root = NULL;

static void fatal(const char *msg) {
  fprintf(stderr, "fiber error: %s\n", msg);
  fflush(stderr);
  exit(3);
}

/* --- состояние задачи: доступ только через эти помощники --------------------
 * Под g_lock достаточно relaxed; снаружи лока — acquire/release, чтобы
 * публикация результата была упорядочена относительно store(DONE). */

static int task_state(cvn_task *t) {
  return (int)atomic_load_explicit(&t->state, memory_order_relaxed);
}

static int task_state_acquire(cvn_task *t) {
  return (int)atomic_load_explicit(&t->state, memory_order_acquire);
}

static void task_state_set(cvn_task *t, int s) {
  atomic_store_explicit(&t->state, s, memory_order_relaxed);
}

static void task_state_publish(cvn_task *t, int s) {
  atomic_store_explicit(&t->state, s, memory_order_release);
}

/* Ссылки на запись задачи: используются таймерами (они переживают парковку). */
static void task_ref(cvn_task *t);
static void task_release_ref(cvn_task *t);

static void wake_one_locked(void);

static void enqueue_local_locked(cvn_worker *w, cvn_task *t) {
  if (t->queued)
    fatal("double enqueue"); /* та же задача уже в очереди */
  t->next = NULL;
  t->prev = w->local_tail;
  t->queued = 1;
  if (w->local_tail != NULL)
    w->local_tail->next = t;
  else
    w->local_head = t;
  w->local_tail = t;
  if (w->sleeping) {
    cond_wake(w);
  } else if (g_sleeping > 0 && t->prev != NULL) {
    /* Владелец занят, и в его деке уже не одна задача: разбудим одного
       спящего, чтобы он снял работу кражи. Порог в две задачи отсекает
       пробуждения ради задачи, которую владелец всё равно возьмёт сразу. */
    wake_one_locked();
  }
}

/* Будит одного спящего воркера. Курсор по кругу не даёт одному воркеру
   принимать всю работу. Если спящих нет, будить некого: занятый воркер сам
   найдёт задачу, когда вернётся в цикл. */
static void wake_one_locked(void) {
  int i;
  if (g_sleeping <= 0)
    return;
  for (i = 0; i < g_worker_count; i++) {
    int id = (g_wake_cursor + i) % g_worker_count;
    /* Воркер 0 в serial-режиме не берёт глобальную parallel-очередь и не
       крадёт её, поэтому будить его «за компанию» нельзя: задача из общей
       очереди осталась бы лежать. Остальные воркеры в это время или работают
       (и сами заберут работу), или спят — и тогда их и разбудим. */
    if (g_serial_lane && g_worker_count > 1 && id == 0)
      continue;
    if (g_workers[id].sleeping) {
      g_wake_cursor = (id + 1) % g_worker_count;
      cond_wake(&g_workers[id]);
      return;
    }
  }
}

static void enqueue_global_locked(cvn_task *t) {
  if (t->queued)
    fatal("double enqueue");
  t->next = NULL;
  t->queued = 1;
  if (g_ready_tail != NULL)
    g_ready_tail->next = t;
  else
    g_ready_head = t;
  g_ready_tail = t;
  wake_one_locked();
}

/* Единственная точка постановки задачи в очередь. Инвариант — задача готова к
   исполнению: ставить в очередь исполняющуюся задачу нельзя, иначе (при краже
   работы на этапе 5) она будет исполнена дважды. Именно эту гонку в этапе 0
   приходилось глушить заплаткой в хвосте run_task. */
static void enqueue_ready_locked(cvn_task *t) {
  cvn_worker *cw = tls_worker;
  int target;
  if (task_state(t) != CVN_TASK_READY)
    fatal("enqueue non-ready task");
  target = (t->home >= 0 && t->home < g_worker_count) ? t->home : -1;
  /* Свой слот «следующая задача» — только для задачи без фибры: начатая
     задача привязана к потоку владельца фибры, а слот принадлежит текущему
     воркеру. Пинг-понг spawn+await перестаёт быть межворкерным хопом.
     Слот забирает цикл воркера сразу после того, как родитель припарковался,
     поэтому межпоточного пробуждения нет. */
  if (cw != NULL && t->fiber == NULL) {
    int keep = 0;
    if (target == cw->id) {
      /* Своя задача (или уже привязанная к этому воркеру) — всегда себе. */
      keep = 1;
    } else if (target < 0) {
      /* Параллельный ребёнок: у непустого воркера копим его у себя, работу
         снимут кражи. У serial lane — только если у него пусто и слот, и дек:
         иначе второй и следующий дети вставали бы в дек лейна и исполнялись
         последовательно, лишая `spawn × N` параллельности. Исключение для
         лейна осознанное: первый ребёнок исполняется на воркере 0, и именно
         это делает spawn+await из main дешёвым (см. FIBER-PLAN §5). */
      keep = (cw->id != 0) ||
             (cw->runnext == NULL && cw->local_head == NULL);
    }
    if (keep) {
      if (t->queued)
        fatal("double enqueue");
      if (cw->runnext == NULL) {
        t->queued = 1;
        cw->runnext = t;
        return;
      }
      enqueue_local_locked(cw, t);
      return;
    }
  }
  if (target >= 0)
    enqueue_local_locked(&g_workers[target], t);
  else
    enqueue_global_locked(t);
}

/* Сколько записей с хвоста чужого дека просматриваем в поисках кражи:
   в очереди могут лежать привязанные задачи, их брать нельзя. */
#define CVN_STEAL_PROBE 8

static cvn_task *pop_runnext_locked(cvn_worker *w) {
  cvn_task *t = w->runnext;
  if (t == NULL)
    return NULL;
  w->runnext = NULL;
  t->queued = 0;
  return t;
}

static cvn_task *pop_local_locked(cvn_worker *w) {
  cvn_task *t = w->local_head;
  if (t == NULL)
    return NULL;
  w->local_head = t->next;
  if (w->local_head != NULL)
    w->local_head->prev = NULL;
  else
    w->local_tail = NULL;
  t->next = NULL;
  t->prev = NULL;
  t->queued = 0;
  return t;
}

static cvn_task *pop_global_locked(void) {
  cvn_task *t = g_ready_head;
  if (t == NULL)
    return NULL;
  g_ready_head = t->next;
  if (g_ready_head == NULL)
    g_ready_tail = NULL;
  t->next = NULL;
  t->queued = 0;
  return t;
}

/* Красть можно только задачу, которая ещё не начиналась: у начатой есть фибра,
   а фибру Windows нельзя переключить с чужого потока. Impure-задачи не крадутся
   никогда — они носитель инварианта serial lane. */
static int task_stealable_locked(cvn_task *t) {
  return t->no_lock && t->fiber == NULL;
}

static cvn_task *steal_locked(cvn_worker *w) {
  int k;
  for (k = 1; k < g_worker_count; k++) {
    cvn_worker *v = &g_workers[(w->id + k) % g_worker_count];
    cvn_task *t = v->local_tail;
    int probe = 0;
    while (t != NULL && probe < CVN_STEAL_PROBE) {
      if (task_stealable_locked(t)) {
        if (t->prev != NULL)
          t->prev->next = t->next;
        else
          v->local_head = t->next;
        if (t->next != NULL)
          t->next->prev = t->prev;
        else
          v->local_tail = t->prev;
        t->next = NULL;
        t->prev = NULL;
        t->queued = 0;
        cvn_stats_inc(CVN_ST_STEALS);
        return t;
      }
      t = t->prev;
      probe++;
    }
  }
  return NULL;
}

static cvn_task *pop_locked(cvn_worker *w) {
  cvn_task *t;
  t = pop_runnext_locked(w);
  if (t != NULL)
    return t;
  t = pop_local_locked(w);
  if (t != NULL)
    return t;
  /* Воркер 0 — выделенная serial-lane: не берёт глобальную parallel-очередь
     и не крадёт, пока есть другие воркеры. При одном воркере он вынужден
     брать всё. Свой слот runnext он при этом забирает (см. enqueue_ready),
     поэтому первая параллельная задача может исполниться и на лейне. */
  if (g_serial_lane && w->id == 0 && g_worker_count > 1)
    return NULL;
  t = pop_global_locked();
  if (t != NULL)
    return t;
  return steal_locked(w);
}

/* ---------------------------------------------------------- event loop --- */

/* Команды loop'а: узел берётся из пула, а не аллоцируется на каждую парковку.
   Встраивать узел в задачу нельзя: у неё бывает две команды в полёте (старый
   таймер `cvn_event_wait_timeout`, который ещё не разобран loop'ом, и новая
   парковка), а к моменту разбора запись задачи может быть уже освобождена. */
enum {
  CVN_LOOP_TIMER = 1,
  CVN_LOOP_FD = 2,
  CVN_LOOP_STOP = 3,
  CVN_LOOP_FD_CLOSE = 4
};

typedef struct cvn_loop_cmd {
  int kind;
  int fd;
  uint32_t events;
  int64_t deadline;
  cvn_task *task;
  struct cvn_loop_cmd *next;
} cvn_loop_cmd;

typedef struct {
  int64_t deadline;
  cvn_task *task;
} cvn_timer;

#ifdef _WIN32
#define CVN_IOCP_WAKE ((ULONG_PTR)1)
#define CVN_IOCP_STOP ((ULONG_PTR)2)
static CRITICAL_SECTION g_loop_lock;
static HANDLE g_iocp = NULL;
static HANDLE g_loop_thread = NULL;
static cvn_async_op *g_async_ops = NULL;
#else
static pthread_mutex_t g_loop_lock;
static pthread_t g_loop_thread;
static int g_epoll_fd = -1;
static int g_wake_fd = -1;    /* eventfd (Linux) либо read-end pipe */
static int g_wake_write = -1; /* write-end pipe; для eventfd совпадает с g_wake_fd */
static int g_wake_is_eventfd = 0;

/* Реестр ожидания fd. Владелец — только поток loop'а: воркер присылает
   команду, loop взводит/снимает регистрацию. Запись живёт от первого взведения
   до закрытия fd (или shutdown): это позволяет использовать EPOLL_CTL_MOD
   вместо пары ADD/DEL на каждую парковку. */
typedef struct cvn_fdentry {
  int fd;
  uint32_t events; /* заявленные события последнего ожидания */
  cvn_task *task;  /* ожидающая задача либо NULL */
  int registered;  /* fd уже известен epoll'у (нужен MOD, а не ADD) */
  struct cvn_fdentry *next;
} cvn_fdentry;

static cvn_fdentry **g_fd_map = NULL;
static int g_fd_map_cap = 0;
static int g_fd_map_count = 0;
static cvn_fdentry *g_fd_freelist = NULL; /* переиспользование записей */
#endif

static cvn_loop_cmd *g_cmd_head = NULL;
static cvn_loop_cmd *g_cmd_tail = NULL;
static cvn_loop_cmd *g_cmd_freelist = NULL; /* под g_loop_lock */
static cvn_timer *g_timers = NULL;
static int g_timer_count = 0;
static int g_timer_cap = 0;
static _Atomic int g_loop_stop = 0;
static int g_loop_running = 0;

/* Батч пробуждений: все готовые fd и истёкшие таймеры одного оборота
   собираются сюда и будятся под одним захватом g_lock. */
#define CVN_WAKE_BATCH 64

typedef struct {
  cvn_task *task;
  uint32_t events;
  int release; /* таймер держал ссылку на запись задачи */
} cvn_wake_item;

static cvn_wake_item g_wake_batch[CVN_WAKE_BATCH];
static int g_wake_count = 0;

static int64_t now_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#endif
}

static void loop_lock_enter(void) {
#ifdef _WIN32
  EnterCriticalSection(&g_loop_lock);
#else
  pthread_mutex_lock(&g_loop_lock);
#endif
}

static void loop_lock_leave(void) {
#ifdef _WIN32
  LeaveCriticalSection(&g_loop_lock);
#else
  pthread_mutex_unlock(&g_loop_lock);
#endif
}

/* Безусловное пробуждение потока loop'а. Async-signal-safe на POSIX (одна
   запись в eventfd/pipe), поэтому годится для обработчика сигнала. */
static void loop_wake(void) {
#ifdef _WIN32
  if (g_iocp != NULL) {
    cvn_stats_inc(CVN_ST_WAKE_WRITES);
    (void)PostQueuedCompletionStatus(g_iocp, 0, CVN_IOCP_WAKE, NULL);
  }
#else
  if (g_wake_is_eventfd) {
    uint64_t one = 1;
    ssize_t n;
    if (g_wake_fd < 0)
      return;
    cvn_stats_inc(CVN_ST_WAKE_WRITES);
    n = write(g_wake_fd, &one, sizeof one);
    (void)n;
  } else {
    char b = 1;
    ssize_t n;
    if (g_wake_write < 0)
      return;
    cvn_stats_inc(CVN_ST_WAKE_WRITES);
    n = write(g_wake_write, &b, 1);
    (void)n;
  }
#endif
}

/* Внешнее пробуждение loop'а (сигналы, сторонние потоки): всегда пишет, без
   коалесинга — в обработчике сигнала нельзя брать замок очереди. */
void cvn_loop_wake_async(void) { loop_wake(); }

/* Узел команды: сначала freelist, malloc — только когда пул пуст. */
static cvn_loop_cmd *cmd_alloc_locked(void) {
  cvn_loop_cmd *c = g_cmd_freelist;
  if (c != NULL) {
    g_cmd_freelist = c->next;
    memset(c, 0, sizeof *c);
    return c;
  }
  c = (cvn_loop_cmd *)calloc(1, sizeof *c);
  return c;
}

static void cmd_free_list_locked(cvn_loop_cmd *list) {
  while (list != NULL) {
    cvn_loop_cmd *next = list->next;
    list->next = g_cmd_freelist;
    g_cmd_freelist = list;
    list = next;
  }
}

/* Постановка команды из воркера/фибры. Коалесинг: в wake-fd пишем только если
   очередь была пуста. Если она уже непуста, loop её разберёт; если он успел
   опустошить её и уснуть, следующая постановка увидит пустую очередь и
   разбудит его. Правило держится на том, что drain и sleep разделены вызовом
   epoll_wait/IOCP-ожидания. */
static void loop_post(int kind, cvn_task *task, int fd, uint32_t events,
                      int64_t deadline) {
  cvn_loop_cmd *cmd;
  int wake_loop;
  loop_lock_enter();
  cmd = cmd_alloc_locked();
  if (cmd == NULL) {
    loop_lock_leave();
    fatal("loop command allocation failed");
  }
  cmd->kind = kind;
  cmd->task = task;
  cmd->fd = fd;
  cmd->events = events;
  cmd->deadline = deadline;
  cmd->next = NULL;
  wake_loop = (g_cmd_head == NULL);
  if (g_cmd_tail != NULL)
    g_cmd_tail->next = cmd;
  else
    g_cmd_head = cmd;
  g_cmd_tail = cmd;
  cvn_stats_inc(CVN_ST_LOOP_CMDS);
  loop_lock_leave();
  if (wake_loop)
    loop_wake();
}

static cvn_loop_cmd *loop_take_cmds(void) {
  cvn_loop_cmd *head;
  loop_lock_enter();
  head = g_cmd_head;
  g_cmd_head = NULL;
  g_cmd_tail = NULL;
  loop_lock_leave();
  return head;
}

static void loop_return_cmds(cvn_loop_cmd *list) {
  if (list == NULL)
    return;
  loop_lock_enter();
  cmd_free_list_locked(list);
  loop_lock_leave();
}

static void (*g_loop_poll_hook)(void) = NULL;

void cvn_loop_set_poll_hook(void (*fn)(void)) { g_loop_poll_hook = fn; }

static void timer_push(int64_t deadline, cvn_task *t) {
  int i;
  if (g_timer_count == g_timer_cap) {
    g_timer_cap = g_timer_cap == 0 ? 16 : g_timer_cap * 2;
    g_timers = (cvn_timer *)realloc(g_timers,
                                    (size_t)g_timer_cap * sizeof *g_timers);
    if (g_timers == NULL)
      fatal("timer heap allocation failed");
  }
  i = g_timer_count++;
  while (i > 0) {
    int p = (i - 1) / 2;
    if (g_timers[p].deadline <= deadline)
      break;
    g_timers[i] = g_timers[p];
    i = p;
  }
  g_timers[i].deadline = deadline;
  g_timers[i].task = t;
}

static cvn_timer timer_pop(void) {
  cvn_timer top = g_timers[0];
  int n = --g_timer_count;
  if (n > 0) {
    cvn_timer last = g_timers[n];
    int i = 0;
    for (;;) {
      int l = i * 2 + 1;
      int r = l + 1;
      int m;
      if (l >= n)
        break;
      m = l;
      if (r < n && g_timers[r].deadline < g_timers[l].deadline)
        m = r;
      if (g_timers[m].deadline >= last.deadline)
        break;
      g_timers[i] = g_timers[m];
      i = m;
    }
    g_timers[i] = last;
  }
  return top;
}

/* Пробуждение припаркованной задачи. Единственная реализация для await,
   события, таймера и I/O. Предусловие: g_lock удерживается.
   Если задача ещё не переключилась к планировщику (parked == 0), ставить её в
   очередь нельзя — она исполняется. Вместо этого поднимаем pending, и хвост
   run_task поставит её в очередь сразу после переключения. */
static int wake_parked_locked(cvn_task *t) {
  if (task_state(t) != CVN_TASK_WAITING)
    return 0; /* уже разбудили или задача завершилась */
  cvn_stats_inc(CVN_ST_WAITER_WAKES);
  if (t->parked) {
    task_state_publish(t, CVN_TASK_READY);
    if (!t->queued)
      enqueue_ready_locked(t);
  } else {
    t->pending = 1;
  }
  return 1;
}

/* Завершение асинхронной операции: результат кладётся в задачу, и если она
   уже припаркована — будится. Если фибра ещё не успела припарковаться,
   результат заберёт cvn_io_wait. */
static void wake_task_io(cvn_task *t, int64_t bytes, int32_t code) {
  lock_enter();
  t->io_bytes = bytes;
  t->io_code = code;
  t->io_ready = 1;
  wake_parked_locked(t);
  lock_leave();
}

/* Батч пробуждений: один захват g_lock на пачку. Ссылки, взятые таймерами,
   отпускаем уже без замка (`task_release_ref` берёт его сам). */
static void wake_flush(void) {
  int i;
  int n = g_wake_count;
  if (n == 0)
    return;
  g_wake_count = 0;
  lock_enter();
  for (i = 0; i < n; i++) {
    cvn_task *t = g_wake_batch[i].task;
    if (t == NULL)
      continue;
    t->io_events = g_wake_batch[i].events;
    wake_parked_locked(t);
  }
  lock_leave();
  for (i = 0; i < n; i++) {
    if (g_wake_batch[i].release)
      task_release_ref(g_wake_batch[i].task);
  }
}

static void wake_add(cvn_task *t, uint32_t events, int release) {
  if (t == NULL)
    return;
  if (g_wake_count == CVN_WAKE_BATCH)
    wake_flush();
  g_wake_batch[g_wake_count].task = t;
  g_wake_batch[g_wake_count].events = events;
  g_wake_batch[g_wake_count].release = release;
  g_wake_count++;
}

#ifdef _WIN32

/* --- асинхронные операции и порт завершения -------------------------- */

void cvn_async_op_begin(cvn_async_op *op) {
  lock_enter();
  op->next = g_async_ops;
  g_async_ops = op;
  lock_leave();
}

void cvn_async_op_end(cvn_async_op *op) {
  cvn_async_op **pp;
  lock_enter();
  pp = &g_async_ops;
  while (*pp != NULL) {
    if (*pp == op) {
      *pp = op->next;
      break;
    }
    pp = &(*pp)->next;
  }
  lock_leave();
}

void *cvn_iocp_handle(void) {
  return (void *)g_iocp;
}

static int32_t map_io_error(DWORD err) {
  if (err == ERROR_SUCCESS || err == ERROR_HANDLE_EOF)
    return CVN_OK;
  if (err == ERROR_OPERATION_ABORTED)
    return CVN_ERR_CANCELLED;
  return CVN_ERR_IO;
}

/* Пакет из порта: отдать операцию владельцу (done снимает её с учёта,
   публикует результат и освобождает память). */
static void iocp_dispatch(cvn_async_op *op, DWORD err, DWORD bytes) {
  op->done(op, (int64_t)bytes, map_io_error(err));
}

/* Отмена всех операций в полёте: их завершения (CANCELLED) ещё нужно
   разобрать до остановки loop'а. */
static void async_cancel_all(void) {
  cvn_async_op *op;
  lock_enter();
  for (op = g_async_ops; op != NULL; op = op->next) {
    if (op->handle != NULL)
      (void)CancelIoEx((HANDLE)op->handle, &op->ov);
  }
  lock_leave();
}

/* Добор запоздавших пакетов после остановки потока loop'а. */
static void iocp_drain(void) {
  for (;;) {
    DWORD bytes = 0;
    ULONG_PTR key = 0;
    LPOVERLAPPED pov = NULL;
    BOOL ok;
    if (g_iocp == NULL)
      return;
    ok = GetQueuedCompletionStatus(g_iocp, &bytes, &key, &pov, 0);
    if (pov == NULL)
      return;
    if (key == CVN_IOCP_AFD) {
      void *owner = NULL;
      uint32_t ev = 0;
      if (cvn_afd_dispatch(pov, &owner, &ev))
        wake_add((cvn_task *)owner, ev, 0);
      wake_flush();
      continue;
    }
    iocp_dispatch((cvn_async_op *)pov, ok ? 0u : GetLastError(), bytes);
  }
}

/* Команды loop'а на Windows: таймеры и остановка. Готовность сырых fd
   приходит не командами, а через AFD/IOCP. */
static void loop_process_cmds(cvn_loop_cmd *head, int *stopping) {
  cvn_loop_cmd *cmd = head;
  cvn_loop_cmd *done = NULL;
  while (cmd != NULL) {
    cvn_loop_cmd *next = cmd->next;
    cmd->next = NULL;
    if (cmd->kind == CVN_LOOP_TIMER) {
      timer_push(cmd->deadline, cmd->task);
    } else if (cmd->kind == CVN_LOOP_STOP) {
      *stopping = 1;
    }
    cmd->next = done;
    done = cmd;
    cmd = next;
  }
  loop_return_cmds(done);
}

static DWORD WINAPI loop_thread_proc(LPVOID p) {
  (void)p;
  for (;;) {
    cvn_loop_cmd *cmds;
    int stopping = 0;
    int timeout = 1000;
    DWORD bytes = 0;
    ULONG_PTR key = 0;
    LPOVERLAPPED pov = NULL;
    BOOL ok;

    cvn_stats_inc(CVN_ST_LOOP_ROUNDS);
    if (g_loop_poll_hook != NULL)
      g_loop_poll_hook();

    cmds = loop_take_cmds();
    loop_process_cmds(cmds, &stopping);
    if (stopping || atomic_load_explicit(&g_loop_stop, memory_order_acquire))
      break;

    if (g_timer_count > 0) {
      int64_t d = g_timers[0].deadline - now_ms();
      timeout = d <= 0 ? 0 : (int)(d > 1000 ? 1000 : d);
    }

    ok = GetQueuedCompletionStatus(g_iocp, &bytes, &key, &pov, (DWORD)timeout);
    if (pov != NULL) {
      if (key == CVN_IOCP_AFD) {
        void *owner = NULL;
        uint32_t ev = 0;
        if (cvn_afd_dispatch(pov, &owner, &ev))
          wake_add((cvn_task *)owner, ev, 0);
      } else {
        iocp_dispatch((cvn_async_op *)pov, ok ? 0u : GetLastError(), bytes);
      }
    } else if (ok) {
      if (key == CVN_IOCP_STOP)
        break;
      /* CVN_IOCP_WAKE: команды разберём на следующей итерации */
    } else if (GetLastError() != WAIT_TIMEOUT) {
      break; /* порт закрыт */
    }

    {
      int64_t now = now_ms();
      while (g_timer_count > 0 && g_timers[0].deadline <= now) {
        cvn_timer t = timer_pop();
        wake_add(t.task, 0, 1);
      }
      wake_flush();
    }
  }
  return 0;
}

static void loop_lock_init(void) {
  InitializeCriticalSection(&g_loop_lock);
}

/* Ресурсы loop'а создаются до старта воркеров: иначе первый же спящий воркер
   мог бы поставить команду в loop, у которого ещё нет ни порта, ни потока. */
static void loop_prepare(void) {
  WSADATA wsa;
  loop_lock_init();
  if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0)
    fatal("WSAStartup failed");
  g_iocp = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 0);
  if (g_iocp == NULL)
    fatal("IOCP creation failed");
  /* AFD не обязателен: если драйвер/режим недоступны, wait_fd остаётся на
     legacy-пути WSAPoll (счётчик io_polls это покажет). */
  (void)cvn_afd_init(g_iocp);
}

static void loop_start_thread(void) {
  atomic_store_explicit(&g_loop_stop, 0, memory_order_relaxed);
  g_loop_thread = CreateThread(NULL, 0, loop_thread_proc, NULL, 0, NULL);
  if (g_loop_thread == NULL)
    fatal("event loop thread failed");
  g_loop_running = 1;
}

static void loop_shutdown(void) {
  async_cancel_all();
  cvn_afd_cancel_all();
  /* Отменённые AFD-опросы завершаются пакетами; даём loop'у их разобрать,
     чтобы задачи не остались припаркованными, а узлы — в списке активных. */
  {
    int spin = 0;
    while (cvn_afd_pending() > 0 && spin < 500) {
      Sleep(1);
      spin++;
    }
  }
  atomic_store_explicit(&g_loop_stop, 1, memory_order_release);
  if (g_iocp != NULL)
    (void)PostQueuedCompletionStatus(g_iocp, 0, CVN_IOCP_STOP, NULL);
  if (g_loop_thread != NULL) {
    WaitForSingleObject(g_loop_thread, INFINITE);
    CloseHandle(g_loop_thread);
    g_loop_thread = NULL;
  }
  g_loop_running = 0;
  iocp_drain();
  cvn_afd_shutdown();
  if (g_iocp != NULL) {
    CloseHandle(g_iocp);
    g_iocp = NULL;
  }
  WSACleanup();
  {
    cvn_loop_cmd *left;
    loop_lock_enter();
    left = g_cmd_head;
    g_cmd_head = NULL;
    g_cmd_tail = NULL;
    cmd_free_list_locked(left);
    while (g_cmd_freelist != NULL) {
      cvn_loop_cmd *next = g_cmd_freelist->next;
      free(g_cmd_freelist);
      g_cmd_freelist = next;
    }
    loop_lock_leave();
  }
  DeleteCriticalSection(&g_loop_lock);
}
#else
/* POSIX: epoll + eventfd/pipe, ucontext. */

static unsigned fd_map_hash(int fd, int cap) {
  unsigned x = (unsigned)fd * 2654435761u;
  x ^= x >> 15;
  return x & (unsigned)(cap - 1);
}

static void fd_map_rehash(int new_cap) {
  cvn_fdentry **buckets =
      (cvn_fdentry **)calloc((size_t)new_cap, sizeof *buckets);
  int i;
  if (buckets == NULL)
    fatal("fd map allocation failed");
  for (i = 0; i < g_fd_map_cap; i++) {
    cvn_fdentry *e = g_fd_map[i];
    while (e != NULL) {
      cvn_fdentry *next = e->next;
      unsigned h = fd_map_hash(e->fd, new_cap);
      e->next = buckets[h];
      buckets[h] = e;
      e = next;
    }
  }
  free(g_fd_map);
  g_fd_map = buckets;
  g_fd_map_cap = new_cap;
}

static cvn_fdentry *fd_map_find(int fd) {
  cvn_fdentry *e;
  if (g_fd_map_cap == 0)
    return NULL;
  cvn_stats_inc(CVN_ST_FD_LOOKUPS);
  e = g_fd_map[fd_map_hash(fd, g_fd_map_cap)];
  while (e != NULL) {
    cvn_stats_inc(CVN_ST_FD_PROBES);
    if (e->fd == fd)
      return e;
    e = e->next;
  }
  return NULL;
}

static cvn_fdentry *fd_map_acquire(int fd) {
  cvn_fdentry *e = fd_map_find(fd);
  unsigned h;
  if (e != NULL)
    return e;
  if (g_fd_map_cap == 0)
    fd_map_rehash(64);
  else if (g_fd_map_count + 1 > g_fd_map_cap - g_fd_map_cap / 4)
    fd_map_rehash(g_fd_map_cap * 2);
  if (g_fd_freelist != NULL) {
    e = g_fd_freelist;
    g_fd_freelist = e->next;
    memset(e, 0, sizeof *e);
  } else {
    e = (cvn_fdentry *)calloc(1, sizeof *e);
    if (e == NULL)
      fatal("fd entry allocation failed");
  }
  e->fd = fd;
  h = fd_map_hash(fd, g_fd_map_cap);
  e->next = g_fd_map[h];
  g_fd_map[h] = e;
  g_fd_map_count++;
  return e;
}

static void fd_map_remove(int fd) {
  cvn_fdentry **pp;
  if (g_fd_map_cap == 0)
    return;
  pp = &g_fd_map[fd_map_hash(fd, g_fd_map_cap)];
  while (*pp != NULL) {
    if ((*pp)->fd == fd) {
      cvn_fdentry *e = *pp;
      *pp = e->next;
      e->next = g_fd_freelist;
      g_fd_freelist = e;
      g_fd_map_count--;
      return;
    }
    pp = &(*pp)->next;
  }
}

static void fd_map_shutdown(void) {
  int i;
  for (i = 0; i < g_fd_map_cap; i++) {
    cvn_fdentry *e = g_fd_map[i];
    while (e != NULL) {
      cvn_fdentry *next = e->next;
      free(e);
      e = next;
    }
  }
  free(g_fd_map);
  g_fd_map = NULL;
  g_fd_map_cap = 0;
  g_fd_map_count = 0;
  while (g_fd_freelist != NULL) {
    cvn_fdentry *next = g_fd_freelist->next;
    free(g_fd_freelist);
    g_fd_freelist = next;
  }
}

/* Взведение ожидания в epoll. Первый раз — ADD, дальше — MOD: EPOLLONESHOT
   снимает готовность автоматически, поэтому DEL на пробуждении больше не
   нужен, а на парковку приходится один регистрационный syscall.
   Возвращает 0 — взведено, -1 — ошибка fd, -2 — на этом fd уже кто-то ждёт. */
static int fd_arm(int fd, uint32_t events, cvn_task *t) {
  cvn_fdentry *e;
  struct epoll_event ev;
  int op;
  int rc;
  if (g_epoll_fd < 0)
    return -1;
  e = fd_map_acquire(fd);
  if (e == NULL)
    return -1;
  if (e->task != NULL)
    return -2; /* второй ждущий на том же fd — fail-closed, не вечный сон */
  memset(&ev, 0, sizeof ev);
  if (events & CVN_IO_READ)
    ev.events |= EPOLLIN;
  if (events & CVN_IO_WRITE)
    ev.events |= EPOLLOUT;
  ev.events |= EPOLLONESHOT;
  ev.data.fd = fd;
  op = e->registered ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
  cvn_stats_inc(CVN_ST_FD_REGS);
  rc = epoll_ctl(g_epoll_fd, op, fd, &ev);
  if (rc != 0 && op == EPOLL_CTL_MOD && errno == ENOENT) {
    /* fd переоткрыт без notify: epoll снял старую регистрацию сам. */
    cvn_stats_inc(CVN_ST_FD_REGS);
    rc = epoll_ctl(g_epoll_fd, EPOLL_CTL_ADD, fd, &ev);
  } else if (rc != 0 && op == EPOLL_CTL_ADD && errno == EEXIST) {
    cvn_stats_inc(CVN_ST_FD_REGS);
    rc = epoll_ctl(g_epoll_fd, EPOLL_CTL_MOD, fd, &ev);
  }
  if (rc != 0) {
    if (!e->registered)
      fd_map_remove(fd);
    return -1;
  }
  e->registered = 1;
  e->events = events;
  e->task = t;
  return 0;
}

/* Готовность fd: событие из epoll'а. ONESHOT уже разоружил fd — снимаем только
   ожидающего и кладём пробуждение в батч. Неизвестный fd — застарелое событие
   (DEL не нужен, см. fd_notify_close), игнорируем. */
static void fd_dispatch(int fd, uint32_t events) {
  cvn_fdentry *e = fd_map_find(fd);
  cvn_task *t;
  if (e == NULL || e->task == NULL)
    return;
  t = e->task;
  e->task = NULL;
  wake_add(t, events, 0);
}

/* Закрытие: разбудить ожидающего и снять запись. DEL не нужен: close(2) сам
   снимает регистрацию, а при переиспользовании номера fd взведение уйдёт в
   MOD/ADD self-heal. Это убирает и гонку «DEL по уже переиспользованному fd». */
static void fd_notify_close(int fd) {
  cvn_fdentry *e = fd_map_find(fd);
  if (e == NULL)
    return;
  if (e->task != NULL) {
    wake_add(e->task, CVN_IO_ERR, 0);
    e->task = NULL;
  }
  fd_map_remove(fd);
}

static int wake_fd_init(void) {
#if defined(__linux__)
  g_wake_fd = eventfd(0u, EFD_NONBLOCK | EFD_CLOEXEC);
  if (g_wake_fd >= 0) {
    g_wake_is_eventfd = 1;
    g_wake_write = g_wake_fd;
    return 0;
  }
#endif
  {
    int p[2];
    int flags;
    if (pipe(p) != 0)
      return -1;
    flags = fcntl(p[0], F_GETFL, 0);
    (void)fcntl(p[0], F_SETFL, flags | O_NONBLOCK);
    flags = fcntl(p[1], F_GETFL, 0);
    (void)fcntl(p[1], F_SETFL, flags | O_NONBLOCK);
    g_wake_fd = p[0];
    g_wake_write = p[1];
    g_wake_is_eventfd = 0;
    return 0;
  }
}

static void loop_drain_wake(void) {
  if (g_wake_is_eventfd) {
    uint64_t v;
    ssize_t n = read(g_wake_fd, &v, sizeof v);
    (void)n;
  } else {
    char buf[256];
    ssize_t n = read(g_wake_fd, buf, sizeof buf);
    (void)n;
  }
}

static void loop_process_cmds(cvn_loop_cmd *head, int *stopping) {
  cvn_loop_cmd *cmd = head;
  cvn_loop_cmd *done = NULL;
  while (cmd != NULL) {
    cvn_loop_cmd *next = cmd->next;
    cmd->next = NULL;
    if (cmd->kind == CVN_LOOP_TIMER) {
      timer_push(cmd->deadline, cmd->task);
    } else if (cmd->kind == CVN_LOOP_FD) {
      int rc = fd_arm(cmd->fd, cmd->events, cmd->task);
      if (rc != 0) {
        /* Конфликт или ошибка регистрации: задача не должна остаться
           припаркованной. */
        if (rc == -2)
          cvn_stats_inc(CVN_ST_FD_CONFLICTS);
        wake_add(cmd->task, CVN_IO_ERR, 0);
      }
    } else if (cmd->kind == CVN_LOOP_FD_CLOSE) {
      fd_notify_close(cmd->fd);
    } else if (cmd->kind == CVN_LOOP_STOP) {
      *stopping = 1;
    }
    cmd->next = done;
    done = cmd;
    cmd = next;
  }
  loop_return_cmds(done);
}

static void *loop_thread_proc(void *p) {
  (void)p;
  struct epoll_event evs[64];
  for (;;) {
    cvn_loop_cmd *cmds;
    int stopping = 0;
    int timeout = 1000;
    int n;
    int i;

    cvn_stats_inc(CVN_ST_LOOP_ROUNDS);
    if (g_loop_poll_hook != NULL)
      g_loop_poll_hook();

    cmds = loop_take_cmds();
    loop_process_cmds(cmds, &stopping);
    if (stopping || atomic_load_explicit(&g_loop_stop, memory_order_acquire))
      break;

    if (g_timer_count > 0) {
      int64_t d = g_timers[0].deadline - now_ms();
      timeout = d <= 0 ? 0 : (int)(d > 1000 ? 1000 : d);
    }
    /* Разбор команд мог накопить пробуждения (ошибки взведения, закрытия). */
    wake_flush();

    n = epoll_wait(g_epoll_fd, evs, 64, timeout);
    for (i = 0; i < n; i++) {
      int fd = evs[i].data.fd;
      uint32_t ev = 0;
      if (fd == g_wake_fd) {
        loop_drain_wake();
        continue;
      }
      if (evs[i].events & (EPOLLIN | EPOLLHUP))
        ev |= CVN_IO_READ;
      if (evs[i].events & EPOLLOUT)
        ev |= CVN_IO_WRITE;
#if defined(EPOLLERR)
      if (evs[i].events & EPOLLERR)
        ev |= CVN_IO_ERR;
#endif
      if (ev == 0)
        ev = CVN_IO_ERR;
      fd_dispatch(fd, ev);
    }

    /* Истёкшие таймеры — в тот же батч и под тот же захват g_lock. */
    {
      int64_t now = now_ms();
      while (g_timer_count > 0 && g_timers[0].deadline <= now) {
        cvn_timer t = timer_pop();
        wake_add(t.task, 0, 1);
      }
    }
    wake_flush();
  }
  return NULL;
}

static void loop_lock_init(void) {
  pthread_mutex_init(&g_loop_lock, NULL);
}

static void loop_prepare(void) {
  struct epoll_event ev;
  loop_lock_init();
#ifdef EPOLL_CLOEXEC
  g_epoll_fd = epoll_create1(EPOLL_CLOEXEC);
#else
  g_epoll_fd = epoll_create1(0);
#endif
  if (g_epoll_fd < 0)
    fatal("epoll_create1 failed");
  if (wake_fd_init() != 0)
    fatal("wake fd creation failed");
  memset(&ev, 0, sizeof ev);
  ev.events = EPOLLIN;
  ev.data.fd = g_wake_fd;
  if (epoll_ctl(g_epoll_fd, EPOLL_CTL_ADD, g_wake_fd, &ev) != 0)
    fatal("wake fd registration failed");
  fd_map_rehash(64);
}

static void loop_start_thread(void) {
  atomic_store_explicit(&g_loop_stop, 0, memory_order_relaxed);
  if (pthread_create(&g_loop_thread, NULL, loop_thread_proc, NULL) != 0)
    fatal("event loop thread failed");
  g_loop_running = 1;
}

static void loop_shutdown(void) {
  cvn_loop_cmd *left;
  loop_post(CVN_LOOP_STOP, NULL, 0, 0, 0);
  atomic_store_explicit(&g_loop_stop, 1, memory_order_release);
  pthread_join(g_loop_thread, NULL);
  g_loop_running = 0;
  if (g_epoll_fd >= 0) {
    close(g_epoll_fd);
    g_epoll_fd = -1;
  }
  if (g_wake_fd >= 0) {
    close(g_wake_fd);
    g_wake_fd = -1;
  }
  if (!g_wake_is_eventfd && g_wake_write >= 0) {
    close(g_wake_write);
    g_wake_write = -1;
  }
  g_wake_is_eventfd = 0;
  /* Узлы, поставленные после STOP (из ещё живых воркеров), разбирать некому:
     освобождаем и их, и пул. Записи задач снимаются shutdown'ом. */
  loop_lock_enter();
  left = g_cmd_head;
  g_cmd_head = NULL;
  g_cmd_tail = NULL;
  cmd_free_list_locked(left);
  while (g_cmd_freelist != NULL) {
    cvn_loop_cmd *next = g_cmd_freelist->next;
    free(g_cmd_freelist);
    g_cmd_freelist = next;
  }
  loop_lock_leave();
  pthread_mutex_destroy(&g_loop_lock);
  fd_map_shutdown();
}
#endif

/* ------------------------------------------------------------- контекст --- */

/* Тело задачи для recover-рамки: fn либо завершает задачу сам
   (cvn_task_finish_current не возвращается), либо возвращается, и тогда
   вызывающий завершает задачу как неуспешную. */
static cvn_error task_body(void *p) {
  cvn_task *t = (cvn_task *)p;
  t->fn(t->env);
  return cvn_error_make(CVN_OK);
}

/* Завершение задачи после panic. Раскладка буфера результата известна из
   result_kind, поэтому она не угадывается по размеру. */
static void task_finish_with_panic(cvn_task *t, int32_t code) {
  if (t->result_kind == CVN_RESULT_OPAQUE_KIND) {
    /* Раскладка неизвестна (C-задача): помечаем отказ, await вернёт NULL,
       и сгенерированный код даст error.Task. */
    t->panic_code = code;
    cvn_task_finish_current(NULL, 0);
    return;
  }
  {
    /* Хватает для обоих видов: cvn_error (24 Б) либо tag+pad+error. */
    unsigned char img[CVN_RESULT_ERR_OFFSET + sizeof(cvn_error)];
    cvn_error e = cvn_error_make(code);
    size_t off = (t->result_kind == CVN_RESULT_TAGGED_KIND)
                     ? (size_t)CVN_RESULT_ERR_OFFSET
                     : (size_t)0;
    memset(img, 0, sizeof img);
    if (t->result_kind == CVN_RESULT_TAGGED_KIND) {
      uint32_t tag = 1u;
      memcpy(img, &tag, sizeof tag);
    }
    memcpy(img + off, &e, sizeof e);
    cvn_task_finish_current(img, (int64_t)sizeof img);
  }
}

static void task_trampoline_body(cvn_task *t, int *completed) {
  if (t->result_kind == CVN_RESULT_OPAQUE_KIND) {
    /* Корень и C-задачи: прежняя семантика, panic завершает процесс. */
    cvn_error e;
    t->fn(t->env);
    if (*completed)
      return; /* тело завершило задачу само (штатный путь) */
    e = cvn_error_make(CVN_ERR_TASK);
    cvn_task_finish_current(&e, (int64_t)sizeof e);
    return;
  }
  {
    cvn_error e = cvn_recover_call(task_body, t);
    /* Сюда попадаем и при штатном завершении (finish_current теперь
       возвращает управление), и при panic. Признак берём из отметки, а не из
       записи задачи: она могла быть уже освобождена ожидающим. */
    if (*completed)
      return;
    if (e.code == CVN_OK)
      e = cvn_error_make(CVN_ERR_TASK);
    task_finish_with_panic(t, e.code);
  }
}

static void switch_to_sched(void); /* определён ниже */

/* Цикл фибры: «взять назначение → выполнить → вернуться к планировщику».
   Фибра живёт до shutdown и переиспользуется разными задачами, поэтому
   создание стека уходит из горячего пути.

   Когда задача завершается, finish_current переключается к планировщику; фибра
   возобновляется уже с новым назначением в f->assigned, кадры прошлой задачи
   разматываются штатным возвратом, и цикл берёт следующую задачу. */
static void fiber_loop(cvn_fiber *f) {
  tls_fiber = f;
  for (;;) {
    cvn_task *t = f->assigned;
    f->assigned = NULL;
    if (t == NULL) {
      /* Свободна: ждём назначения от планировщика. */
      switch_to_sched();
      continue;
    }
    f->completed = 0; /* прошлая размотка уже завершилась */
    tls_task = t;
    task_trampoline_body(t, &f->completed);
    tls_task = NULL;
  }
}

#ifdef _WIN32
static VOID CALLBACK fiber_main(void *p) { fiber_loop((cvn_fiber *)p); }
#else
static void fiber_main(void) { fiber_loop(tls_fiber); }
#endif

static cvn_fiber *make_task_fiber(void) {
  cvn_fiber *f = (cvn_fiber *)calloc(1, sizeof *f);
  if (f == NULL)
    fatal("fiber allocation failed");
#ifdef _WIN32
  {
    /* commit < reserve: фибра занимает память по факту, резерв остаётся
       прежним. Раньше commit == reserve == 256 КБ на каждую задачу. */
    SIZE_T reserve = (SIZE_T)g_stack_kb * 1024;
    SIZE_T commit = (SIZE_T)(g_stack_kb < 64 ? g_stack_kb : 64) * 1024;
    f->handle = CreateFiberEx(commit, reserve, FIBER_FLAG_FLOAT_SWITCH,
                              (LPFIBER_START_ROUTINE)fiber_main, f);
  }
  if (f->handle == NULL)
    fatal("CreateFiberEx failed");
#else
  {
    long page = sysconf(_SC_PAGESIZE);
    size_t page_size = page > 0 ? (size_t)page : 4096u;
    size_t stack_len = (size_t)g_stack_kb * 1024;
    f->map_len = stack_len + page_size;
    f->map_base = mmap(NULL, f->map_len, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (f->map_base == MAP_FAILED)
      fatal("mmap fiber stack failed");
    /* Нижняя страница — guard: переполнение стека даёт SIGSEGV вместо
       тихой порчи соседней памяти (раньше страховки не было вовсе). */
    if (mprotect(f->map_base, page_size, PROT_NONE) != 0)
      fatal("mprotect guard page failed");
    if (getcontext(&f->ctx) != 0)
      fatal("getcontext failed");
    f->ctx.uc_stack.ss_sp = (char *)f->map_base + page_size;
    f->ctx.uc_stack.ss_size = stack_len;
    f->ctx.uc_link = NULL;
    makecontext(&f->ctx, fiber_main, 0);
  }
#endif
  return f;
}

static void free_task_fiber(cvn_fiber *f) {
  if (f == NULL)
    return;
#ifdef _WIN32
  if (f->handle != NULL)
    DeleteFiber(f->handle);
#else
  if (f->map_base != NULL && f->map_base != MAP_FAILED)
    munmap(f->map_base, f->map_len);
#endif
  free(f);
}

/* --- пул фибр воркера --------------------------------------------------- */
/* Предел на воркер: пул нужен, чтобы не создавать фибру на каждую задачу, но
   он не должен удерживать неограниченную память под пиковую нагрузку. */
#define CVN_FIBER_POOL_MAX 32

static cvn_fiber *fiber_acquire(cvn_worker *w) {
  cvn_fiber *f;
  if (w->free_fibers != NULL) {
    f = w->free_fibers;
    w->free_fibers = f->next;
    f->next = NULL;
    w->free_count--;
    cvn_stats_inc(CVN_ST_FIBERS_REUSED);
    return f;
  }
  cvn_stats_inc(CVN_ST_FIBERS_CREATED);
  return make_task_fiber();
}

static void fiber_release(cvn_worker *w, cvn_fiber *f) {
  if (f == NULL)
    return;
  if (w->free_count >= CVN_FIBER_POOL_MAX) {
    free_task_fiber(f);
    return;
  }
  f->assigned = NULL;
  f->next = w->free_fibers;
  w->free_fibers = f;
  w->free_count++;
}

static void fiber_pool_drain(cvn_worker *w) {
  while (w->free_fibers != NULL) {
    cvn_fiber *next = w->free_fibers->next;
    free_task_fiber(w->free_fibers);
    w->free_fibers = next;
  }
  w->free_count = 0;
}

static void switch_to_sched(void) {
  if (tls_fiber == NULL)
    fatal("park on stackless task"); /* означает ошибку анализа эффектов */
  cvn_stats_inc(CVN_ST_CONTEXT_SWITCHES);
  if (tls_task != NULL)
    tls_task->panic_top = cvn_panic_top_take();
#ifdef _WIN32
  SwitchToFiber(tls_worker->sched->handle);
#else
  swapcontext(&tls_fiber->ctx, &tls_worker->sched_ctx);
#endif
}

/* --------------------------------------------------------------- задачи --- */

/* Порог встраивания env и result в запись задачи: типичная задача несёт
   несколько десятков байт, и три аллокации на неё — заметная часть цены. */
#define CVN_TASK_INLINE_MAX 128

static cvn_task *task_alloc(cvn_task_fn fn, const void *env, int64_t env_size,
                            int64_t result_size, int32_t no_lock,
                            int32_t result_kind, int32_t stackless,
                            int32_t detached) {
  int64_t inline_sz = env_size + result_size;
  int use_inline = inline_sz > 0 && inline_sz <= CVN_TASK_INLINE_MAX;
  cvn_task *t;
  if (use_inline)
    t = (cvn_task *)calloc(1, sizeof *t + (size_t)inline_sz);
  else
    t = (cvn_task *)calloc(1, sizeof *t);
  if (t == NULL)
    fatal("task allocation failed");
  t->fn = fn;
  t->no_lock = no_lock;
  t->result_kind = result_kind;
  t->stackless = stackless;
  t->env_size = env_size;
  t->result_size = result_size;
  if (use_inline) {
    t->inline_bytes = (int32_t)inline_sz;
    t->env = t->inline_data;
    /* calloc уже занулил результат — контракт «result по умолчанию нулевой». */
    t->result = t->inline_data + env_size;
  } else {
    t->inline_bytes = 0;
    t->env = malloc(env_size > 0 ? (size_t)env_size : 1);
    if (t->env == NULL)
      fatal("task env allocation failed");
    t->result = calloc(1, result_size > 0 ? (size_t)result_size : 1);
    if (t->result == NULL)
      fatal("task result allocation failed");
  }
  if (env != NULL && env_size > 0)
    memcpy(t->env, env, (size_t)env_size);
  task_state_set(t, CVN_TASK_READY);
  t->home = -1;
  t->worker_id = -1;
  t->detached = detached;
  /* 1 — исполнитель; хендл добавляет вторую ссылку. */
  atomic_init(&t->refs, detached ? 1 : 2);
  (void)atomic_fetch_add_explicit(&g_live_tasks, 1, memory_order_relaxed);
  return t;
}

/* Освобождение записи: внешние буферы освобождаются, встроенные — вместе с
   записью. */
static void task_destroy(cvn_task *t) {
  if (t == NULL)
    return;
  if (t->fiber != NULL) {
    free_task_fiber(t->fiber);
    t->fiber = NULL;
  }
  if (t->inline_bytes == 0) {
    free(t->env);
    free(t->result);
  }
  cvn_stats_inc(CVN_ST_TASKS_FREED);
  (void)atomic_fetch_sub_explicit(&g_live_tasks, 1, memory_order_relaxed);
  free(t);
}

int64_t cvn_task_live_count(void) {
  return (int64_t)atomic_load_explicit(&g_live_tasks, memory_order_relaxed);
}

/* Снятие одной ссылки. Запись исчезает на последней, поэтому исполнитель и
   ожидающий могут отпускать её в любом порядке: если первым отпустит
   ожидающий, запись доживёт до выхода из run_task, и наоборот. */
static void task_ref(cvn_task *t) {
  if (t != NULL)
    (void)atomic_fetch_add_explicit(&t->refs, 1, memory_order_relaxed);
}

static void task_release_ref(cvn_task *t) {
  int left;
  if (t == NULL)
    return;
  left = (int)atomic_fetch_sub_explicit(&t->refs, 1, memory_order_acq_rel) - 1;
  if (left < 0)
    fatal("task refs underflow");
  if (left != 0)
    return;
  lock_enter();
  if (t->all_prev != NULL)
    t->all_prev->all_next = t->all_next;
  else
    g_all_tasks = t->all_next;
  if (t->all_next != NULL)
    t->all_next->all_prev = t->all_prev;
  lock_leave();
  task_destroy(t);
}

void cvn_task_release(cvn_task *t) { task_release_ref(t); }

static cvn_task *task_spawn_impl(cvn_task_fn fn, const void *env,
                                 int64_t env_size, int64_t result_size,
                                 int32_t no_lock, int32_t result_kind,
                                 int32_t stackless, int32_t detached) {
  cvn_task *t;
  if (fn == NULL || result_size <= 0)
    return NULL;
  t = task_alloc(fn, env, env_size, result_size, no_lock, result_kind,
                 stackless, detached);
  if (g_serial_lane && !no_lock)
    t->home = 0;
  cvn_stats_inc(CVN_ST_SPAWNS);
  cvn_stats_inc(t->home >= 0 ? CVN_ST_SPAWNED_SERIAL
                             : CVN_ST_SPAWNED_PARALLEL);
  lock_enter();
  t->all_prev = NULL;
  t->all_next = g_all_tasks;
  if (g_all_tasks != NULL)
    g_all_tasks->all_prev = t;
  g_all_tasks = t;
  enqueue_ready_locked(t);
  lock_leave();
  return t;
}

cvn_task *cvn_task_spawn_ex(cvn_task_fn fn, const void *env, int64_t env_size,
                            int64_t result_size, int32_t no_lock) {
  return task_spawn_impl(fn, env, env_size, result_size, no_lock,
                         CVN_RESULT_OPAQUE_KIND, 0, 0);
}

cvn_task *cvn_task_spawn_typed(cvn_task_fn fn, const void *env,
                               int64_t env_size, int64_t result_size,
                               int32_t no_lock, int32_t result_kind,
                               int32_t stackless, int32_t detached) {
  return task_spawn_impl(fn, env, env_size, result_size, no_lock, result_kind,
                         stackless, detached);
}

cvn_task *cvn_task_spawn(cvn_task_fn fn, const void *env, int64_t env_size,
                         int64_t result_size) {
  return task_spawn_impl(fn, env, env_size, result_size, 0,
                         CVN_RESULT_OPAQUE_KIND, 0, 0);
}

void cvn_task_finish_current(const void *result, int64_t result_size) {
  cvn_task *t = tls_task;
  cvn_task *w;
  if (t == NULL)
    fatal("task_finish outside task");
  lock_enter();
  if (result != NULL && result_size > 0 && t->result != NULL) {
    int64_t n = result_size < t->result_size ? result_size : t->result_size;
    memcpy(t->result, result, (size_t)n);
  }
  task_state_publish(t, CVN_TASK_DONE);
  cvn_stats_inc(CVN_ST_TASKS_DONE);
  w = t->waiters;
  t->waiters = NULL;
  while (w != NULL) {
    cvn_task *next = w->wait_next;
    w->wait_next = NULL;
    wake_parked_locked(w);
    w = next;
  }
  lock_leave();
  if (tls_completed != NULL)
    *tls_completed = 1;
  if (!t->stackless)
    switch_to_sched();
  /* Возврат штатный. Для задачи без стека управление уже в run_task; для
     фибровой задачи фибра возобновится только с новым назначением, кадры
     задачи размотаются возвратом, и цикл фибры возьмёт следующую задачу. */
}

/* Единая точка перевода задачи в ожидание. Предусловие — g_lock удерживается.
   Сбрасывает прошлый цикл парковки: задача ещё исполняется (parked == 0), и
   если её разбудят в окне до переключения, будильщик поднимет pending. */
static void task_park_begin(cvn_task *t) {
  if (t->parked)
    fatal("park while parked");
  task_state_set(t, CVN_TASK_WAITING);
  t->parked = 0;
  t->pending = 0;
  cvn_stats_inc(CVN_ST_PARKS);
}

#ifdef _WIN32
/* Отмена парковки, если взвести ожидание не удалось (Windows/AFD: ошибка
   регистрации). Предусловие — g_lock удерживается. */
static void task_park_abort(cvn_task *t) {
  task_state_set(t, CVN_TASK_RUNNING);
  t->parked = 0;
  t->pending = 0;
}
#endif

/* Результат для await: NULL означает отказ задачи, и сгенерированный код
   превращает его в error.Task для любого типа результата. */
static void *task_result_of(cvn_task *t) {
  if (t->panic_code != 0)
    return NULL;
  return t->result;
}

void *cvn_task_await(cvn_task *t) {
  cvn_task *cur = tls_task;
  if (t == NULL)
    return NULL;
  if (cur == NULL)
    fatal("await outside task");
  if (cur == t)
    fatal("task awaits itself");
  lock_enter();
  if (task_state(t) == CVN_TASK_DONE) {
    void *r = task_result_of(t);
    lock_leave();
    return r;
  }
  task_park_begin(cur);
  cur->wait_next = t->waiters;
  t->waiters = cur;
  lock_leave();
  switch_to_sched();
  return task_result_of(t);
}

void cvn_task_yield(void) {
  /* Кооперативная уступка без круга через event loop: паркуемся и сразу
     поднимаем pending — будить нас некому, планировщик поставит задачу в хвост
     локальной очереди сам. Справедливость FIFO сохраняется, цена — одно
     переключение контекста. */
  cvn_task *t = tls_task;
  if (t == NULL)
    return;
  lock_enter();
  task_park_begin(t);
  t->pending = 1;
  lock_leave();
  switch_to_sched();
}

/* ---- внутренний API для каналов и синхронизации (cvnrt_internal.h) ----
 * Проверка условия и парковка должны быть под одним замком, иначе пробуждение
 * теряется. Поэтому владелец объекта держит cvn_rt_lock на время проверки и
 * использует cvn_rt_park_locked для самой парковки. */

void cvn_rt_lock(void) {
  /* Ленивая инициализация: каналом и WaitGroup можно пользоваться и вне
     исполнителя (C-юниты). В исполнителе замок уже инициализирован до старта
     воркеров, так что здесь остаётся только проверка флага. */
  lock_init();
  lock_enter();
}
void cvn_rt_unlock(void) { lock_leave(); }
void cvn_rt_switch(void) { switch_to_sched(); }
bool cvn_rt_in_task(void) { return tls_task != NULL; }

void cvn_rt_park_locked(cvn_task **list) {
  cvn_task *t = tls_task;
  if (t == NULL)
    fatal("park outside task");
  if (t->wait_next != NULL)
    fatal("already waiting");
  task_park_begin(t);
  t->wait_next = *list;
  *list = t;
}

int cvn_rt_wake_one_locked(cvn_task **list) {
  while (*list != NULL) {
    cvn_task *t = *list;
    *list = t->wait_next;
    t->wait_next = NULL;
    if (wake_parked_locked(t))
      return 1;
    /* Голова не ждёт (уже разбудили таймаутом) — идём дальше, иначе
       пробуждение пропадёт. */
  }
  return 0;
}

void cvn_rt_wake_all_locked(cvn_task **list) {
  while (*list != NULL) {
    cvn_task *t = *list;
    *list = t->wait_next;
    t->wait_next = NULL;
    (void)wake_parked_locked(t);
  }
}

/* ------------------------------------------------------------- события --- */
/* Одноразовое событие: парковка нескольких фибер до «наступило».
   Используется сигналами завершения; поля задачи (state/wait_next) уже
   есть, отдельной модели ожидания не нужно. */

struct cvn_event {
  int set;
  cvn_task *waiters;
};

cvn_event *cvn_event_new(void) {
  cvn_event *e = (cvn_event *)calloc(1, sizeof *e);
  return e;
}

void cvn_event_free(cvn_event *e) { free(e); }

void cvn_event_set(cvn_event *e) {
  cvn_task *w;
  if (e == NULL)
    return;
  lock_enter();
  e->set = 1;
  w = e->waiters;
  e->waiters = NULL;
  while (w != NULL) {
    cvn_task *next = w->wait_next;
    w->wait_next = NULL;
    wake_parked_locked(w);
    w = next;
  }
  lock_leave();
}

bool cvn_event_is_set(cvn_event *e) {
  int r;
  if (e == NULL)
    return false;
  lock_enter();
  r = e->set;
  lock_leave();
  return r != 0;
}

void cvn_event_wait(cvn_event *e) {
  cvn_task *cur = tls_task;
  if (e == NULL || cur == NULL)
    return; /* вне фиберы ждать нечего */
  lock_enter();
  if (e->set) {
    lock_leave();
    return;
  }
  task_park_begin(cur);
  cur->wait_next = e->waiters;
  e->waiters = cur;
  lock_leave();
  switch_to_sched();
}

bool cvn_event_wait_timeout(cvn_event *e, int64_t ms) {
  cvn_task *cur = tls_task;
  bool ok;
  int found;
  if (e == NULL)
    return true;
  if (ms < 0) {
    cvn_event_wait(e);
    return cvn_event_is_set(e);
  }
  if (cur == NULL)
    return cvn_event_is_set(e);
  lock_enter();
  if (e->set) {
    lock_leave();
    return true;
  }
  task_park_begin(cur);
  cur->wait_next = e->waiters;
  e->waiters = cur;
  /* Ссылку отпустит таймер: он переживает парковку. */
  task_ref(cur);
  lock_leave();
  /* Узел команды — из пула loop'а: аллокации на парковку нет. */
  loop_post(CVN_LOOP_TIMER, cur, 0, 0, now_ms() + ms);
  switch_to_sched();
  /* Проснулись: либо событие, либо таймаут. Если таймаут — надо снять себя из
     списка ждущих, иначе event_set позже разбудит уже освобождённую задачу. */
  lock_enter();
  found = 0;
  {
    cvn_task **pp = &e->waiters;
    while (*pp != NULL) {
      if (*pp == cur) {
        *pp = cur->wait_next;
        cur->wait_next = NULL;
        found = 1;
        break;
      }
      pp = &(*pp)->wait_next;
    }
  }
  (void)found;
  ok = e->set != 0;
  lock_leave();
  return ok;
}

void cvn_sleep_ms(int64_t ms) {
  cvn_task *t = tls_task;
  if (t == NULL)
    fatal("sleep outside task");
  if (ms <= 0) {
    /* Нулевой сон — это уступка: без команды в loop и без таймера. */
    cvn_task_yield();
    return;
  }
  lock_enter();
  task_park_begin(t);
  /* Таймер переживает парковку и держит ссылку на запись: иначе после
     пробуждения задачи запись могла бы освободиться, а таймер всё ещё
     указывал бы на неё. */
  task_ref(t);
  lock_leave();
  loop_post(CVN_LOOP_TIMER, t, 0, 0, now_ms() + ms);
  switch_to_sched();
}

int cvn_task_wait_fd(int fd, uint32_t events) {
#ifdef _WIN32
  WSAPOLLFD p;
  cvn_task *t = tls_task;
  if (t == NULL)
    fatal("wait_fd outside task");
  if (fd < 0)
    return 0;
  cvn_stats_inc(CVN_ST_FD_WAITS);
  if (cvn_afd_available()) {
    int rc;
    lock_enter();
    t->io_events = 0;
    task_park_begin(t);
    lock_leave();
    rc = cvn_afd_arm(&t->afd, fd, events, t);
    if (rc == 1) {
      /* Опрос завершился синхронно: пакета не будет, парковка не нужна. */
      int got;
      lock_enter();
      task_park_abort(t);
      got = (int)t->afd.ready;
      lock_leave();
      return got;
    }
    if (rc == -2) {
      lock_enter();
      task_park_abort(t);
      lock_leave();
      cvn_stats_inc(CVN_ST_FD_CONFLICTS);
      return CVN_IO_ERR;
    }
    if (rc < 0) {
      lock_enter();
      task_park_abort(t);
      lock_leave();
      return CVN_IO_ERR;
    }
    switch_to_sched();
    lock_enter();
    {
      int got = (int)t->io_events;
      lock_leave();
      return got;
    }
  }
  /* Legacy-путь: AFD недоступен. На Windows сокеты работают через IOCP
     (операция сама завершается пакетом); для сырых дескрипторов готовность
     опрашивается кооперативно: фибра уступает воркер планировщику. */
  for (;;) {
    int r;
    uint32_t out = 0;
    memset(&p, 0, sizeof p);
    p.fd = (SOCKET)(uintptr_t)fd;
    if (events & CVN_IO_READ)
      p.events |= POLLRDNORM;
    if (events & CVN_IO_WRITE)
      p.events |= POLLWRNORM;
    cvn_stats_inc(CVN_ST_IO_POLLS);
    r = WSAPoll(&p, 1, 0);
    if (r < 0)
      return 0;
    if (r > 0) {
      if (p.revents & (POLLRDNORM | POLLIN))
        out |= CVN_IO_READ;
      if (p.revents & (POLLWRNORM | POLLOUT))
        out |= CVN_IO_WRITE;
      if (p.revents & (POLLERR | POLLHUP | POLLNVAL))
        out |= CVN_IO_ERR;
      return (int)out;
    }
    cvn_sleep_ms(1);
  }
#else
  cvn_task *t = tls_task;
  if (t == NULL)
    fatal("wait_fd outside task");
  cvn_stats_inc(CVN_ST_FD_WAITS);
  /* io_events принадлежит wake_task (пишет под локом), значит и сбрасывать,
     и читать его нужно тоже под локом. */
  lock_enter();
  t->io_events = 0;
  task_park_begin(t);
  lock_leave();
  loop_post(CVN_LOOP_FD, t, fd, events, 0);
  switch_to_sched();
  lock_enter();
  {
    int got = (int)t->io_events;
    lock_leave();
    return got;
  }
#endif
}

/* Разбудить ожидающих fd после close: epoll сам не сообщит о закрытом fd. */
void cvn_task_notify_fd_close(int fd) {
#ifndef _WIN32
  if (fd < 0 || !g_loop_running)
    return;
  loop_post(CVN_LOOP_FD_CLOSE, NULL, fd, 0, 0);
#else
  /* AFD: отменяем опрос — завершение придёт как CANCELLED и разбудит задачу
     с ошибкой. На legacy-пути отменять нечего. */
  if (fd >= 0)
    cvn_afd_cancel_fd(fd);
#endif
}

/* -------------------------------------------------- асинхронный файловый I/O --- */

static void (*g_io_shutdown_hook)(void) = NULL;

cvn_task *cvn_task_current(void) {
  return tls_task;
}

void *cvn_task_panic_top(void) {
  return tls_task != NULL ? tls_task->panic_top : NULL;
}

void cvn_task_panic_set_top(void *frame) {
  if (tls_task != NULL)
    tls_task->panic_top = frame;
}

void cvn_io_set_shutdown_hook(void (*fn)(void)) {
  g_io_shutdown_hook = fn;
}

/* Парковка текущей фибры до завершения операции (cvn_io_complete).
   Вызывается из async-backend'а после submit: если завершение пришло раньше,
   результат уже лежит в задаче и парковки не будет. */
int32_t cvn_io_wait(int64_t *bytes_out) {
  cvn_task *t = tls_task;
  int32_t code;
  if (t == NULL)
    return CVN_ERR_IO;
  lock_enter();
  if (!t->io_ready) {
    task_park_begin(t);
    lock_leave();
    switch_to_sched();
    lock_enter();
  }
  code = t->io_code;
  if (bytes_out != NULL)
    *bytes_out = t->io_bytes;
  t->io_ready = 0;
  t->io_bytes = 0;
  t->io_code = 0;
  lock_leave();
  return code;
}

/* Публикация завершения операции: будит припаркованную фиберу. Вызывается из
   потока loop'а (пакет IOCP), из потока сброса на диск или из submitting-потока
   при немедленной ошибке; пробуждение потокобезопасно. */
void cvn_io_complete(cvn_task *t, int64_t bytes, int32_t code) {
  if (t == NULL)
    return;
  wake_task_io(t, bytes, code);
}

int cvn_worker_id(void) {
  return tls_worker != NULL ? tls_worker->id : -1;
}

static void run_task(cvn_worker *w, cvn_task *t) {
  cvn_fiber *f = NULL;
  if (t == NULL || task_state_acquire(t) == CVN_TASK_DONE)
    return;
  if (g_serial_lane && !t->no_lock && w->id != 0)
    fatal("serial task outside serial lane");
  if (!t->stackless) {
    if (t->fiber == NULL) {
      /* Новая задача: берём фибру из пула и назначаем её задаче. */
      f = fiber_acquire(w);
      f->assigned = t;
      t->fiber = f;
    } else {
      /* Задача была припаркована: фибра уже её и продолжает с места парковки,
         новое назначение выставлять нельзя. */
      f = t->fiber;
    }
  }
  cvn_stats_inc(w->id == 0 ? CVN_ST_TASKS_RUN_SERIAL
                           : CVN_ST_TASKS_RUN_PARALLEL);
  lock_enter();
  if (t->pending)
    fatal("stale pending on resume");
  t->parked = 0;
  t->pending = 0;
  task_state_set(t, CVN_TASK_RUNNING);
  t->worker_id = w->id;
  lock_leave();
  tls_task = t;
  cvn_panic_top_restore(t->panic_top);
  cvn_stats_inc(CVN_ST_CONTEXT_SWITCHES);
  {
    /* Куда finish_current отметит завершение. Указатель ставится на каждый
       запуск задачи и восстанавливается при возврате: пока задача припаркована,
       на этом же потоке успевают отработать другие задачи. */
    int *saved_completed = tls_completed;
    if (t->stackless) {
      /* Задача, которая не паркуется: обычный вызов на стеке воркера. */
      int completed = 0;
      tls_completed = &completed;
      task_trampoline_body(t, &completed);
    } else {
      tls_completed = &f->completed;
      tls_fiber = f;
#ifdef _WIN32
      SwitchToFiber(f->handle);
#else
      swapcontext(&w->sched_ctx, &f->ctx);
#endif
      tls_fiber = NULL;
    }
    tls_completed = saved_completed;
  }
  tls_task = NULL;
  /* Задача вернула управление: с этой точки она больше не исполняется, и
     только теперь её можно считать припаркованной. Если разбудили раньше —
     pending поднят, и очередь пополняем здесь. Именно этого окна не хватало
     прежней заплатке «если READY и не в очереди — поставить»: она читала
     состояние без лока и при гонке ставила задачу в очередь дважды. */
  lock_enter();
  if (task_state(t) == CVN_TASK_DONE) {
    cvn_fiber *dead = t->fiber;
    t->fiber = NULL;
    lock_leave();
    if (dead != NULL)
      fiber_release(w, dead);
    /* Исполнитель больше не трогает запись: снимаем его ссылку последней. */
    task_release_ref(t);
    return;
  }
  t->parked = 1;
  if (t->pending) {
    t->pending = 0;
    task_state_publish(t, CVN_TASK_READY);
    enqueue_ready_locked(t);
  }
  lock_leave();
}

static void worker_loop(cvn_worker *w) {
  tls_worker = w;
  for (;;) {
    cvn_task *t;
    lock_enter();
    if (g_stop) {
      lock_leave();
      break;
    }
    t = pop_locked(w);
    if (t == NULL) {
      /* Работы нет: паркуемся до пробуждения или до страховочного таймаута.
         Таймаут нужен не для «опроса», а чтобы ошибка в пробуждениях не
         превратилась в вечный сон: 5000 мс — это 0.2 пробуждения в секунду
         против прежних ста. Любое пробуждение без работы считается фоном. */
      w->sleeping = 1;
      g_sleeping++;
      while (t == NULL && !g_stop) {
        cond_wait(w, CVN_IDLE_WAIT_MS);
        if (g_stop)
          break;
        t = pop_locked(w);
        if (t == NULL)
          cvn_stats_inc(CVN_ST_IDLE_WAKES);
      }
      g_sleeping--;
      w->sleeping = 0;
      if (t == NULL) {
        lock_leave();
        continue; /* g_stop выставлен — выйдем на следующей итерации */
      }
    }
    if (t->home < 0)
      t->home = w->id;
    lock_leave();
    run_task(w, t);
    if (w->id == 0 && g_root != NULL &&
        task_state_acquire(g_root) == CVN_TASK_DONE) {
      lock_enter();
      g_stop = 1;
      {
        int i;
        for (i = 0; i < g_worker_count; i++)
          cond_wake_all(&g_workers[i]);
      }
      lock_leave();
      break;
    }
  }
}

/* ---------------------------------------------------------------- поток --- */

#ifdef _WIN32
static DWORD WINAPI worker_thread_proc(LPVOID p) {
  cvn_worker *w = (cvn_worker *)p;
  tls_worker = w;
  w->sched_handle = ConvertThreadToFiberEx(NULL, FIBER_FLAG_FLOAT_SWITCH);
  if (w->sched_handle == NULL)
    fatal("ConvertThreadToFiberEx failed");
  w->sched = (cvn_fiber *)calloc(1, sizeof *w->sched);
  if (w->sched == NULL)
    fatal("sched fiber allocation failed");
  w->sched->handle = w->sched_handle;
  worker_loop(w);
  ConvertFiberToThread();
  return 0;
}
#else
static void *worker_thread_proc(void *p) {
  cvn_worker *w = (cvn_worker *)p;
  tls_worker = w;
  w->sched = (cvn_fiber *)calloc(1, sizeof *w->sched);
  if (w->sched == NULL)
    fatal("sched allocation failed");
  worker_loop(w);
  return NULL;
}
#endif

static void workers_start(int count, int stack_kb) {
  int i;
  g_worker_count = count;
  g_stack_kb = stack_kb > 0 ? stack_kb : CVN_DEFAULT_STACK_KB;
  g_workers = (cvn_worker *)calloc((size_t)count, sizeof *g_workers);
  if (g_workers == NULL)
    fatal("workers allocation failed");
  for (i = 0; i < count; i++) {
    g_workers[i].id = i;
    cond_init(&g_workers[i]);
  }
#ifdef _WIN32
  {
    cvn_worker *w = &g_workers[0];
    w->sched_handle = ConvertThreadToFiberEx(NULL, FIBER_FLAG_FLOAT_SWITCH);
    if (w->sched_handle == NULL)
      fatal("main ConvertThreadToFiberEx failed");
    w->sched = (cvn_fiber *)calloc(1, sizeof *w->sched);
    if (w->sched == NULL)
      fatal("main sched allocation failed");
    w->sched->handle = w->sched_handle;
  }
#endif
  for (i = 1; i < count; i++) {
#ifdef _WIN32
    g_workers[i].thread = CreateThread(NULL, 0, worker_thread_proc,
                                       &g_workers[i], 0, NULL);
    if (g_workers[i].thread == NULL)
      fatal("worker thread failed");
#else
    if (pthread_create(&g_workers[i].thread, NULL, worker_thread_proc,
                       &g_workers[i]) != 0)
      fatal("worker thread failed");
#endif
  }
}

/* ---------------------------------------------------------------- root ----- */

typedef struct {
  cvn_main_fn fn;
} cvn_root_env;

static void root_entry(void *p) {
  cvn_root_env *e = (cvn_root_env *)p;
  cvn_error err = e->fn();
  cvn_task_finish_current(&err, (int64_t)sizeof err);
}

cvn_error cvn_exec_run_mode(cvn_threads_mode mode, cvn_main_fn fn, int workers,
                            int stack_kb) {
  cvn_root_env *re;
  cvn_task *root;
  cvn_error result;
  int i;

  if (mode == CVN_THREADS_RAW)
    fatal("threads mode raw not implemented");
  if (mode == CVN_THREADS_OFF)
    return fn();
  g_serial_lane = (mode == CVN_THREADS_FIBER_SYNC) ? 1 : 0;

  if (workers <= 0) {
#ifdef _WIN32
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    workers = (int)si.dwNumberOfProcessors;
#else
    workers = (int)sysconf(_SC_NPROCESSORS_ONLN);
#endif
    if (workers < 1)
      workers = 1;
  }
  if (workers > CVN_MAX_WORKERS)
    workers = CVN_MAX_WORKERS;

  lock_init();
  cvn_stats_init();
  g_stop = 0;
  g_sleeping = 0;
  g_wake_cursor = 0;
  g_ready_head = NULL;
  g_ready_tail = NULL;
  g_all_tasks = NULL;
  g_root = NULL;
  g_timer_count = 0;
  g_cmd_head = NULL;
  g_cmd_tail = NULL;
  g_cmd_freelist = NULL;

  /* Ресурсы loop'а (epoll/eventfd/IOCP/хеш fd) готовятся до старта воркеров:
     иначе первый же припарковавшийся воркер поставил бы команду в loop, у
     которого ещё нет ни epoll'а, ни wake-fd. Сам поток loop'а стартует после
     воркеров, как и раньше. */
  loop_prepare();
  workers_start(workers, stack_kb);
  loop_start_thread();

  re = (cvn_root_env *)calloc(1, sizeof *re);
  if (re == NULL)
    fatal("root env allocation failed");
  re->fn = fn;
  root = task_alloc(root_entry, re, (int64_t)sizeof *re,
                    (int64_t)sizeof(cvn_error), 0,
                    CVN_RESULT_OPAQUE_KIND, 0, 0);
  free(re);
  root->home = 0;
  root->worker_id = 0;
  lock_enter();
  root->all_next = g_all_tasks;
  g_all_tasks = root;
  g_root = root;
  enqueue_local_locked(&g_workers[0], root);
  lock_leave();

  worker_loop(&g_workers[0]);

  lock_enter();
  g_stop = 1;
  for (i = 0; i < g_worker_count; i++)
    cond_wake_all(&g_workers[i]);
  lock_leave();

  /* Сначала гасим асинхронный I/O: незавершённые операции отменяются и
     публикуются в loop, пока он ещё жив. */
  if (g_io_shutdown_hook != NULL)
    g_io_shutdown_hook();
  loop_shutdown();

#ifdef _WIN32
  for (i = 1; i < g_worker_count; i++) {
    if (g_workers[i].thread != NULL) {
      WaitForSingleObject(g_workers[i].thread, INFINITE);
      CloseHandle(g_workers[i].thread);
    }
  }
#else
  for (i = 1; i < g_worker_count; i++)
    pthread_join(g_workers[i].thread, NULL);
#endif

  result = *(cvn_error *)root->result;
  /* У корня была вторая ссылка — водителя: её снимаем после чтения результата,
     иначе запись освободилась бы сразу после DONE. */
  task_release_ref(root);
  root = NULL;
  g_root = NULL;

  /* Сначала пулы фибр, потом записи задач: у живых задач фибры ещё заняты. */
  for (i = 0; i < g_worker_count; i++)
    fiber_pool_drain(&g_workers[i]);

  /* Освобождение записей задач и фибр (MVP: только на shutdown). */
  {
    cvn_task *t = g_all_tasks;
    while (t != NULL) {
      cvn_task *next = t->all_next;
      task_destroy(t);
      t = next;
    }
  }
  free(g_timers);
  g_timers = NULL;

#ifdef _WIN32
  if (g_workers[0].sched != NULL)
    free(g_workers[0].sched);
  ConvertFiberToThread();
  DeleteCriticalSection(&g_lock);
#else
  if (g_workers[0].sched != NULL)
    free(g_workers[0].sched);
  pthread_mutex_destroy(&g_lock);
#endif
  cvn_stats_print(stderr, g_worker_count, g_stack_kb);

  free(g_workers);
  g_workers = NULL;
  g_worker_count = 0;
  tls_worker = NULL;
  tls_task = NULL;
  return result;
}

/* Legacy-вход: параллельное исполнение без serial-lane (C-юниты). */
cvn_error cvn_exec_run(cvn_main_fn fn, int workers, int stack_kb) {
  return cvn_exec_run_mode(CVN_THREADS_TASKS, fn, workers, stack_kb);
}
