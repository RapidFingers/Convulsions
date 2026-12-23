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
#include "cvnrt_report.h"
#include "cvnrt_stats.h"
#include "cvnrt_thread_tls.h"

#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <malloc.h>
#include "cvnrt_async.h"
#include "cvnrt_afd.h"
#else
#include <pthread.h>
#include <semaphore.h>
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

#define CVN_CACHELINE 64
#if defined(_MSC_VER)
#define CVN_ALIGNAS(n) __declspec(align(n))
#else
#define CVN_ALIGNAS(n) _Alignas(n)
#endif
#ifdef _WIN32
static void *cvn_aligned_alloc(size_t n) {
  return _aligned_malloc(n, CVN_CACHELINE);
}
static void cvn_aligned_free(void *p) { _aligned_free(p); }
#else
static void *cvn_aligned_alloc(size_t n) {
  void *p = NULL;
  if (posix_memalign(&p, CVN_CACHELINE, n) != 0)
    return NULL;
  return p;
}
static void cvn_aligned_free(void *p) { free(p); }
#endif

#if !defined(_WIN32) && defined(__x86_64__) && \
    (defined(__GNUC__) || defined(__clang__))
#define CVN_ASM_SWITCH 1
extern void cvn_asm_switch(void **save_sp, void *new_sp);
__asm__(
    ".text\n"
    ".globl cvn_asm_switch\n"
    ".type cvn_asm_switch,@function\n"
    "cvn_asm_switch:\n"
    "  pushq %rbp\n"
    "  pushq %rbx\n"
    "  pushq %r12\n"
    "  pushq %r13\n"
    "  pushq %r14\n"
    "  pushq %r15\n"
    "  movq %rsp, (%rdi)\n"
    "  movq %rsi, %rsp\n"
    "  popq %r15\n"
    "  popq %r14\n"
    "  popq %r13\n"
    "  popq %r12\n"
    "  popq %rbx\n"
    "  popq %rbp\n"
    "  ret\n"
    ".size cvn_asm_switch, .-cvn_asm_switch\n");
#endif

static int g_fiber_context_asm = 0;
static int g_fiber_context_set = 0;

void cvn_exec_set_context_mode(int use_asm) {
  g_fiber_context_set = 1;
  g_fiber_context_asm = use_asm ? 1 : 0;
}

#define CVN_MAX_WORKERS 64
#define CVN_MAX_LOOP_THREADS 16
/* Страховочный таймаут простоя воркера. Не опрос: в норме воркер спит до
   пробуждения от постановки задачи. */
#define CVN_IDLE_WAIT_MS 5000
/* Короткий опрос очередей перед сном: всплеск постановок не должен каждый раз
   будить воркер через семафор/событие. Ограничен по итерациям, поэтому простой
   остаётся «0 CPU». */
#define CVN_SLEEP_SPIN 64
#define CVN_LOCAL_RING 1024
#define CVN_DEFAULT_STACK_KB 256

static inline void cpu_relax(void) {
#ifdef _WIN32
  YieldProcessor();
#elif defined(__x86_64__) || defined(__i386__)
  __asm__ __volatile__("pause" ::: "memory");
#else
  atomic_signal_fence(memory_order_seq_cst);
#endif
}

typedef enum {
  CVN_TASK_READY = 0,
  CVN_TASK_RUNNING,
  CVN_TASK_WAITING,
  CVN_TASK_DONE
} cvn_task_state;

/* На чём задача припаркована (для дампа фибр и поля fibers отчёта). */
typedef enum {
  CVN_WAIT_NONE = 0,
  CVN_WAIT_AWAIT,
  CVN_WAIT_YIELD,
  CVN_WAIT_CHANNEL,
  CVN_WAIT_EVENT,
  CVN_WAIT_SLEEP,
  CVN_WAIT_FD,
  CVN_WAIT_IO
} cvn_wait_kind;

static const char *wait_kind_name(int k) {
  switch (k) {
    case CVN_WAIT_AWAIT:
      return "await";
    case CVN_WAIT_YIELD:
      return "yield";
    case CVN_WAIT_CHANNEL:
      return "channel";
    case CVN_WAIT_EVENT:
      return "event";
    case CVN_WAIT_SLEEP:
      return "sleep";
    case CVN_WAIT_FD:
      return "fd";
    case CVN_WAIT_IO:
      return "io";
    default:
      return NULL;
  }
}

typedef struct cvn_worker cvn_worker;
typedef struct cvn_fiber cvn_fiber;

struct cvn_task {
  cvn_task_fn fn;
  void *env;
  int64_t env_size;
  void *result;
  int64_t result_size;
  int32_t result_kind;
  int32_t panic_code;
  int worker_id; /* диагностика для отладчика; логика его не читает */
  int home;
  int no_lock;
  /* Домен-пул задачи (этап 7). Инвариант: задача исполняется только воркером
     своего пула, иначе run_task убивает процесс. */
  int pool;
  /* 1 — задача исполняется прямым вызовом на стеке воркера, без фибры.
     Допустимо только для калибра, про который доказано, что он не паркуется. */
  int stackless;
  int io_ready;
  void *panic_top; /* cvn_panic_frame текущей фибры */
  int64_t io_bytes;
  int32_t io_code;
  uint32_t io_events;
  /* Состояние и ссылки читаются без лока и правятся разными потоками;
     выносим их на отдельную кэш-линию от полей дека и пробуждения. */
  CVN_ALIGNAS(64) _Atomic int state;
  atomic_flag lock;
  /* Ссылки: исполнитель + хендл (если задача не отсоединена). Запись живёт до
     последней ссылки — иначе исполнитель и ожидающий гонялись бы за free. */
  _Atomic int refs;
  int queued;
  /* Протокол парковки (см. wake_parked_locked):
     parked  — задача уже переключилась к планировщику и не исполняется;
     pending — её разбудили до переключения, планировщик поставит в очередь. */
  int parked;
  int pending;
  int detached;
  int32_t inline_bytes; /* env+result встроены в запись (тогда > 0) */
  CVN_ALIGNAS(64) cvn_task *next;
  cvn_task *prev; /* двусвязный локальный дек: вор берёт с хвоста */
  CVN_ALIGNAS(64) cvn_task *waiters;
  cvn_task *wait_next;
  cvn_task *wait_prev; /* двусвязный список событий для O(1) снятия по таймауту */
  cvn_task *fd_next;   /* список ждущих одного POSIX fd (владелец — loop) */
  uint64_t timer_seq;  /* поколение таймера event_wait_timeout для отмены */
  CVN_ALIGNAS(64) cvn_fiber *fiber;
  /* Windows: узел AFD-опроса встроен в задачу. Ожидание fd у задачи всегда
     одно, поэтому узел переиспользуется без аллокаций. */
#ifdef _WIN32
  CVN_ALIGNAS(64) cvn_afd_poll afd;
#endif
  /* Дамп фибр (watchdog, поле fibers отчёта): последняя метка cvn_task_mark,
     причина парковки и связи реестра живых задач. */
  _Atomic(const char *) mark;
  int wait_kind;
  cvn_task *reg_next;
  cvn_task *reg_prev;
  unsigned char inline_data[];
};

struct cvn_fiber {
#ifdef _WIN32
  LPVOID handle;
#else
  ucontext_t ctx;
  void *map_base; /* начало mmap, включая guard-страницу снизу */
  size_t map_len; /* размер mmap: stack + страница */
  void *stack_base; /* начало стека без guard-страницы */
  size_t stack_len;
  void *asm_sp;      /* сохранённый rsp рукописного переключателя */
  uintptr_t saved_sp; /* rsp фибры в момент парковки (для madvise) */
#endif
  /* Цикл фибры: пока задача жива, фибра занята ею; после завершения задачи
     фибра возвращается в пул воркера и ждёт следующего назначения. */
  cvn_task *assigned;
  cvn_fiber *next; /* список свободных фибр воркера */
  /* Признак «задача завершилась» живёт в фибре, а не в записи задачи: к
     моменту, когда кадры задачи разматываются, ожидающий мог уже освободить
     запись, и читать t->state здесь нельзя. */
  int completed;
  int id; /* идентификатор фибры (для атрибуции аллокаций byFiber) */
};

static _Atomic int g_fiber_seq = 1;

struct cvn_worker {
  int id;
  volatile int pool;  /* индекс в g_pools: домен, в котором исполняется воркер */
  cvn_fiber *sched;
  CVN_ALIGNAS(64) atomic_flag deck_lock;
  cvn_task *local_head;
  cvn_task *local_tail;
  cvn_task *runnext;  /* слот «следующая своя задача»: пинг-понг без хопа */
  CVN_ALIGNAS(64) _Atomic size_t ring_top;
  _Atomic size_t ring_bottom;
  cvn_task **ring_buf;
  cvn_task *task_freelist; /* записей задач: переиспользование без calloc */
  int task_free_count;
  cvn_fiber *free_fibers; /* пул фибр: создание фибры ушло из горячего пути */
  int free_count;
  _Atomic int sleeping; /* воркер ждёт работу на своём событии/семафоре */
  /* Watchdog (debug): когда воркер начал текущий заход в run_task и где задача
     сейчас находится. Поля принадлежат воркеру, а не записи задачи: watchdog
     читает их из другого потока и не должен разыменовывать запись, которую
     может освободить refcount. */
  CVN_ALIGNAS(64) _Atomic int64_t busy_since;
  _Atomic int64_t busy_reported;
  _Atomic(const char *) busy_mark;
  /* Прореживание семплирующего профайлера: владелец — поток воркера. */
  unsigned sample_gate;
#ifdef _WIN32
  CVN_ALIGNAS(64) LPVOID sched_handle;
  HANDLE wake_event;
  HANDLE thread;
#else
  CVN_ALIGNAS(64) sem_t wake_sem;
  pthread_t thread;
  ucontext_t sched_ctx;
  void *sched_sp;
#endif
};

#define CVN_TASK_FREELIST_MAX 256
#define CVN_TASK_BLOCK_SIZE                                                   \
  ((sizeof(cvn_task) + CVN_TASK_INLINE_MAX + (CVN_CACHELINE - 1)) &          \
   ~(size_t)(CVN_CACHELINE - 1))

/* Домен-пул: именованный набор воркеров со своей очередью и своим serial
   lane. Лейн — первый воркер пула: impure-задачи пула пиннятся на него, он не
   берёт очередь пула и не крадёт (если в пуле больше одного воркера). */
typedef struct cvn_pool {
  const char *name;
  int id;
  int first;   /* первый worker id */
  int size;
  int lane;    /* worker id лейна */
  atomic_flag lock;
  cvn_task *ready_head;
  cvn_task *ready_tail;
  _Atomic int sleeping;   /* сколько воркеров пула спит в ожидании работы */
  _Atomic int wake_cursor;
  _Atomic int depth;      /* задачи пула: поставленные в очередь + исполняющиеся */
} cvn_pool;

/* ------------------------------------------------------- ожидание воркера --- */

#ifdef _WIN32
static int worker_wait_init(cvn_worker *w) {
  w->wake_event = CreateEventW(NULL, FALSE, FALSE, NULL);
  return w->wake_event != NULL;
}
static void worker_wait_destroy(cvn_worker *w) {
  if (w->wake_event != NULL) {
    CloseHandle(w->wake_event);
    w->wake_event = NULL;
  }
}
static int worker_wait_idle(cvn_worker *w, int ms) {
  DWORD r = WaitForSingleObject(w->wake_event, (DWORD)ms);
  return r == WAIT_OBJECT_0;
}
static void worker_wakeup(cvn_worker *w) {
  if (w->wake_event != NULL)
    SetEvent(w->wake_event);
}
#else
static int worker_wait_init(cvn_worker *w) {
  return sem_init(&w->wake_sem, 0, 0) == 0;
}
static void worker_wait_destroy(cvn_worker *w) {
  sem_destroy(&w->wake_sem);
}
static int worker_wait_idle(cvn_worker *w, int ms) {
  struct timespec ts;
  int rc;
  clock_gettime(CLOCK_REALTIME, &ts);
  ts.tv_sec += ms / 1000;
  ts.tv_nsec += (long)(ms % 1000) * 1000000L;
  if (ts.tv_nsec >= 1000000000L) {
    ts.tv_sec++;
    ts.tv_nsec -= 1000000000L;
  }
  while ((rc = sem_timedwait(&w->wake_sem, &ts)) == -1 && errno == EINTR) {
  }
  return rc == 0;
}
static void worker_wakeup(cvn_worker *w) { (void)sem_post(&w->wake_sem); }
#endif

/* Потоковое состояние исполнителя. На POSIX — _Thread_local-структура, на
   Windows — блок в TLS-слое (cvnrt_thread_tls.c), чтобы не тянуть emutls/libwinpthread. */
typedef struct cvn_fiber_tls {
  cvn_worker *worker;
  cvn_task *task;
  /* Текущая фибра потока. Нужна отдельно от task: в цикле фибры между
     задачами текущей задачи нет, а переключаться к планировщику надо. */
  cvn_fiber *fiber;
  /* Куда отметить завершение текущей задачи (поле фибры либо локальная
     переменная run_task для задачи без стека). */
  int *completed;
} cvn_fiber_tls;

static cvn_fiber_tls *fiber_tls(void) {
#ifdef _WIN32
  return (cvn_fiber_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_FIBER,
                                        sizeof(cvn_fiber_tls));
#else
  static _Thread_local cvn_fiber_tls t;
  return &t;
#endif
}

static cvn_worker *g_workers = NULL;
static int g_worker_count = 0;
static _Atomic int g_stop = 0;
static int g_serial_lane = 0;
static int g_stealing_lanes = 0;
static int g_loop_workers = 1;
static int g_stack_kb = CVN_DEFAULT_STACK_KB;
static cvn_pool *g_pools = NULL;
static int g_pool_count = 0;
#define CVN_MAX_POOLS 128
static int g_family_count[CVN_MAX_POOLS];
static _Atomic unsigned g_pool_pick_cursor = 0;
/* Живые записи задач: растёт в task_alloc, убывает в task_destroy. */
static _Atomic int g_live_tasks = 0;
static cvn_task *g_root = NULL;
/* Реестр живых задач для дампа фибр (watchdog / fibers отчёта). */
static cvn_task *g_task_reg = NULL;
static atomic_flag g_task_reg_lock = ATOMIC_FLAG_INIT;

/* Барьер stop-the-world для консистентного снимка памяти (CVN_SNAPSHOT_ENABLE).
   Запросчик выставляет g_barrier_req, будит воркеров и ждёт, пока каждый
   незапросивший воркер отметится в g_barrier_ack. Воркер проходит точку
   безопасности на верху worker_loop (между задачами); задача, занятая долгим
   счётом без парковки, барьер не пропускает — запрос истекает по таймауту, и
   снимок честно помечается consistent=false. */
static _Atomic int g_barrier_req = 0;
static _Atomic int g_barrier_ack = 0;
static _Atomic int g_barrier_active = 0;
/* Время в мкс от начала отсчёта now_us(): 64 бита, чтобы не переполнять
   int на монотонных часах с большим аптаймом. */
static _Atomic long long g_barrier_start_us = 0;
static _Atomic long long g_barrier_last_us = 0;

int cvn_rt_os_threads_live(void);
static int64_t now_us(void);

static int barrier_self_worker(void) {
  cvn_worker *self = fiber_tls()->worker;
  int i;
  if (self == NULL || g_workers == NULL)
    return 0;
  for (i = 0; i < g_worker_count; i++)
    if (&g_workers[i] == self)
      return 1;
  return 0;
}

static void worker_barrier_park(cvn_worker *w) {
  atomic_fetch_add_explicit(&g_barrier_ack, 1, memory_order_acq_rel);
  while (atomic_load_explicit(&g_barrier_req, memory_order_acquire) != 0)
    (void)worker_wait_idle(w, 1);
  atomic_fetch_sub_explicit(&g_barrier_ack, 1, memory_order_acq_rel);
}

int cvn_rt_barrier_begin(int timeout_ms) {
  int self_worker;
  int target;
  int i;
  long long t0;
  if (timeout_ms <= 0)
    timeout_ms = 50;
  if (atomic_exchange_explicit(&g_barrier_active, 1, memory_order_acq_rel) != 0)
    return 0;
  atomic_store_explicit(&g_barrier_last_us, 0, memory_order_relaxed);
  /* Пользовательские OS-потоки мимо исполнителя барьер не остановит. */
  if (cvn_rt_os_threads_live() > 0 || g_worker_count <= 0) {
    if (cvn_rt_os_threads_live() == 0 && g_worker_count <= 0)
      return 1;
    atomic_store_explicit(&g_barrier_active, 0, memory_order_release);
    return 0;
  }
  self_worker = barrier_self_worker();
  target = g_worker_count - (self_worker ? 1 : 0);
  t0 = (long long)now_us();
  atomic_store_explicit(&g_barrier_start_us, t0, memory_order_relaxed);
  atomic_store_explicit(&g_barrier_ack, 0, memory_order_relaxed);
  atomic_store_explicit(&g_barrier_req, 1, memory_order_release);
  for (i = 0; i < g_worker_count; i++)
    worker_wakeup(&g_workers[i]);
  for (;;) {
    if (atomic_load_explicit(&g_barrier_ack, memory_order_acquire) >= target)
      return 1;
    if ((long long)now_us() - t0 >= (long long)timeout_ms * 1000)
      break;
#ifdef _WIN32
    SwitchToThread();
#else
    sched_yield();
#endif
  }
  /* Таймаут: снимаем запрос, чтобы уже остановленные воркеры вернулись. */
  atomic_store_explicit(&g_barrier_req, 0, memory_order_release);
  for (i = 0; i < g_worker_count; i++)
    worker_wakeup(&g_workers[i]);
  for (i = 0; i < 100000; i++) {
    if (atomic_load_explicit(&g_barrier_ack, memory_order_acquire) <= 0)
      break;
#ifdef _WIN32
    SwitchToThread();
#else
    sched_yield();
#endif
  }
  atomic_store_explicit(&g_barrier_last_us,
                        (long long)now_us() - t0, memory_order_relaxed);
  atomic_store_explicit(&g_barrier_active, 0, memory_order_release);
  return 0;
}

void cvn_rt_barrier_end(void) {
  int i;
  if (atomic_exchange_explicit(&g_barrier_active, 0, memory_order_acq_rel) == 0)
    return;
  if (g_worker_count > 0) {
    atomic_store_explicit(&g_barrier_req, 0, memory_order_release);
    for (i = 0; i < g_worker_count; i++)
      worker_wakeup(&g_workers[i]);
    for (i = 0; i < 100000; i++) {
      if (atomic_load_explicit(&g_barrier_ack, memory_order_acquire) <= 0)
        break;
#ifdef _WIN32
      SwitchToThread();
#else
      sched_yield();
#endif
    }
  }
  atomic_store_explicit(
      &g_barrier_last_us,
      (long long)now_us() -
          atomic_load_explicit(&g_barrier_start_us, memory_order_relaxed),
      memory_order_relaxed);
}

int cvn_rt_barrier_last_pause_us(void) {
  long long v = atomic_load_explicit(&g_barrier_last_us, memory_order_relaxed);
  return v > 2147483647LL ? 2147483647 : (int)v;
}

/* Длительность текущей удерживаемой паузы в мкс (0, если барьер не удержан):
   используется при сериализации снимка, пока барьер ещё держится. */
int cvn_rt_barrier_elapsed_us(void) {
  long long start;
  long long dt;
  if (atomic_load_explicit(&g_barrier_active, memory_order_acquire) == 0)
    return 0;
  start = atomic_load_explicit(&g_barrier_start_us, memory_order_relaxed);
  if (start <= 0)
    return 0;
  dt = (long long)now_us() - start;
  if (dt < 0)
    dt = 0;
  return dt > 2147483647LL ? 2147483647 : (int)dt;
}

static void task_register(cvn_task *t) {
  while (atomic_flag_test_and_set_explicit(&g_task_reg_lock,
                                           memory_order_acquire)) {
  }
  t->reg_prev = NULL;
  t->reg_next = g_task_reg;
  if (g_task_reg != NULL)
    g_task_reg->reg_prev = t;
  g_task_reg = t;
  atomic_flag_clear_explicit(&g_task_reg_lock, memory_order_release);
}

static void task_unregister(cvn_task *t) {
  while (atomic_flag_test_and_set_explicit(&g_task_reg_lock,
                                           memory_order_acquire)) {
  }
  if (t->reg_prev != NULL)
    t->reg_prev->reg_next = t->reg_next;
  else if (g_task_reg == t)
    g_task_reg = t->reg_next;
  if (t->reg_next != NULL)
    t->reg_next->reg_prev = t->reg_prev;
  t->reg_next = NULL;
  t->reg_prev = NULL;
  atomic_flag_clear_explicit(&g_task_reg_lock, memory_order_release);
}

static void fatal(const char *msg) {
  cvn_panic_info info;
  fprintf(stderr, "fiber error: %s\n", msg);
  fflush(stderr);
  cvn_panic_get_info(&info);
  (void)cvn_report_write("fatal", 3, msg, info.mark, &info);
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

static void task_enter(cvn_task *t) {
  while (atomic_flag_test_and_set_explicit(&t->lock, memory_order_acquire)) {
  }
}

static void task_leave(cvn_task *t) {
  atomic_flag_clear_explicit(&t->lock, memory_order_release);
}

/* Ссылки на запись задачи: используются таймерами (они переживают парковку). */
static void task_ref(cvn_task *t);
static void task_release_ref(cvn_task *t);

/* Возобновлённую фибру можно переставлять в любую деку только на POSIX:
   ucontext/asm-контекст не привязан к потоку. Windows SwitchToFiber pinned
   к создавшему потоку. */
static int task_can_migrate(cvn_task *t) {
#ifdef _WIN32
  (void)t;
  return 0;
#else
  (void)t;
  return 1;
#endif
}

static cvn_pool *pool_of(int id) {
  if (id < 0 || id >= g_pool_count)
    return NULL;
  return &g_pools[id];
}

static int lane_is_pinned(cvn_worker *w, cvn_pool *p) {
  return g_serial_lane && !g_stealing_lanes && p != NULL &&
         p->size > 1 && w != NULL && w->id == p->lane;
}

void cvn_exec_set_stealing_lanes(int enabled) {
  g_stealing_lanes = enabled ? 1 : 0;
}

void cvn_exec_set_loop_workers(int count) {
  if (count < 1)
    count = 1;
  if (count > CVN_MAX_LOOP_THREADS)
    count = CVN_MAX_LOOP_THREADS;
  g_loop_workers = count;
}

static cvn_pool *task_pool(cvn_task *t) {
  cvn_pool *p = pool_of(t->pool);
  return p != NULL ? p : &g_pools[0];
}

static int worker_pool_of(int worker_id);

static void wake_one_locked(cvn_pool *p);

static void deck_enter(cvn_worker *w) {
  while (atomic_flag_test_and_set_explicit(&w->deck_lock, memory_order_acquire)) {
  }
}

static void deck_leave(cvn_worker *w) {
  atomic_flag_clear_explicit(&w->deck_lock, memory_order_release);
}

/* Lock-free Chase-Lev ring для неначатых stealable-задач (no_lock && !fiber).
   Владелец кладёт в хвост (bottom), забирает с хвоста; воры снимают с головы
   (top). Переполнение уходит в обычный локальный список под deck_lock. */
static int task_ring_eligible(cvn_task *t) {
  return t->no_lock && t->fiber == NULL;
}

static int worker_has_ring_work(cvn_worker *w) {
  return w->ring_buf != NULL &&
         atomic_load_explicit(&w->ring_top, memory_order_relaxed) !=
             atomic_load_explicit(&w->ring_bottom, memory_order_relaxed);
}

static int ring_push(cvn_worker *w, cvn_task *t) {
  size_t b;
  size_t tp;
  if (w->ring_buf == NULL)
    return 0;
  b = atomic_load_explicit(&w->ring_bottom, memory_order_relaxed);
  tp = atomic_load_explicit(&w->ring_top, memory_order_acquire);
  if (b - tp >= CVN_LOCAL_RING)
    return 0;
  t->queued = 1;
  w->ring_buf[b & (CVN_LOCAL_RING - 1)] = t;
  atomic_thread_fence(memory_order_release);
  atomic_store_explicit(&w->ring_bottom, b + 1, memory_order_release);
  return 1;
}

static cvn_task *ring_pop(cvn_worker *w) {
  size_t b;
  size_t tp;
  if (w->ring_buf == NULL)
    return NULL;
  b = atomic_load_explicit(&w->ring_bottom, memory_order_relaxed);
  tp = atomic_load_explicit(&w->ring_top, memory_order_relaxed);
  if (b <= tp)
    return NULL;
  b--;
  atomic_store_explicit(&w->ring_bottom, b, memory_order_relaxed);
  atomic_thread_fence(memory_order_seq_cst);
  tp = atomic_load_explicit(&w->ring_top, memory_order_relaxed);
  if (tp <= b) {
    cvn_task *t = w->ring_buf[b & (CVN_LOCAL_RING - 1)];
    if (tp == b) {
      size_t expected = tp;
      if (!atomic_compare_exchange_strong_explicit(
              &w->ring_top, &expected, tp + 1, memory_order_seq_cst,
              memory_order_relaxed))
        t = NULL;
      atomic_store_explicit(&w->ring_bottom, b + 1, memory_order_relaxed);
    }
    if (t != NULL)
      t->queued = 0;
    return t;
  }
  atomic_store_explicit(&w->ring_bottom, b + 1, memory_order_relaxed);
  return NULL;
}

static cvn_task *ring_steal(cvn_worker *v) {
  size_t tp;
  size_t b;
  cvn_task *t;
  if (v->ring_buf == NULL)
    return NULL;
  tp = atomic_load_explicit(&v->ring_top, memory_order_acquire);
  atomic_thread_fence(memory_order_seq_cst);
  b = atomic_load_explicit(&v->ring_bottom, memory_order_acquire);
  if (tp >= b)
    return NULL;
  t = v->ring_buf[tp & (CVN_LOCAL_RING - 1)];
  if (t == NULL)
    return NULL;
  {
    size_t expected = tp;
    if (!atomic_compare_exchange_strong_explicit(
            &v->ring_top, &expected, tp + 1, memory_order_seq_cst,
            memory_order_relaxed))
      return NULL;
  }
  t->queued = 0;
  return t;
}

static void pool_enter(cvn_pool *p) {
  while (atomic_flag_test_and_set_explicit(&p->lock, memory_order_acquire)) {
  }
}

static void pool_leave(cvn_pool *p) {
  atomic_flag_clear_explicit(&p->lock, memory_order_release);
}

static void enqueue_local_locked(cvn_worker *w, cvn_task *t) {
  cvn_pool *p = pool_of(w->pool);
  int more;
  if (t->queued)
    fatal("double enqueue"); /* та же задача уже в очереди */
  if (w == fiber_tls()->worker && task_ring_eligible(t)) {
    size_t rt = atomic_load_explicit(&w->ring_top, memory_order_relaxed);
    size_t rb = atomic_load_explicit(&w->ring_bottom, memory_order_relaxed);
    if (ring_push(w, t)) {
      more = (rt != rb);
      if (atomic_load_explicit(&w->sleeping, memory_order_acquire))
        worker_wakeup(w);
      else if (p != NULL &&
               atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0 &&
               more)
        wake_one_locked(p);
      return;
    }
  }
  deck_enter(w);
  t->next = NULL;
  t->prev = w->local_tail;
  t->queued = 1;
  if (w->local_tail != NULL)
    w->local_tail->next = t;
  else
    w->local_head = t;
  w->local_tail = t;
  more = t->prev != NULL || worker_has_ring_work(w);
  deck_leave(w);
  if (atomic_load_explicit(&w->sleeping, memory_order_acquire)) {
    worker_wakeup(w);
  } else if (p != NULL &&
             atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0 &&
             more) {
    /* Владелец занят, и в его деке уже не одна задача: разбудим одного
       спящего своего же пула, чтобы он снял работу кражи. Порог в две задачи
       отсекает пробуждения ради задачи, которую владелец всё равно возьмёт
       сразу. */
    wake_one_locked(p);
  }
}

/* Будит одного спящего воркера пула. Курсор по кругу не даёт одному воркеру
   принимать всю работу. Если спящих нет, будить некого: занятый воркер сам
   найдёт задачу, когда вернётся в цикл. */
static void wake_one_locked(cvn_pool *p) {
  int i;
  int start;
  if (p == NULL ||
      atomic_load_explicit(&p->sleeping, memory_order_relaxed) <= 0)
    return;
  start = atomic_load_explicit(&p->wake_cursor, memory_order_relaxed);
  for (i = 0; i < p->size; i++) {
    int off = (start + i) % p->size;
    int id = p->first + off;
    /* Лейн пула в serial-режиме не берёт общую очередь пула и не крадёт её,
       поэтому будить его «за компанию» нельзя: задача из очереди осталась бы
       лежать. Остальные воркеры пула или работают (и сами заберут работу),
       или спят — и тогда их и разбудим. */
    if (lane_is_pinned(&g_workers[id], p))
      continue;
    if (atomic_load_explicit(&g_workers[id].sleeping,
                             memory_order_acquire)) {
      atomic_store_explicit(&p->wake_cursor, (off + 1) % p->size,
                            memory_order_relaxed);
      worker_wakeup(&g_workers[id]);
      return;
    }
  }
}

static void enqueue_pool_locked(cvn_pool *p, cvn_task *t) {
  if (t->queued)
    fatal("double enqueue");
  t->next = NULL;
  t->queued = 1;
  pool_enter(p);
  if (p->ready_tail != NULL)
    p->ready_tail->next = t;
  else
    p->ready_head = t;
  p->ready_tail = t;
  pool_leave(p);
  wake_one_locked(p);
}

/* Единственная точка постановки задачи в очередь. Инвариант — задача готова к
   исполнению: ставить в очередь исполняющуюся задачу нельзя, иначе (при краже
   работы на этапе 5) она будет исполнена дважды. Именно эту гонку в этапе 0
   приходилось глушить заплаткой в хвосте run_task. */
static void enqueue_ready_locked(cvn_task *t) {
  cvn_worker *cw = fiber_tls()->worker;
  cvn_pool *p = task_pool(t);
  int target;
  if (task_state(t) != CVN_TASK_READY)
    fatal("enqueue non-ready task");
  target = (t->home >= 0 && t->home < g_worker_count) ? t->home : -1;
  /* Свой слот «следующая задача» — только для задачи без фибры: начатая
     задача привязана к потоку владельца фибры, а слот принадлежит текущему
     воркеру. Пинг-понг spawn+await перестаёт быть межворкерным хопом.
     Слот забирает цикл воркера сразу после того, как родитель припарковался,
     поэтому межпоточного пробуждения нет. */
  if (cw != NULL && t->pool == cw->pool &&
      (t->fiber == NULL || task_can_migrate(t))) {
    int keep = 0;
    int more = 0;
    int pushed = 0;
    deck_enter(cw);
    if (target == cw->id) {
      /* Своя задача (или уже привязанная к этому воркеру) — всегда себе. */
      keep = 1;
    } else if (target < 0) {
      /* Параллельный ребёнок своего домена: у непустого воркера копим его у
         себя, работу снимут кражи. У лейна пула — только если у него пусто и
         слот, и дек: иначе второй и следующий дети вставали бы в дек лейна и
         исполнялись последовательно, лишая `spawn × N` параллельности.
         Исключение для лейна осознанное: первый ребёнок исполняется на лейне,
         и именно это делает spawn+await из main дешёвым (см. FIBER-PLAN §5). */
      keep = (cw->id != p->lane) ||
             (cw->runnext == NULL && cw->local_head == NULL);
    }
    if (keep) {
      if (t->queued)
        fatal("double enqueue");
      if (cw->runnext == NULL) {
        t->queued = 1;
        cw->runnext = t;
        deck_leave(cw);
        return;
      }
      if (task_ring_eligible(t)) {
        size_t rt = atomic_load_explicit(&cw->ring_top, memory_order_relaxed);
        size_t rb = atomic_load_explicit(&cw->ring_bottom, memory_order_relaxed);
        if (ring_push(cw, t)) {
          more = (rt != rb);
          pushed = 1;
        }
      }
      if (!pushed) {
        t->next = NULL;
        t->prev = cw->local_tail;
        t->queued = 1;
        if (cw->local_tail != NULL)
          cw->local_tail->next = t;
        else
          cw->local_head = t;
        cw->local_tail = t;
        more = t->prev != NULL || worker_has_ring_work(cw);
        pushed = 1;
      }
    }
    deck_leave(cw);
    if (pushed) {
      if (atomic_load_explicit(&cw->sleeping, memory_order_acquire))
        worker_wakeup(cw);
      else if (p != NULL &&
               atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0 &&
               more)
        wake_one_locked(p);
      return;
    }
  }
  /* Задача обязана попасть в очередь своего домена: воркер чужого пула её не
     возьмёт (run_task проверит инвариант). home из другого пула — признак
     ошибки, поэтому такой home игнорируем и кладём задачу в очередь пула. */
  if (target >= 0 && g_workers[target].pool == t->pool)
    enqueue_local_locked(&g_workers[target], t);
  else
    enqueue_pool_locked(p, t);
}

/* Быстрая постановка в собственную деку воркера без g_lock. Возвращает 1,
   если задача поставлена; иначе 0 — вызывающий берёт g_lock и идёт общим
   путём. Пробуждение спящих (если в деке уже была задача) — редкий путь под
   g_lock. */
static int try_enqueue_ready_fast(cvn_task *t) {
  cvn_worker *cw = fiber_tls()->worker;
  cvn_pool *p;
  int target;
  int keep = 0;
  int more = 0;
  if (cw == NULL || t->pool != cw->pool ||
      (t->fiber != NULL && !task_can_migrate(t)))
    return 0;
  if (task_state(t) != CVN_TASK_READY)
    fatal("enqueue non-ready task");
  p = task_pool(t);
  target = (t->home >= 0 && t->home < g_worker_count) ? t->home : -1;
  if (target >= 0 && target != cw->id)
    return 0;
  deck_enter(cw);
  if (target == cw->id)
    keep = 1;
  else
    keep = (cw->id != p->lane) ||
           (cw->runnext == NULL && cw->local_head == NULL);
  if (!keep) {
    deck_leave(cw);
    return 0;
  }
  if (t->queued)
    fatal("double enqueue");
  if (cw->runnext == NULL) {
    t->queued = 1;
    cw->runnext = t;
    deck_leave(cw);
    return 1;
  }
  if (task_ring_eligible(t)) {
    size_t rt = atomic_load_explicit(&cw->ring_top, memory_order_relaxed);
    size_t rb = atomic_load_explicit(&cw->ring_bottom, memory_order_relaxed);
    if (ring_push(cw, t)) {
      more = (rt != rb);
      deck_leave(cw);
      if (more && p != NULL &&
          atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0)
        wake_one_locked(p);
      return 1;
    }
  }
  t->next = NULL;
  t->prev = cw->local_tail;
  t->queued = 1;
  if (cw->local_tail != NULL)
    cw->local_tail->next = t;
  else
    cw->local_head = t;
  cw->local_tail = t;
  more = t->prev != NULL || worker_has_ring_work(cw);
  deck_leave(cw);
  if (more && p != NULL &&
      atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0)
    wake_one_locked(p);
  return 1;
}

/* Быстрая постановка в общую очередь пула под собственным локом пула.
   Возвращает 1, если задача поставлена (путь точно ведёт в очередь пула);
   0 — значит нужен адресный воркер или сложный случай, идём под g_lock. */
static int try_enqueue_pool_fast(cvn_task *t) {
  cvn_pool *p;
  int target;
  if (task_state(t) != CVN_TASK_READY)
    fatal("enqueue non-ready task");
  p = task_pool(t);
  target = (t->home >= 0 && t->home < g_worker_count) ? t->home : -1;
  if (target >= 0 && g_workers[target].pool == t->pool)
    return 0;
  if (t->queued)
    fatal("double enqueue");
  t->next = NULL;
  t->queued = 1;
  pool_enter(p);
  if (p->ready_tail != NULL)
    p->ready_tail->next = t;
  else
    p->ready_head = t;
  p->ready_tail = t;
  pool_leave(p);
  if (atomic_load_explicit(&p->sleeping, memory_order_relaxed) > 0)
    wake_one_locked(p);
  return 1;
}

static cvn_task *pop_runnext_locked(cvn_worker *w) {
  cvn_task *t;
  deck_enter(w);
  t = w->runnext;
  if (t != NULL) {
    w->runnext = NULL;
    t->queued = 0;
  }
  deck_leave(w);
  return t;
}

static cvn_task *pop_local_locked(cvn_worker *w) {
  cvn_task *t = ring_pop(w);
  if (t != NULL)
    return t;
  deck_enter(w);
  t = w->local_head;
  if (t != NULL) {
    w->local_head = t->next;
    if (w->local_head != NULL)
      w->local_head->prev = NULL;
    else
      w->local_tail = NULL;
    t->next = NULL;
    t->prev = NULL;
    t->queued = 0;
  }
  deck_leave(w);
  return t;
}

static cvn_task *pop_pool_locked(cvn_pool *p) {
  cvn_task *t;
  pool_enter(p);
  t = p->ready_head;
  if (t != NULL) {
    p->ready_head = t->next;
    if (p->ready_head == NULL)
      p->ready_tail = NULL;
    t->next = NULL;
    t->queued = 0;
  }
  pool_leave(p);
  return t;
}

/* Impure-задачи не крадутся никогда — они носитель инварианта serial lane.
   На Windows начатая фибра pinned к потоку (SwitchToFiber), на POSIX
   возобновлённую фибру можно передать другому воркеру. Кража — только внутри
   своего домена: задача чужого пула в этом воркере не исполнится. */
static int task_stealable_locked(cvn_task *t) {
  return t->no_lock && (t->fiber == NULL || task_can_migrate(t));
}

static cvn_task *steal_locked(cvn_worker *w) {
  cvn_pool *p = pool_of(w->pool);
  int k;
  if (p == NULL)
    return NULL;
  for (k = 1; k < p->size; k++) {
    cvn_worker *v = &g_workers[p->first + (w->id - p->first + k) % p->size];
    cvn_task *t = ring_steal(v);
    if (t != NULL) {
      cvn_stats_inc(CVN_ST_STEALS);
      return t;
    }
    deck_enter(v);
    t = v->local_tail;
    /* У хвоста могут копиться impure/начатые задачи: их красть нельзя, но
       за ними лежат крадущиеся. Жёсткий лимит просмотра заставлял вора
       отступать, поэтому идём до первой пригодной задачи или до головы. */
    while (t != NULL) {
      if (t->pool == w->pool && task_stealable_locked(t)) {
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
        deck_leave(v);
        cvn_stats_inc(CVN_ST_STEALS);
        return t;
      }
      t = t->prev;
    }
    deck_leave(v);
  }
  return NULL;
}

static cvn_task *pop_locked(cvn_worker *w) {
  cvn_pool *p = pool_of(w->pool);
  cvn_task *t;
  t = pop_runnext_locked(w);
  if (t != NULL)
    return t;
  t = pop_local_locked(w);
  if (t != NULL)
    return t;
  if (p == NULL)
    return NULL;
  /* Лейн пула — выделенная serial-lane домена: не берёт общую очередь пула и
     не крадёт, пока в пуле есть другие воркеры. При пуле из одного воркера он
     вынужден брать всё (как `--fiber-workers=1` до этапа 7). Свой слот runnext
     он при этом забирает (см. enqueue_ready), поэтому первая параллельная
     задача может исполниться и на лейне. */
  if (lane_is_pinned(w, p))
    return NULL;
  t = pop_pool_locked(p);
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
  CVN_LOOP_FD_CLOSE = 4,
  CVN_LOOP_TIMER_CANCEL = 5
};

typedef struct cvn_loop_cmd {
  int kind;
  int fd;
  uint32_t events;
  int64_t deadline;
  uint64_t seq;
  cvn_task *task;
  struct cvn_loop_cmd *next;
} cvn_loop_cmd;

typedef struct {
  int64_t deadline;
  uint64_t seq;
  cvn_task *task;
} cvn_timer;

#ifdef _WIN32
#define CVN_IOCP_WAKE ((ULONG_PTR)1)
#define CVN_IOCP_STOP ((ULONG_PTR)2)
static CRITICAL_SECTION g_loop_lock;
static HANDLE g_iocp = NULL;
static HANDLE g_loop_threads[CVN_MAX_LOOP_THREADS];
static int g_loop_thread_count = 0;
static cvn_async_op *g_async_ops = NULL;
static SRWLOCK g_async_lock = SRWLOCK_INIT;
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
  uint32_t events; /* объединённые события всех текущих ожиданий */
  cvn_task *waiters; /* список ждущих задач (POSIX: мульти-ожидание) */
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

typedef struct cvn_wake_tls {
  cvn_wake_item batch[CVN_WAKE_BATCH];
  int count;
} cvn_wake_tls;

static cvn_wake_tls *wake_tls(void) {
#ifdef _WIN32
  return (cvn_wake_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_FIBER_WAKE,
                                       sizeof(cvn_wake_tls));
#else
  static _Thread_local cvn_wake_tls t;
  return &t;
#endif
}

/* Микросекундные метки для таймеров: событие/сон с deadline в µs не обязаны
   ждать следующей миллисекунды. */
static int64_t now_us(void) {
#ifdef _WIN32
  LARGE_INTEGER freq;
  LARGE_INTEGER ctr;
  QueryPerformanceFrequency(&freq);
  QueryPerformanceCounter(&ctr);
  return (int64_t)((ctr.QuadPart / freq.QuadPart) * 1000000LL +
                   ((ctr.QuadPart % freq.QuadPart) * 1000000LL) /
                       freq.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000);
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
                      int64_t deadline, uint64_t seq) {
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
  cmd->seq = seq;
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

static void timer_push(int64_t deadline, cvn_task *t, uint64_t seq) {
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
  g_timers[i].seq = seq;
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

/* Отмена раннего таймера event_wait_timeout: удаляем узел из кучи и отпускаем
   ссылку, которую держал таймер. Совпадение по seq не задевает новый таймер
   той же задачи. Вызывается только из потока loop'а. */
static void timer_cancel(cvn_task *t, uint64_t seq) {
  int i;
  if (t == NULL || g_timer_count == 0)
    return;
  for (i = 0; i < g_timer_count; i++) {
    if (g_timers[i].task == t && g_timers[i].seq == seq)
      break;
  }
  if (i == g_timer_count)
    return;
  {
    cvn_timer removed = g_timers[i];
    cvn_timer last = g_timers[--g_timer_count];
    if (i < g_timer_count) {
      int pos = i;
      if (pos > 0 && last.deadline < g_timers[(pos - 1) / 2].deadline) {
        while (pos > 0) {
          int p = (pos - 1) / 2;
          if (g_timers[p].deadline <= last.deadline)
            break;
          g_timers[pos] = g_timers[p];
          pos = p;
        }
        g_timers[pos] = last;
      } else {
        int n = g_timer_count;
        for (;;) {
          int l = pos * 2 + 1;
          int r = l + 1;
          int m;
          if (l >= n)
            break;
          m = l;
          if (r < n && g_timers[r].deadline < g_timers[l].deadline)
            m = r;
          if (g_timers[m].deadline >= last.deadline)
            break;
          g_timers[pos] = g_timers[m];
          pos = m;
        }
        g_timers[pos] = last;
      }
    }
    task_release_ref(removed.task);
  }
}

/* Пробуждение припаркованной задачи. Единственная реализация для await,
   события, таймера и I/O. Предусловие: g_lock удерживается.
   Если задача ещё не переключилась к планировщику (parked == 0), ставить её в
   очередь нельзя — она исполняется. Вместо этого поднимаем pending, и хвост
   run_task поставит её в очередь сразу после переключения. */
static int wake_parked_locked_held(cvn_task *t) {
  int woke = 0;
  if (task_state(t) == CVN_TASK_WAITING) {
    cvn_stats_inc(CVN_ST_WAITER_WAKES);
    if (t->parked) {
      task_state_publish(t, CVN_TASK_READY);
      if (!t->queued)
        enqueue_ready_locked(t);
    } else {
      t->pending = 1;
    }
    woke = 1;
    if (cvn_trace_enabled()) {
      char tb[96];
      snprintf(tb, sizeof tb, "pool=%d task=0x%llx wait=%d", t->pool,
               (unsigned long long)(uintptr_t)t, (int)t->wait_kind);
      cvn_trace_event("unpark", tb);
    }
  }
  return woke;
}

static int wake_parked_locked(cvn_task *t) {
  int woke;
  task_enter(t);
  woke = wake_parked_locked_held(t);
  task_leave(t);
  return woke;
}

/* Завершение асинхронной операции: результат кладётся в задачу, и если она
   уже припаркована — будится. Если фибра ещё не успела припарковаться,
   результат заберёт cvn_io_wait. */
static void wake_task_io(cvn_task *t, int64_t bytes, int32_t code) {
  task_enter(t);
  t->io_bytes = bytes;
  t->io_code = code;
  t->io_ready = 1;
  (void)wake_parked_locked_held(t);
  task_leave(t);
}

/* Батч пробуждений: один захват g_lock на пачку. Ссылки, взятые таймерами,
   отпускаем уже без замка (`task_release_ref` берёт его сам). */
static void wake_flush(void) {
  int i;
  int n = wake_tls()->count;
  if (n == 0)
    return;
  wake_tls()->count = 0;
  for (i = 0; i < n; i++) {
    cvn_task *t = wake_tls()->batch[i].task;
    if (t == NULL)
      continue;
    task_enter(t);
    t->io_events = wake_tls()->batch[i].events;
    (void)wake_parked_locked_held(t);
    task_leave(t);
  }
  for (i = 0; i < n; i++) {
    if (wake_tls()->batch[i].release)
      task_release_ref(wake_tls()->batch[i].task);
  }
}

static void wake_add(cvn_task *t, uint32_t events, int release) {
  if (t == NULL)
    return;
  if (wake_tls()->count == CVN_WAKE_BATCH)
    wake_flush();
  wake_tls()->batch[wake_tls()->count].task = t;
  wake_tls()->batch[wake_tls()->count].events = events;
  wake_tls()->batch[wake_tls()->count].release = release;
  wake_tls()->count++;
}

#ifdef _WIN32

/* --- асинхронные операции и порт завершения -------------------------- */

void cvn_async_op_begin(cvn_async_op *op) {
  AcquireSRWLockExclusive(&g_async_lock);
  op->next = g_async_ops;
  g_async_ops = op;
  ReleaseSRWLockExclusive(&g_async_lock);
}

void cvn_async_op_end(cvn_async_op *op) {
  cvn_async_op **pp;
  AcquireSRWLockExclusive(&g_async_lock);
  pp = &g_async_ops;
  while (*pp != NULL) {
    if (*pp == op) {
      *pp = op->next;
      break;
    }
    pp = &(*pp)->next;
  }
  ReleaseSRWLockExclusive(&g_async_lock);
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
  AcquireSRWLockExclusive(&g_async_lock);
  for (op = g_async_ops; op != NULL; op = op->next) {
    if (op->handle != NULL)
      (void)CancelIoEx((HANDLE)op->handle, &op->ov);
  }
  ReleaseSRWLockExclusive(&g_async_lock);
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
      loop_lock_enter();
      timer_push(cmd->deadline, cmd->task, cmd->seq);
      loop_lock_leave();
    } else if (cmd->kind == CVN_LOOP_TIMER_CANCEL) {
      loop_lock_enter();
      timer_cancel(cmd->task, cmd->seq);
      loop_lock_leave();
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
    DWORD timeout = INFINITE;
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

    {
      int has_timer = 0;
      int64_t timer_deadline = 0;
      loop_lock_enter();
      if (g_timer_count > 0) {
        has_timer = 1;
        timer_deadline = g_timers[0].deadline;
      }
      loop_lock_leave();
      if (has_timer) {
        int64_t d = timer_deadline - now_us();
        if (d <= 0) {
          timeout = 0;
        } else {
          int64_t ms = (d + 999) / 1000;
          timeout = (DWORD)(ms > 2147483647LL ? 2147483647LL : ms);
        }
      }
    }

    ok = GetQueuedCompletionStatus(g_iocp, &bytes, &key, &pov, timeout);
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
      int64_t now = now_us();
      for (;;) {
        cvn_timer t;
        int have = 0;
        loop_lock_enter();
        if (g_timer_count > 0 && g_timers[0].deadline <= now) {
          t = timer_pop();
          have = 1;
        }
        loop_lock_leave();
        if (!have)
          break;
        wake_add(t.task, 0, 1);
      }
      wake_flush();
    }
  }
  cvn_thread_tls_cleanup();
  return 0;
}

/* Windows fallback ожидания fd без AFD: фибра паркуется, а отдельный поток
   блокируется в WSAPoll на всех зарегистрированных сокетах и просыпается по
   готовности или по уведомлению от loopback-пары. */
typedef struct cvn_winfd_wait {
  SOCKET fd;
  uint32_t events;
  cvn_task *task;
  int closed;
  struct cvn_winfd_wait *next;
} cvn_winfd_wait;

static CRITICAL_SECTION g_winfd_lock;
static cvn_winfd_wait *g_winfd_head = NULL;
static HANDLE g_winfd_thread = NULL;
static SOCKET g_winfd_wake_r = INVALID_SOCKET;
static SOCKET g_winfd_wake_w = INVALID_SOCKET;
static _Atomic int g_winfd_stop = 0;

static void winfd_lock_enter(void) { EnterCriticalSection(&g_winfd_lock); }
static void winfd_lock_leave(void) { LeaveCriticalSection(&g_winfd_lock); }

static void winfd_wake(void) {
  if (g_winfd_wake_w != INVALID_SOCKET) {
    char b = 1;
    (void)send(g_winfd_wake_w, &b, 1, 0);
  }
}

static uint32_t winfd_map_revents(short revents) {
  uint32_t ev = 0;
  if (revents & (POLLRDNORM | POLLIN))
    ev |= CVN_IO_READ;
  if (revents & (POLLWRNORM | POLLOUT))
    ev |= CVN_IO_WRITE;
  if (revents & (POLLERR | POLLHUP | POLLNVAL))
    ev |= CVN_IO_ERR;
  return ev != 0 ? ev : CVN_IO_ERR;
}

static int winfd_take(cvn_winfd_wait *w, int *was_closed) {
  cvn_winfd_wait **pp;
  int found = 0;
  winfd_lock_enter();
  pp = &g_winfd_head;
  while (*pp != NULL) {
    if (*pp == w) {
      *pp = w->next;
      if (was_closed != NULL)
        *was_closed = w->closed;
      found = 1;
      break;
    }
    pp = &(*pp)->next;
  }
  winfd_lock_leave();
  return found;
}

static void winfd_wake_task(cvn_winfd_wait *w, uint32_t ev) {
  task_enter(w->task);
  w->task->io_events = ev;
  (void)wake_parked_locked_held(w->task);
  task_leave(w->task);
}

static DWORD WINAPI winfd_thread_proc(LPVOID p) {
  (void)p;
  for (;;) {
    cvn_winfd_wait *w;
    cvn_winfd_wait **ents = NULL;
    WSAPOLLFD *pfds = NULL;
    int n = 0;
    int cap = 0;
    int rc;
    int i;

    if (atomic_load_explicit(&g_winfd_stop, memory_order_acquire))
      break;
    for (;;) {
      cvn_winfd_wait *closed = NULL;
      winfd_lock_enter();
      {
        cvn_winfd_wait **pp = &g_winfd_head;
        while (*pp != NULL) {
          if ((*pp)->closed) {
            closed = *pp;
            *pp = closed->next;
            break;
          }
          pp = &(*pp)->next;
        }
      }
      winfd_lock_leave();
      if (closed == NULL)
        break;
      winfd_wake_task(closed, CVN_IO_ERR);
      free(closed);
    }

    winfd_lock_enter();
    for (w = g_winfd_head; w != NULL; w = w->next) {
      if (n == cap) {
        int new_cap = cap == 0 ? 16 : cap * 2;
        cvn_winfd_wait **ne = (cvn_winfd_wait **)realloc(
            ents, (size_t)(new_cap + 1) * sizeof *ne);
        WSAPOLLFD *np = (WSAPOLLFD *)realloc(
            pfds, (size_t)(new_cap + 1) * sizeof *np);
        if (ne == NULL || np == NULL) {
          if (ne != NULL)
            ents = ne;
          if (np != NULL)
            pfds = np;
          break;
        }
        ents = ne;
        pfds = np;
        cap = new_cap;
      }
      ents[n] = w;
      memset(&pfds[n + 1], 0, sizeof pfds[n + 1]);
      pfds[n + 1].fd = w->fd;
      if (w->events & CVN_IO_READ)
        pfds[n + 1].events |= POLLRDNORM;
      if (w->events & CVN_IO_WRITE)
        pfds[n + 1].events |= POLLWRNORM;
      n++;
    }
    winfd_lock_leave();

    if (pfds == NULL) {
      Sleep(1);
      continue;
    }
    memset(&pfds[0], 0, sizeof pfds[0]);
    pfds[0].fd = g_winfd_wake_r;
    pfds[0].events = POLLRDNORM;
    rc = WSAPoll(pfds, (ULONG)(n + 1), -1);
    if (pfds[0].revents & (POLLRDNORM | POLLIN)) {
      char buf[256];
      (void)recv(g_winfd_wake_r, buf, (int)sizeof buf, 0);
    }
    if (rc > 0) {
      for (i = 0; i < n; i++) {
        short rev = pfds[i + 1].revents;
        int was_closed = 0;
        if (rev == 0)
          continue;
        if (winfd_take(ents[i], &was_closed)) {
          uint32_t ev = was_closed ? CVN_IO_ERR : winfd_map_revents(rev);
          winfd_wake_task(ents[i], ev);
          free(ents[i]);
        }
      }
    } else if (rc < 0) {
      Sleep(1);
    }
    free(ents);
    free(pfds);
  }
  cvn_thread_tls_cleanup();
  return 0;
}

static int winfd_add(int fd, uint32_t events, cvn_task *t) {
  cvn_winfd_wait *w = (cvn_winfd_wait *)calloc(1, sizeof *w);
  if (w == NULL)
    return -1;
  w->fd = (SOCKET)(uintptr_t)fd;
  w->events = events;
  w->task = t;
  winfd_lock_enter();
  w->next = g_winfd_head;
  g_winfd_head = w;
  winfd_lock_leave();
  winfd_wake();
  return 0;
}

static void winfd_cancel_fd(int fd) {
  cvn_winfd_wait *w;
  int any = 0;
  SOCKET s = (SOCKET)(uintptr_t)fd;
  winfd_lock_enter();
  for (w = g_winfd_head; w != NULL; w = w->next) {
    if (w->fd == s && !w->closed) {
      w->closed = 1;
      any = 1;
    }
  }
  winfd_lock_leave();
  if (any)
    winfd_wake();
}

static void winfd_loop_start(void) {
  struct sockaddr_in addr;
  int len = (int)sizeof addr;
  DWORD one = 1;
  InitializeCriticalSection(&g_winfd_lock);
  g_winfd_wake_r = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  g_winfd_wake_w = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (g_winfd_wake_r == INVALID_SOCKET || g_winfd_wake_w == INVALID_SOCKET)
    fatal("winfd wake socket failed");
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (bind(g_winfd_wake_r, (struct sockaddr *)&addr, sizeof addr) != 0 ||
      getsockname(g_winfd_wake_r, (struct sockaddr *)&addr, &len) != 0 ||
      connect(g_winfd_wake_w, (struct sockaddr *)&addr, sizeof addr) != 0)
    fatal("winfd wake socket bind failed");
  (void)ioctlsocket(g_winfd_wake_r, FIONBIO, &one);
  atomic_store_explicit(&g_winfd_stop, 0, memory_order_relaxed);
  g_winfd_thread = CreateThread(NULL, 0, winfd_thread_proc, NULL, 0, NULL);
  if (g_winfd_thread == NULL)
    fatal("winfd thread failed");
}

static void winfd_loop_stop(void) {
  cvn_winfd_wait *w;
  if (g_winfd_thread == NULL)
    return;
  atomic_store_explicit(&g_winfd_stop, 1, memory_order_release);
  winfd_wake();
  WaitForSingleObject(g_winfd_thread, INFINITE);
  CloseHandle(g_winfd_thread);
  g_winfd_thread = NULL;
  winfd_lock_enter();
  w = g_winfd_head;
  g_winfd_head = NULL;
  winfd_lock_leave();
  while (w != NULL) {
    cvn_winfd_wait *next = w->next;
    free(w);
    w = next;
  }
  if (g_winfd_wake_r != INVALID_SOCKET)
    closesocket(g_winfd_wake_r);
  if (g_winfd_wake_w != INVALID_SOCKET)
    closesocket(g_winfd_wake_w);
  g_winfd_wake_r = INVALID_SOCKET;
  g_winfd_wake_w = INVALID_SOCKET;
  DeleteCriticalSection(&g_winfd_lock);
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
  /* AFD не обязателен: если драйвер/режим недоступны, wait_fd уходит в
     отдельный WSAPoll-поток (фибра паркуется, а не крутит sleep(1)). */
  (void)cvn_afd_init(g_iocp);
  winfd_loop_start();
}

static void loop_start_thread(void) {
  int want = g_loop_workers;
  int i;
  if (want < 1)
    want = 1;
  if (want > CVN_MAX_LOOP_THREADS)
    want = CVN_MAX_LOOP_THREADS;
  atomic_store_explicit(&g_loop_stop, 0, memory_order_relaxed);
  g_loop_thread_count = 0;
  for (i = 0; i < want; i++) {
    HANDLE h = CreateThread(NULL, 0, loop_thread_proc, NULL, 0, NULL);
    if (h == NULL)
      fatal("event loop thread failed");
    g_loop_threads[g_loop_thread_count++] = h;
  }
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
  {
    int i;
    for (i = 0; i < g_loop_thread_count; i++) {
      if (g_iocp != NULL)
        (void)PostQueuedCompletionStatus(g_iocp, 0, CVN_IOCP_STOP, NULL);
    }
    for (i = 0; i < g_loop_thread_count; i++) {
      if (g_loop_threads[i] != NULL) {
        WaitForSingleObject(g_loop_threads[i], INFINITE);
        CloseHandle(g_loop_threads[i]);
        g_loop_threads[i] = NULL;
      }
    }
    g_loop_thread_count = 0;
  }
  g_loop_running = 0;
  iocp_drain();
  cvn_afd_shutdown();
  if (g_iocp != NULL) {
    CloseHandle(g_iocp);
    g_iocp = NULL;
  }
  winfd_loop_stop();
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
  if (e->waiters != NULL) {
    /* На один fd уже ждут: добавляем в список; epoll_ctl нужен только если
       новый ждущий расширяет маску событий (повторный MOD не делаем). */
    uint32_t combined = e->events | events;
    if (combined != e->events) {
      memset(&ev, 0, sizeof ev);
      if (combined & CVN_IO_READ)
        ev.events |= EPOLLIN;
      if (combined & CVN_IO_WRITE)
        ev.events |= EPOLLOUT;
      ev.events |= EPOLLONESHOT;
      ev.data.fd = fd;
      cvn_stats_inc(CVN_ST_FD_REGS);
      rc = epoll_ctl(g_epoll_fd, EPOLL_CTL_MOD, fd, &ev);
      if (rc != 0)
        return -1;
      e->events = combined;
    }
    t->fd_next = NULL;
    {
      cvn_task **pp = &e->waiters;
      while (*pp != NULL)
        pp = &(*pp)->fd_next;
      *pp = t;
    }
    return 0;
  }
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
  t->fd_next = NULL;
  e->waiters = t;
  return 0;
}

/* Готовность fd: событие из epoll'а. ONESHOT уже разоружил fd — будим всех
   ждущих этого fd. Неизвестный fd — застарелое событие (DEL не нужен, см.
   fd_notify_close), игнорируем. */
static void fd_dispatch(int fd, uint32_t events) {
  cvn_fdentry *e = fd_map_find(fd);
  cvn_task *t;
  if (e == NULL || e->waiters == NULL)
    return;
  t = e->waiters;
  e->waiters = NULL;
  while (t != NULL) {
    cvn_task *next = t->fd_next;
    t->fd_next = NULL;
    wake_add(t, events, 0);
    t = next;
  }
}

/* Закрытие: разбудить всех ожидающих и снять запись. DEL не нужен: close(2)
   сам снимает регистрацию, а при переиспользовании номера fd взведение уйдёт
   в MOD/ADD self-heal. Это убирает и гонку «DEL по уже переиспользованному
   fd». */
static void fd_notify_close(int fd) {
  cvn_fdentry *e = fd_map_find(fd);
  cvn_task *t;
  if (e == NULL)
    return;
  t = e->waiters;
  e->waiters = NULL;
  while (t != NULL) {
    cvn_task *next = t->fd_next;
    t->fd_next = NULL;
    wake_add(t, CVN_IO_ERR, 0);
    t = next;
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
      timer_push(cmd->deadline, cmd->task, cmd->seq);
    } else if (cmd->kind == CVN_LOOP_TIMER_CANCEL) {
      timer_cancel(cmd->task, cmd->seq);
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
    int timeout = -1;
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
      int64_t d = g_timers[0].deadline - now_us();
      if (d <= 0) {
        timeout = 0;
      } else {
        int64_t ms = (d + 999) / 1000;
        timeout = (int)(ms > 2147483647LL ? 2147483647LL : ms);
      }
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
      int64_t now = now_us();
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
  loop_post(CVN_LOOP_STOP, NULL, 0, 0, 0, 0);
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
  fiber_tls()->fiber = f;
  for (;;) {
    cvn_task *t = f->assigned;
    f->assigned = NULL;
    if (t == NULL) {
      /* Свободна: ждём назначения от планировщика. */
      switch_to_sched();
      continue;
    }
    f->completed = 0; /* прошлая размотка уже завершилась */
    fiber_tls()->task = t;
    task_trampoline_body(t, &f->completed);
    fiber_tls()->task = NULL;
  }
}

#ifdef _WIN32
static VOID CALLBACK fiber_main(void *p) { fiber_loop((cvn_fiber *)p); }
#else
static void fiber_main(void) { fiber_loop(fiber_tls()->fiber); }
#ifdef CVN_ASM_SWITCH
static void *asm_make_initial_sp(void *stack_base, size_t stack_len) {
  uintptr_t top = ((uintptr_t)stack_base + stack_len) & ~(uintptr_t)15;
  uintptr_t *sp = (uintptr_t *)(top - 64);
  sp[0] = 0; /* r15 */
  sp[1] = 0; /* r14 */
  sp[2] = 0; /* r13 */
  sp[3] = 0; /* r12 */
  sp[4] = 0; /* rbx */
  sp[5] = 0; /* rbp */
  sp[6] = (uintptr_t)fiber_main; /* адрес возврата для ret в cvn_asm_switch */
  sp[7] = 0;
  return (void *)sp;
}
#endif

static void fiber_reset_context(cvn_fiber *f) {
#ifdef CVN_ASM_SWITCH
  if (g_fiber_context_asm) {
    f->asm_sp = asm_make_initial_sp(f->stack_base, f->stack_len);
    return;
  }
#endif
  if (getcontext(&f->ctx) != 0)
    fatal("getcontext failed");
  f->ctx.uc_stack.ss_sp = f->stack_base;
  f->ctx.uc_stack.ss_size = f->stack_len;
  f->ctx.uc_link = NULL;
  makecontext(&f->ctx, fiber_main, 0);
}
#endif

static cvn_fiber *make_task_fiber(void) {
  cvn_fiber *f = (cvn_fiber *)calloc(1, sizeof *f);
  if (f == NULL)
    fatal("fiber allocation failed");
  f->id = atomic_fetch_add_explicit(&g_fiber_seq, 1, memory_order_relaxed);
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
    f->stack_base = (char *)f->map_base + page_size;
    f->stack_len = stack_len;
    fiber_reset_context(f);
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
   он не должен удерживать неограниченную память под пиковую нагрузку.
   На POSIX неиспользуемая нижняя часть стека возвращается ОС через madvise,
   поэтому пул можно держать больше; Windows-фибры удерживают commit. */
#ifdef _WIN32
#define CVN_FIBER_POOL_MAX 32
#else
#define CVN_FIBER_POOL_MAX 256
#endif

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
#ifndef _WIN32
  /* Кадры завершённой задачи разматывать не нужно: сбрасываем контекст на
     свежий старт fiber_loop, после чего весь стек можно вернуть ОС. */
  if (f->stack_base != NULL && f->stack_len > 0) {
    long page = sysconf(_SC_PAGESIZE);
    size_t ps = page > 0 ? (size_t)page : 4096u;
    uintptr_t base = (uintptr_t)f->stack_base;
    uintptr_t top = base + f->stack_len;
    uintptr_t keep_from = top > ps ? top - ps : base;
    if (keep_from > base)
      (void)madvise((void *)base, (size_t)(keep_from - base), MADV_DONTNEED);
    fiber_reset_context(f);
  }
#endif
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
  if (fiber_tls()->fiber == NULL)
    fatal("park on stackless task"); /* означает ошибку анализа эффектов */
  /* Семплирующий профайлер: сэмпл снимается здесь, пока стек фибры ещё
     активен, поэтому в folded-стек попадают .conv-процедуры задачи (а не
     только кадры планировщика). Период — CVN_SAMPLE_MS на воркера. */
  if (cvn_sample_enabled() && fiber_tls()->worker != NULL &&
      ((++fiber_tls()->worker->sample_gate & 63u) == 0u)) {
    cvn_worker *sw = fiber_tls()->worker;
    cvn_task *st = fiber_tls()->task;
    const char *sm =
        st != NULL ? (const char *)atomic_load_explicit(&st->mark,
                                                        memory_order_relaxed)
                   : NULL;
    cvn_sample_worker_tick(sw->id, sm);
  }
  cvn_stats_inc(CVN_ST_CONTEXT_SWITCHES);
  if (fiber_tls()->task != NULL)
    fiber_tls()->task->panic_top = cvn_panic_top_take();
#ifdef _WIN32
  SwitchToFiber(fiber_tls()->worker->sched->handle);
#else
  fiber_tls()->fiber->saved_sp = (uintptr_t)__builtin_frame_address(0);
#ifdef CVN_ASM_SWITCH
  if (g_fiber_context_asm) {
    cvn_asm_switch(&fiber_tls()->fiber->asm_sp, fiber_tls()->worker->sched_sp);
    return;
  }
#endif
  swapcontext(&fiber_tls()->fiber->ctx, &fiber_tls()->worker->sched_ctx);
#endif
}

/* --------------------------------------------------------------- задачи --- */

/* Порог встраивания env и result в запись задачи: типичная задача несёт
   несколько десятков байт, и три аллокации на неё — заметная часть цены. */
#define CVN_TASK_INLINE_MAX 128

static cvn_task *task_alloc(cvn_task_fn fn, const void *env, int64_t env_size,
                            int64_t result_size, int32_t no_lock,
                            int32_t result_kind, int32_t stackless,
                            int32_t detached, int32_t pool) {
  int64_t inline_sz = env_size + result_size;
  int use_inline = inline_sz > 0 && inline_sz <= CVN_TASK_INLINE_MAX;
  cvn_task *t;
  cvn_worker *w = fiber_tls()->worker;
  if (w != NULL && w->task_freelist != NULL) {
    t = w->task_freelist;
    w->task_freelist = t->next;
    w->task_free_count--;
    memset(t, 0, CVN_TASK_BLOCK_SIZE);
  } else {
    t = (cvn_task *)cvn_aligned_alloc(CVN_TASK_BLOCK_SIZE);
    if (t == NULL)
      fatal("task allocation failed");
    memset(t, 0, CVN_TASK_BLOCK_SIZE);
  }
  atomic_flag_clear(&t->lock);
  t->fn = fn;
  t->no_lock = no_lock;
  t->result_kind = result_kind;
  t->stackless = stackless;
  t->env_size = env_size;
  t->result_size = result_size;
  if (use_inline) {
    t->inline_bytes = (int32_t)inline_sz;
    t->env = t->inline_data;
    /* Блок уже занулён — контракт «result по умолчанию нулевой». */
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
  t->pool = pool;
  t->detached = detached;
  /* 1 — исполнитель; хендл добавляет вторую ссылку. */
  atomic_init(&t->refs, detached ? 1 : 2);
  (void)atomic_fetch_add_explicit(&g_live_tasks, 1, memory_order_relaxed);
  task_register(t);
  return t;
}

/* Освобождение записи: внешние буферы освобождаются, встроенные — вместе с
   записью. */
static void task_destroy(cvn_task *t) {
  cvn_worker *w;
  if (t == NULL)
    return;
  task_unregister(t);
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
  w = fiber_tls()->worker;
  if (w != NULL && w->task_free_count < CVN_TASK_FREELIST_MAX) {
    t->next = w->task_freelist;
    w->task_freelist = t;
    w->task_free_count++;
  } else {
    cvn_aligned_free(t);
  }
}

static void task_pool_drain(cvn_worker *w) {
  while (w->task_freelist != NULL) {
    cvn_task *t = w->task_freelist;
    w->task_freelist = t->next;
    cvn_aligned_free(t);
  }
  w->task_free_count = 0;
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
  task_destroy(t);
}

void cvn_task_release(cvn_task *t) { task_release_ref(t); }

static cvn_task *task_spawn_impl(cvn_task_fn fn, const void *env,
                                 int64_t env_size, int64_t result_size,
                                 int32_t no_lock, int32_t result_kind,
                                 int32_t stackless, int32_t detached,
                                 int32_t pool) {
  cvn_task *t;
  int spawner_pool = fiber_tls()->worker != NULL ? fiber_tls()->worker->pool : 0;
  if (fn == NULL || result_size <= 0)
    return NULL;
  /* -1 — наследовать домен порождающей задачи (так программы без прагм
     остаются в main). Явный id обязан существовать. */
  if (pool < 0)
    pool = spawner_pool;
  if (pool_of(pool) == NULL)
    fatal("unknown pool id");
  t = task_alloc(fn, env, env_size, result_size, no_lock, result_kind,
                 stackless, detached, pool);
  if (t == NULL)
    return NULL;
  atomic_fetch_add_explicit(&g_pools[pool].depth, 1, memory_order_relaxed);
  if (g_serial_lane && !no_lock)
    t->home = g_pools[pool].lane;
  cvn_stats_inc(CVN_ST_SPAWNS);
  if (pool != spawner_pool)
    cvn_stats_inc(CVN_ST_POOL_CROSS);
  cvn_stats_inc(t->home >= 0 ? CVN_ST_SPAWNED_SERIAL
                             : CVN_ST_SPAWNED_PARALLEL);
  if (cvn_trace_enabled()) {
    char tb[96];
    snprintf(tb, sizeof tb, "pool=%d task=0x%llx", pool,
             (unsigned long long)(uintptr_t)t);
    cvn_trace_event("spawn", tb);
  }
  if (!try_enqueue_ready_fast(t) && !try_enqueue_pool_fast(t))
    enqueue_ready_locked(t);
  return t;
}

cvn_task *cvn_task_spawn_ex(cvn_task_fn fn, const void *env, int64_t env_size,
                            int64_t result_size, int32_t no_lock) {
  return task_spawn_impl(fn, env, env_size, result_size, no_lock,
                         CVN_RESULT_OPAQUE_KIND, 0, 0, -1);
}

cvn_task *cvn_task_spawn_typed(cvn_task_fn fn, const void *env,
                               int64_t env_size, int64_t result_size,
                               int32_t no_lock, int32_t result_kind,
                               int32_t stackless, int32_t detached,
                               int32_t pool) {
  return task_spawn_impl(fn, env, env_size, result_size, no_lock, result_kind,
                         stackless, detached, pool);
}

cvn_task *cvn_task_spawn(cvn_task_fn fn, const void *env, int64_t env_size,
                         int64_t result_size) {
  return task_spawn_impl(fn, env, env_size, result_size, 0,
                         CVN_RESULT_OPAQUE_KIND, 0, 0, -1);
}

void cvn_task_finish_current(const void *result, int64_t result_size) {
  cvn_task *t = fiber_tls()->task;
  cvn_task *w;
  if (t == NULL)
    fatal("task_finish outside task");
  task_enter(t);
  if (result != NULL && result_size > 0 && t->result != NULL) {
    int64_t n = result_size < t->result_size ? result_size : t->result_size;
    memcpy(t->result, result, (size_t)n);
  }
  task_state_publish(t, CVN_TASK_DONE);
  if (pool_of(t->pool) != NULL)
    atomic_fetch_sub_explicit(&g_pools[t->pool].depth, 1, memory_order_relaxed);
  cvn_stats_inc(CVN_ST_TASKS_DONE);
  w = t->waiters;
  t->waiters = NULL;
  task_leave(t);
  if (w != NULL) {
    while (w != NULL) {
      cvn_task *next = w->wait_next;
      w->wait_next = NULL;
      wake_parked_locked(w);
      w = next;
    }
  }
  if (fiber_tls()->completed != NULL)
    *fiber_tls()->completed = 1;
  if (!t->stackless)
    switch_to_sched();
  /* Возврат штатный. Для задачи без стека управление уже в run_task; для
     фибровой задачи фибра возобновится только с новым назначением, кадры
     задачи размотаются возвратом, и цикл фибры возьмёт следующую задачу. */
}

/* Единая точка перевода задачи в ожидание. Предусловие — g_lock либо
   task->lock удерживается (для await/yield — лок задачи-цели/своей задачи).
   Сбрасывает прошлый цикл парковки: задача ещё исполняется (parked == 0), и
   если её разбудят в окне до переключения, будильщик поднимет pending. */
static void task_park_begin(cvn_task *t) {
  if (t->parked)
    fatal("park while parked");
  task_state_set(t, CVN_TASK_WAITING);
  t->parked = 0;
  t->pending = 0;
  t->wait_prev = NULL;
  cvn_stats_inc(CVN_ST_PARKS);
  if (cvn_trace_enabled()) {
    char tb[96];
    snprintf(tb, sizeof tb, "pool=%d task=0x%llx", t->pool,
             (unsigned long long)(uintptr_t)t);
    cvn_trace_event("park", tb);
  }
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
  cvn_task *cur = fiber_tls()->task;
  if (t == NULL)
    return NULL;
  if (cur == NULL)
    fatal("await outside task");
  if (cur == t)
    fatal("task awaits itself");
  task_enter(t);
  if (task_state(t) == CVN_TASK_DONE) {
    void *r = task_result_of(t);
    task_leave(t);
    return r;
  }
  task_park_begin(cur);
  cur->wait_kind = CVN_WAIT_AWAIT;
  cur->wait_next = t->waiters;
  t->waiters = cur;
  task_leave(t);
  switch_to_sched();
  return task_result_of(t);
}

void cvn_task_yield(void) {
  /* Кооперативная уступка без круга через event loop: паркуемся и сразу
     поднимаем pending — будить нас некому, планировщик поставит задачу в хвост
     локальной очереди сам. Справедливость FIFO сохраняется, цена — одно
     переключение контекста. */
  cvn_task *t = fiber_tls()->task;
  if (t == NULL)
    return;
  task_enter(t);
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_YIELD;
  t->pending = 1;
  task_leave(t);
  switch_to_sched();
}

/* ---- внутренний API для каналов и синхронизации (cvnrt_internal.h) ----
 * Проверка условия и парковка должны быть под одним замком владельца, иначе
 * пробуждение теряется. Владелец паркует задачу через cvn_rt_park_locked и
 * отпускает свой замок перед cvn_rt_switch; поля задачи защищает task->lock. */

void cvn_rt_switch(void) { switch_to_sched(); }
bool cvn_rt_in_task(void) { return fiber_tls()->task != NULL; }

void cvn_rt_park_locked(cvn_task **list) {
  cvn_task *t = fiber_tls()->task;
  if (t == NULL)
    fatal("park outside task");
  if (t->wait_next != NULL)
    fatal("already waiting");
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_CHANNEL;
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
  atomic_flag lock;
  int set;
  cvn_task *waiters;
};

static void event_enter(cvn_event *e) {
  while (atomic_flag_test_and_set_explicit(&e->lock, memory_order_acquire)) {
  }
}

static void event_leave(cvn_event *e) {
  atomic_flag_clear_explicit(&e->lock, memory_order_release);
}

cvn_event *cvn_event_new(void) {
  cvn_event *e = (cvn_event *)calloc(1, sizeof *e);
  if (e != NULL)
    atomic_flag_clear(&e->lock);
  return e;
}

void cvn_event_free(cvn_event *e) { free(e); }

void cvn_event_set(cvn_event *e) {
  cvn_task *w;
  if (e == NULL)
    return;
  event_enter(e);
  e->set = 1;
  w = e->waiters;
  e->waiters = NULL;
  while (w != NULL) {
    cvn_task *next = w->wait_next;
    w->wait_next = NULL;
    w->wait_prev = NULL;
    wake_parked_locked(w);
    w = next;
  }
  event_leave(e);
}

bool cvn_event_is_set(cvn_event *e) {
  int r;
  if (e == NULL)
    return false;
  event_enter(e);
  r = e->set;
  event_leave(e);
  return r != 0;
}

void cvn_event_wait(cvn_event *e) {
  cvn_task *cur = fiber_tls()->task;
  if (e == NULL || cur == NULL)
    return; /* вне фиберы ждать нечего */
  event_enter(e);
  if (e->set) {
    event_leave(e);
    return;
  }
  task_park_begin(cur);
  cur->wait_kind = CVN_WAIT_EVENT;
  cur->wait_next = e->waiters;
  if (e->waiters != NULL)
    e->waiters->wait_prev = cur;
  e->waiters = cur;
  event_leave(e);
  switch_to_sched();
}

bool cvn_event_wait_timeout(cvn_event *e, int64_t ms) {
  cvn_task *cur = fiber_tls()->task;
  bool ok;
  if (e == NULL)
    return true;
  if (ms < 0) {
    cvn_event_wait(e);
    return cvn_event_is_set(e);
  }
  if (cur == NULL)
    return cvn_event_is_set(e);
  event_enter(e);
  if (e->set) {
    event_leave(e);
    return true;
  }
  task_park_begin(cur);
  cur->wait_kind = CVN_WAIT_EVENT;
  cur->wait_next = e->waiters;
  if (e->waiters != NULL)
    e->waiters->wait_prev = cur;
  e->waiters = cur;
  /* Ссылку отпустит таймер: он переживает парковку. */
  task_ref(cur);
  {
    uint64_t seq = ++cur->timer_seq;
    event_leave(e);
    /* Узел команды — из пула loop'а: аллокации на парковку нет. */
    loop_post(CVN_LOOP_TIMER, cur, 0, 0, now_us() + ms * 1000LL, seq);
    switch_to_sched();
    event_enter(e);
    {
      cvn_task *prev = cur->wait_prev;
      cvn_task *next = cur->wait_next;
      if (prev != NULL) {
        prev->wait_next = next;
        if (next != NULL)
          next->wait_prev = prev;
      } else if (e->waiters == cur) {
        e->waiters = next;
        if (next != NULL)
          next->wait_prev = NULL;
      }
      cur->wait_next = NULL;
      cur->wait_prev = NULL;
    }
    ok = e->set != 0;
    event_leave(e);
    if (ok) {
      /* Проснулись по событию раньше таймаута: снимаем узел из кучи loop'а
         и отпускаем ссылку таймера. seq не заденет следующий таймер задачи. */
      loop_post(CVN_LOOP_TIMER_CANCEL, cur, 0, 0, 0, seq);
    }
    return ok;
  }
}

void cvn_sleep_ms(int64_t ms) {
  cvn_task *t = fiber_tls()->task;
  if (t == NULL)
    fatal("sleep outside task");
  if (ms <= 0) {
    /* Нулевой сон — это уступка: без команды в loop и без таймера. */
    cvn_task_yield();
    return;
  }
  task_enter(t);
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_SLEEP;
  /* Таймер переживает парковку и держит ссылку на запись: иначе после
     пробуждения задачи запись могла бы освободиться, а таймер всё ещё
     указывал бы на неё. */
  task_ref(t);
  task_leave(t);
  loop_post(CVN_LOOP_TIMER, t, 0, 0, now_us() + ms * 1000LL, 0);
  switch_to_sched();
}

int cvn_task_wait_fd(int fd, uint32_t events) {
#ifdef _WIN32
  cvn_task *t = fiber_tls()->task;
  if (t == NULL)
    fatal("wait_fd outside task");
  if (fd < 0)
    return 0;
  cvn_stats_inc(CVN_ST_FD_WAITS);
  if (cvn_trace_enabled()) {
    char tb[96];
    snprintf(tb, sizeof tb, "fd=%d events=0x%x", fd, (unsigned)events);
    cvn_trace_event("fd_wait", tb);
  }
  if (cvn_afd_available()) {
    int rc;
    task_enter(t);
  t->io_events = 0;
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_FD;
  task_leave(t);
  rc = cvn_afd_arm(&t->afd, fd, events, t);
    if (rc == 1) {
      /* Опрос завершился синхронно: пакета не будет, парковка не нужна. */
      int got;
      task_enter(t);
      task_park_abort(t);
      got = (int)t->afd.ready;
      task_leave(t);
      return got;
    }
    if (rc == -2) {
      task_enter(t);
      task_park_abort(t);
      task_leave(t);
      cvn_stats_inc(CVN_ST_FD_CONFLICTS);
      return CVN_IO_ERR;
    }
    if (rc < 0) {
      task_enter(t);
      task_park_abort(t);
      task_leave(t);
      return CVN_IO_ERR;
    }
    switch_to_sched();
    task_enter(t);
    {
      int got = (int)t->io_events;
      task_leave(t);
      return got;
    }
  }
  /* Fallback при недоступном AFD: фибра паркуется, отдельный WSAPoll-поток
     ждёт готовность зарегистрированных fd и будит задачу. */
  task_enter(t);
  t->io_events = 0;
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_FD;
  task_leave(t);
  if (winfd_add(fd, events, t) != 0) {
    task_enter(t);
    task_park_abort(t);
    task_leave(t);
    return CVN_IO_ERR;
  }
  switch_to_sched();
  task_enter(t);
  {
    int got = (int)t->io_events;
    task_leave(t);
    return got;
  }
#else
  cvn_task *t = fiber_tls()->task;
  if (t == NULL)
    fatal("wait_fd outside task");
  cvn_stats_inc(CVN_ST_FD_WAITS);
  if (cvn_trace_enabled()) {
    char tb[96];
    snprintf(tb, sizeof tb, "fd=%d events=0x%x", fd, (unsigned)events);
    cvn_trace_event("fd_wait", tb);
  }
  /* io_events принадлежит wake_flush (пишет под task->lock), поэтому
     сбрасываем и читаем его под тем же локом без g_lock. */
  task_enter(t);
  t->io_events = 0;
  task_park_begin(t);
  t->wait_kind = CVN_WAIT_FD;
  task_leave(t);
  loop_post(CVN_LOOP_FD, t, fd, events, 0, 0);
  switch_to_sched();
  task_enter(t);
  {
    int got = (int)t->io_events;
    task_leave(t);
    return got;
  }
#endif
}

/* Разбудить ожидающих fd после close: epoll сам не сообщит о закрытом fd. */
void cvn_task_notify_fd_close(int fd) {
#ifndef _WIN32
  if (fd < 0 || !g_loop_running)
    return;
  loop_post(CVN_LOOP_FD_CLOSE, NULL, fd, 0, 0, 0);
#else
  /* AFD отменяет опрос; fallback-поток помечает запись fd закрытой и будит
     задачу с ошибкой через свой wake-сокет. */
  if (fd >= 0) {
    cvn_afd_cancel_fd(fd);
    winfd_cancel_fd(fd);
  }
#endif
}

/* -------------------------------------------------- асинхронный файловый I/O --- */

static void (*g_io_shutdown_hook)(void) = NULL;

cvn_task *cvn_task_current(void) {
  return fiber_tls()->task;
}

void *cvn_task_panic_top(void) {
  return fiber_tls()->task != NULL ? fiber_tls()->task->panic_top : NULL;
}

void cvn_task_panic_set_top(void *frame) {
  if (fiber_tls()->task != NULL)
    fiber_tls()->task->panic_top = frame;
}

void cvn_io_set_shutdown_hook(void (*fn)(void)) {
  g_io_shutdown_hook = fn;
}

/* Парковка текущей фибры до завершения операции (cvn_io_complete).
   Вызывается из async-backend'а после submit: если завершение пришло раньше,
   результат уже лежит в задаче и парковки не будет. */
int32_t cvn_io_wait(int64_t *bytes_out) {
  cvn_task *t = fiber_tls()->task;
  int32_t code;
  if (t == NULL)
    return CVN_ERR_IO;
  task_enter(t);
  if (!t->io_ready) {
    task_park_begin(t);
    t->wait_kind = CVN_WAIT_IO;
    task_leave(t);
    switch_to_sched();
    task_enter(t);
  }
  code = t->io_code;
  if (bytes_out != NULL)
    *bytes_out = t->io_bytes;
  t->io_ready = 0;
  t->io_bytes = 0;
  t->io_code = 0;
  task_leave(t);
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
  return fiber_tls()->worker != NULL ? fiber_tls()->worker->id : -1;
}

int cvn_pool_id(void) {
  if (fiber_tls()->task != NULL)
    return fiber_tls()->task->pool;
  if (fiber_tls()->worker != NULL)
    return fiber_tls()->worker->pool;
  return -1;
}

int cvn_pool_count(void) { return g_pool_count; }

int cvn_pool_size(int id) {
  cvn_pool *p = pool_of(id);
  return p != NULL ? p->size : -1;
}

const char *cvn_pool_name(int id) {
  cvn_pool *p = pool_of(id);
  return p != NULL ? p->name : NULL;
}

int cvn_pool_depth(int id) {
  cvn_pool *p = pool_of(id);
  if (p == NULL)
    return -1;
  return atomic_load_explicit(&p->depth, memory_order_relaxed);
}

long long cvn_pool_depth_total(void) {
  long long sum = 0;
  int i;
  for (i = 0; i < g_pool_count; i++)
    sum += atomic_load_explicit(&g_pools[i].depth, memory_order_relaxed);
  return sum;
}

int cvn_pool_family_count(int base) {
  if (base < 1 || base >= CVN_MAX_POOLS)
    return 0;
  return g_family_count[base];
}

void cvn_pool_configure(int base, int count, const char *name) {
  int old_main, start, k, i;
  if (base < 1 || base != g_pool_count || count < 1 || count > 63 ||
      base + count > CVN_MAX_POOLS)
    fatal("bad dynamic domain");
  old_main = g_pools[0].size;
  if (old_main <= count)
    fatal("not enough workers for dynamic domain");
  start = old_main - count;
  g_pools[0].size = start;
  for (k = 0; k < count; k++) {
    int id = base + k;
    int wid = start + k;
    cvn_pool *p = &g_pools[id];
    memset(p, 0, sizeof *p);
    p->name = name != NULL ? name : "domain";
    p->id = id;
    p->first = wid;
    p->size = 1;
    p->lane = wid;
    atomic_flag_clear(&p->lock);
    atomic_store_explicit(&p->sleeping, 0, memory_order_relaxed);
    atomic_store_explicit(&p->wake_cursor, 0, memory_order_relaxed);
    atomic_store_explicit(&p->depth, 0, memory_order_relaxed);
    g_workers[wid].pool = id;
  }
  g_pool_count = base + count;
  g_family_count[base] = count;
  for (i = 1; i < g_worker_count; i++)
    worker_wakeup(&g_workers[i]);
}

int cvn_pool_pick(int base, int count) {
  unsigned start;
  int i, best = -1, best_depth = 0;
  if (base < 0 || count <= 0 || base > g_pool_count - count) {
    fatal("unknown pool id");
    return -1;
  }
  start = atomic_fetch_add_explicit(&g_pool_pick_cursor, 1,
                                    memory_order_relaxed) % (unsigned)count;
  for (i = 0; i < count; i++) {
    int id = base + (int)((start + (unsigned)i) % (unsigned)count);
    int d = atomic_load_explicit(&g_pools[id].depth, memory_order_relaxed);
    if (best < 0 || d < best_depth) {
      best = id;
      best_depth = d;
    }
  }
  return best;
}

int cvn_pool_at(int base, int idx) {
  if (base < 0 || idx < 0 || base > g_pool_count - 1 ||
      idx >= g_pool_count - base) {
    fatal("pool index out of range");
    return -1;
  }
  return base + idx;
}

/* --------------------------------------------------------------- watchdog --- */
/* Диагностика «фибра держит воркер»: если заход в run_task длится дольше
   порога CVN_WATCHDOG_MS, печатаем домен, воркер и последнюю точку в коде.
   По умолчанию выключен (иначе любой debug-бинарник писал бы в stderr и ломал
   сравнения stdout), в release не компилируется вовсе. Метка — статическая
   строка, положенная кодогенерацией (cvn_task_mark) перед вызовом, на обратном
   переходе цикла и в прологе spawn-обёртки. */

static const char *pool_name_of(int id) {
  cvn_pool *p = pool_of(id);
  return p != NULL ? p->name : "main";
}

/* Нарушение инварианта домена: сообщение с именами пулов (без имён такое
   падение ничего не объясняет). Фатальный исход — процесс и так завершается,
   поэтому буфер статический. */
static void fatal_pool_mismatch(int task_pool, int worker_pool) {
  static char buf[192];
  snprintf(buf, sizeof buf, "task of pool '%s' ran in pool '%s'",
           pool_name_of(task_pool), pool_name_of(worker_pool));
  fatal(buf);
}

/* id текущей фибры (поле struct cvn_fiber.id, заполняется при создании);
   вне фибер-задачи — -1. */
int cvn_fiber_current_id(void) {
  cvn_fiber *f = fiber_tls()->fiber;
  return f != NULL ? f->id : -1;
}

void cvn_task_mark(const char *where) {
  cvn_panic_note_mark(where);
  if (fiber_tls()->worker != NULL)
    atomic_store_explicit(&fiber_tls()->worker->busy_mark, where, memory_order_relaxed);
  if (fiber_tls()->task != NULL)
    atomic_store_explicit(&fiber_tls()->task->mark, where, memory_order_relaxed);
}

static const char *task_state_name(int s) {
  switch (s) {
    case CVN_TASK_READY:
      return "READY";
    case CVN_TASK_RUNNING:
      return "RUNNING";
    case CVN_TASK_WAITING:
      return "WAITING";
    case CVN_TASK_DONE:
      return "DONE";
    default:
      return "?";
  }
}

/* Снимок всех живых фибр для поля fibers отчёта: пул, воркер, состояние,
   последняя метка, на чём припаркована, использовано стека (POSIX). Реестр
   может быть занят другим потоком — тогда снимок пуст. */
static int fibers_snapshot(cvn_report_fiber *out, int max) {
  cvn_task *t;
  int n = 0;
  if (max <= 0)
    return 0;
  if (atomic_flag_test_and_set_explicit(&g_task_reg_lock,
                                        memory_order_acquire))
    return 0;
  for (t = g_task_reg; t != NULL && n < max; t = t->reg_next) {
    cvn_report_fiber *f = &out[n++];
    int state = task_state(t);
    f->pool = pool_name_of(t->pool);
    f->worker = t->worker_id;
    f->state = task_state_name(state);
    f->mark = atomic_load_explicit(&t->mark, memory_order_relaxed);
    f->wait = state == CVN_TASK_WAITING ? wait_kind_name(t->wait_kind) : NULL;
    f->stack_used = -1;
#ifndef _WIN32
    if (t->fiber != NULL && t->fiber->saved_sp != 0 &&
        t->fiber->stack_base != NULL) {
      uintptr_t base = (uintptr_t)t->fiber->stack_base;
      uintptr_t top = base + t->fiber->stack_len;
      uintptr_t sp = t->fiber->saved_sp;
      if (sp >= base && sp <= top)
        f->stack_used = (long long)(top - sp);
    }
#endif
  }
  atomic_flag_clear_explicit(&g_task_reg_lock, memory_order_release);
  return n;
}

#ifndef NDEBUG
/* Порог читается до старта воркеров (watchdog_begin), поток поднимается после
   них, поэтому порог и флаг остановки — атомарные: их читают и пишут разные
   потоки (TSan ловит обычный int как гонку). */
static _Atomic int g_watchdog_ms = 0;
static _Atomic int g_watchdog_stop = 0;
#ifdef _WIN32
static HANDLE g_watchdog_thread = NULL;
#else
static pthread_t g_watchdog_thread;
static int g_watchdog_thread_valid = 0;
#endif

static int watchdog_threshold(void) {
  return (int)atomic_load_explicit(&g_watchdog_ms, memory_order_relaxed);
}

static void watchdog_begin(cvn_worker *w) {
  if (watchdog_threshold() <= 0)
    return;
  atomic_store_explicit(&w->busy_mark, (const char *)NULL, memory_order_relaxed);
  atomic_store_explicit(&w->busy_reported, 0, memory_order_relaxed);
  atomic_store_explicit(&w->busy_since, now_us() / 1000, memory_order_relaxed);
}

static void watchdog_end(cvn_worker *w) {
  atomic_store_explicit(&w->busy_since, 0, memory_order_relaxed);
  atomic_store_explicit(&w->busy_mark, (const char *)NULL, memory_order_relaxed);
}

static void fibers_dump_stderr(void) {
  cvn_report_fiber fl[64];
  int n = fibers_snapshot(fl, 64);
  int i;
  fprintf(stderr, "cvn-fibers: live=%d\n", n);
  for (i = 0; i < n; i++) {
    fprintf(stderr,
            "cvn-fiber: pool=%s worker=%d state=%s mark=%s wait=%s "
            "stack_used=%lld\n",
            fl[i].pool != NULL ? fl[i].pool : "?", fl[i].worker,
            fl[i].state != NULL ? fl[i].state : "?",
            fl[i].mark != NULL ? fl[i].mark : "-",
            fl[i].wait != NULL ? fl[i].wait : "-", fl[i].stack_used);
  }
  fflush(stderr);
}

static void watchdog_report(int pool, int worker, int64_t elapsed_ms,
                            const char *mark) {
  char msg[192];
  cvn_panic_info info;
  snprintf(msg, sizeof msg, "watchdog: pool=%s worker=%d elapsed_ms=%lld",
           pool_name_of(pool), worker, (long long)elapsed_ms);
  info.pool = pool_name_of(pool);
  info.worker = worker;
  info.mark = mark;
  (void)cvn_report_write("watchdog", -1, msg, mark, &info);
}

static void watchdog_scan(void) {
  int i;
  int64_t now = now_us() / 1000;
  int threshold = watchdog_threshold();
  for (i = 0; i < g_worker_count; i++) {
    cvn_worker *w = &g_workers[i];
    int64_t since = atomic_load_explicit(&w->busy_since, memory_order_relaxed);
    int64_t reported;
    const char *mark;
    if (since == 0 || now - since < threshold)
      continue;
    reported = atomic_load_explicit(&w->busy_reported, memory_order_relaxed);
    if (reported == since)
      continue; /* про этот эпизод занятости уже сообщили */
    atomic_store_explicit(&w->busy_reported, since, memory_order_relaxed);
    mark = atomic_load_explicit(&w->busy_mark, memory_order_relaxed);
    cvn_stats_inc(CVN_ST_WATCHDOG_HITS);
    fprintf(stderr, "cvn-watchdog: pool=%s worker=%d elapsed_ms=%lld mark=%s\n",
            pool_name_of(w->pool), w->id, (long long)(now - since),
            mark != NULL ? mark : "-");
    fflush(stderr);
    /* Взаимный дамп всех живых фибр (кто на чём стоит) и машинный отчёт. */
    fibers_dump_stderr();
    watchdog_report(w->pool, w->id, now - since, mark);
  }
}

static void watchdog_sleep_ms(int ms) {
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  struct timespec ts;
  ts.tv_sec = ms / 1000;
  ts.tv_nsec = (long)(ms % 1000) * 1000000L;
  (void)nanosleep(&ts, NULL);
#endif
}

#ifdef _WIN32
static DWORD WINAPI watchdog_thread_proc(LPVOID p) {
  (void)p;
#else
static void *watchdog_thread_proc(void *p) {
  (void)p;
#endif
  for (;;) {
    int step = watchdog_threshold() / 4;
    if (step < 5)
      step = 5;
    if (step > 50)
      step = 50;
    watchdog_sleep_ms(step);
    if (atomic_load_explicit(&g_watchdog_stop, memory_order_acquire))
      break;
    watchdog_scan();
  }
  cvn_thread_tls_cleanup();
  return 0;
}

/* Читает CVN_WATCHDOG_MS. Вызывается до старта воркеров: порог нужен уже в
   первом run_task, иначе первые задачи не попали бы под наблюдение. */
static void watchdog_configure(void) {
  const char *v = getenv("CVN_WATCHDOG_MS");
  int ms = 0;
  if (v != NULL)
    ms = atoi(v);
  if (ms < 0)
    ms = 0;
  atomic_store_explicit(&g_watchdog_ms, ms, memory_order_relaxed);
  atomic_store_explicit(&g_watchdog_stop, 0, memory_order_relaxed);
}

static void watchdog_start_thread(void) {
  if (watchdog_threshold() <= 0)
    return;
#ifdef _WIN32
  g_watchdog_thread = CreateThread(NULL, 0, watchdog_thread_proc, NULL, 0, NULL);
  if (g_watchdog_thread == NULL)
    fatal("watchdog thread failed");
#else
  if (pthread_create(&g_watchdog_thread, NULL, watchdog_thread_proc, NULL) != 0)
    fatal("watchdog thread failed");
  g_watchdog_thread_valid = 1;
#endif
}

static void watchdog_stop(void) {
  if (watchdog_threshold() <= 0)
    return;
  atomic_store_explicit(&g_watchdog_stop, 1, memory_order_release);
#ifdef _WIN32
  if (g_watchdog_thread != NULL) {
    WaitForSingleObject(g_watchdog_thread, 5000);
    CloseHandle(g_watchdog_thread);
    g_watchdog_thread = NULL;
  }
#else
  if (g_watchdog_thread_valid) {
    pthread_join(g_watchdog_thread, NULL);
    g_watchdog_thread_valid = 0;
  }
#endif
  atomic_store_explicit(&g_watchdog_ms, 0, memory_order_relaxed);
}
#endif /* !NDEBUG */

#ifndef NDEBUG
#define CVN_WATCHDOG_BEGIN(w) watchdog_begin(w)
#define CVN_WATCHDOG_END(w) watchdog_end(w)
#else
#define CVN_WATCHDOG_BEGIN(w) ((void)0)
#define CVN_WATCHDOG_END(w) ((void)0)
#endif

static void run_task(cvn_worker *w, cvn_task *t) {
  cvn_fiber *f = NULL;
  cvn_pool *p;
  if (t == NULL || task_state_acquire(t) == CVN_TASK_DONE)
    return;
  /* Инвариант домена: задача исполняется только воркером своего пула. Он же
     ловит ошибку маршрутизации кросс-пулового spawn (этап 7.3). */
  if (t->pool != w->pool)
    fatal_pool_mismatch(t->pool, w->pool);
  p = pool_of(w->pool);
  if (g_serial_lane && !t->no_lock && (p == NULL || w->id != p->lane))
    fatal("serial task outside serial lane");
  if (t->stackless) {
    int *saved_completed = fiber_tls()->completed;
    int completed = 0;
    cvn_stats_inc((p != NULL && w->id == p->lane) ? CVN_ST_TASKS_RUN_SERIAL
                                                  : CVN_ST_TASKS_RUN_PARALLEL);
    if (t->pending)
      fatal("stale pending on resume");
    t->parked = 0;
    t->pending = 0;
    t->wait_kind = CVN_WAIT_NONE;
    task_state_set(t, CVN_TASK_RUNNING);
    t->worker_id = w->id;
    if (t->home < 0)
      t->home = w->id;
    CVN_WATCHDOG_BEGIN(w);
    fiber_tls()->task = t;
    cvn_panic_top_restore(t->panic_top);
    fiber_tls()->completed = &completed;
    task_trampoline_body(t, &completed);
    fiber_tls()->completed = saved_completed;
    fiber_tls()->task = NULL;
    CVN_WATCHDOG_END(w);
    task_release_ref(t);
    return;
  }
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
  cvn_stats_inc((p != NULL && w->id == p->lane) ? CVN_ST_TASKS_RUN_SERIAL
                                                : CVN_ST_TASKS_RUN_PARALLEL);
  task_enter(t);
  if (t->pending)
    fatal("stale pending on resume");
  t->parked = 0;
  t->pending = 0;
  t->wait_kind = CVN_WAIT_NONE;
  task_state_set(t, CVN_TASK_RUNNING);
  t->worker_id = w->id;
  if (t->home < 0)
    t->home = w->id;
  task_leave(t);
  /* Watchdog: эпизод занятости воркера. Метка обнуляется — задачу помечает
     либо её spawn-пролог, либо первый вызов внутри неё. */
  CVN_WATCHDOG_BEGIN(w);
  fiber_tls()->task = t;
  cvn_panic_top_restore(t->panic_top);
  {
    /* Куда finish_current отметит завершение. Указатель ставится на каждый
       запуск задачи и восстанавливается при возврате: пока задача припаркована,
       на этом же потоке успевают отработать другие задачи. */
    int *saved_completed = fiber_tls()->completed;
    if (t->stackless) {
      /* Задача, которая не паркуется: обычный вызов на стеке воркера. */
      int completed = 0;
      fiber_tls()->completed = &completed;
      task_trampoline_body(t, &completed);
    } else {
      fiber_tls()->completed = &f->completed;
      fiber_tls()->fiber = f;
#ifdef _WIN32
      SwitchToFiber(f->handle);
#else
#ifdef CVN_ASM_SWITCH
      if (g_fiber_context_asm)
        cvn_asm_switch(&w->sched_sp, f->asm_sp);
      else
#endif
        swapcontext(&w->sched_ctx, &f->ctx);
#endif
      fiber_tls()->fiber = NULL;
    }
    fiber_tls()->completed = saved_completed;
  }
  fiber_tls()->task = NULL;
  /* Задача вернула управление: с этой точки она больше не исполняется, и
     только теперь её можно считать припаркованной. Если разбудили раньше —
     pending поднят, и очередь пополняем здесь. Именно этого окна не хватало
     прежней заплатке «если READY и не в очереди — поставить»: она читала
     состояние без лока и при гонке ставила задачу в очередь дважды. */
  {
    int reenqueue = 0;
    int finished = 0;
    cvn_fiber *dead = NULL;
    task_enter(t);
    if (task_state(t) == CVN_TASK_DONE) {
      dead = t->fiber;
      t->fiber = NULL;
      finished = 1;
    } else {
      t->parked = 1;
      if (t->pending) {
        t->pending = 0;
        task_state_publish(t, CVN_TASK_READY);
        reenqueue = 1;
      }
    }
    task_leave(t);
    if (finished) {
      CVN_WATCHDOG_END(w);
      if (dead != NULL)
        fiber_release(w, dead);
      task_release_ref(t);
      return;
    }
    if (reenqueue)
      enqueue_ready_locked(t);
  }
  CVN_WATCHDOG_END(w);
}

static void worker_loop(cvn_worker *w) {
  fiber_tls()->worker = w;
  for (;;) {
    cvn_task *t;
    cvn_pool *p = pool_of(w->pool);
    if (atomic_load_explicit(&g_barrier_req, memory_order_acquire) != 0)
      worker_barrier_park(w);
    if (atomic_load_explicit(&g_stop, memory_order_acquire))
      break;
    t = pop_runnext_locked(w);
    if (t == NULL)
      t = pop_local_locked(w);
    if (t == NULL && p != NULL && !lane_is_pinned(w, p))
      t = pop_pool_locked(p);
    if (t == NULL) {
      if (atomic_load_explicit(&g_stop, memory_order_acquire))
        break;
      t = pop_locked(w);
    }
    if (t == NULL) {
      int spin;
      /* Спин-фаза: коротко опрашиваем собственную деку/слот без спящего
         состояния и без захвата g_lock. Общую очередь/кражу проверяем один
         раз после спина через pop_locked, чтобы не устраивать толчею на
         локах пула и g_lock при простое. */
      for (spin = 0; spin < CVN_SLEEP_SPIN; spin++) {
        cpu_relax();
        if (atomic_load_explicit(&g_stop, memory_order_acquire))
          break;
        t = pop_runnext_locked(w);
        if (t == NULL)
          t = pop_local_locked(w);
        if (t != NULL)
          break;
      }
      if (t == NULL)
        t = pop_locked(w);
    }
    if (t == NULL) {
      /* Сон без удержания g_lock: воркер ждёт на своём событии/семафоре.
         sleeping выставляется до повторной проверки очередей, поэтому
         пробуждение, пришедшее после проверки, не теряется. */
      atomic_store_explicit(&w->sleeping, 1, memory_order_seq_cst);
      if (p != NULL)
        atomic_fetch_add_explicit(&p->sleeping, 1, memory_order_seq_cst);
      for (;;) {
        if (atomic_load_explicit(&g_stop, memory_order_acquire))
          break;
        if (atomic_load_explicit(&g_barrier_req, memory_order_acquire) != 0)
          break;
        t = pop_runnext_locked(w);
        if (t == NULL)
          t = pop_local_locked(w);
        if (t == NULL && p != NULL && !lane_is_pinned(w, p))
          t = pop_pool_locked(p);
        if (t == NULL)
          t = pop_locked(w);
        if (t != NULL)
          break;
        if (!worker_wait_idle(w, CVN_IDLE_WAIT_MS))
          cvn_stats_inc(CVN_ST_IDLE_WAKES);
      }
      if (p != NULL)
        atomic_fetch_sub_explicit(&p->sleeping, 1, memory_order_seq_cst);
      atomic_store_explicit(&w->sleeping, 0, memory_order_seq_cst);
      if (t == NULL)
        continue;
    }
    if (cvn_sample_enabled() && ((++w->sample_gate & 63u) == 0u)) {
      const char *mark =
          t != NULL ? (const char *)atomic_load_explicit(&t->mark,
                                                         memory_order_relaxed)
                    : NULL;
      cvn_sample_worker_tick(w->id, mark);
    }
    run_task(w, t);
    if (w->id == 0 && g_root != NULL &&
        task_state_acquire(g_root) == CVN_TASK_DONE) {
      atomic_store_explicit(&g_stop, 1, memory_order_release);
      {
        int i;
        for (i = 0; i < g_worker_count; i++)
          worker_wakeup(&g_workers[i]);
      }
      break;
    }
  }
}

/* ---------------------------------------------------------------- поток --- */

#ifdef _WIN32
static DWORD WINAPI worker_thread_proc(LPVOID p) {
  cvn_worker *w = (cvn_worker *)p;
  fiber_tls()->worker = w;
  w->sched_handle = ConvertThreadToFiberEx(NULL, FIBER_FLAG_FLOAT_SWITCH);
  if (w->sched_handle == NULL)
    fatal("ConvertThreadToFiberEx failed");
  w->sched = (cvn_fiber *)calloc(1, sizeof *w->sched);
  if (w->sched == NULL)
    fatal("sched fiber allocation failed");
  w->sched->handle = w->sched_handle;
  worker_loop(w);
  ConvertFiberToThread();
  cvn_thread_tls_cleanup();
  return 0;
}
#else
static void *worker_thread_proc(void *p) {
  cvn_worker *w = (cvn_worker *)p;
  fiber_tls()->worker = w;
  w->sched = (cvn_fiber *)calloc(1, sizeof *w->sched);
  if (w->sched == NULL)
    fatal("sched allocation failed");
  worker_loop(w);
  cvn_thread_tls_cleanup();
  return NULL;
}
#endif

static void workers_start(int count, int stack_kb) {
  int i;
  g_worker_count = count;
  g_stack_kb = stack_kb > 0 ? stack_kb : CVN_DEFAULT_STACK_KB;
  g_workers = (cvn_worker *)cvn_aligned_alloc((size_t)count * sizeof *g_workers);
  if (g_workers == NULL)
    fatal("workers allocation failed");
  memset(g_workers, 0, (size_t)count * sizeof *g_workers);
  for (i = 0; i < count; i++) {
    g_workers[i].id = i;
    g_workers[i].pool = worker_pool_of(i);
    atomic_flag_clear(&g_workers[i].deck_lock);
    g_workers[i].ring_buf =
        (cvn_task **)calloc(CVN_LOCAL_RING, sizeof *g_workers[i].ring_buf);
    if (g_workers[i].ring_buf == NULL)
      fatal("worker ring allocation failed");
    atomic_store_explicit(&g_workers[i].ring_top, 0, memory_order_relaxed);
    atomic_store_explicit(&g_workers[i].ring_bottom, 0, memory_order_relaxed);
    atomic_store_explicit(&g_workers[i].sleeping, 0, memory_order_relaxed);
    if (!worker_wait_init(&g_workers[i]))
      fatal("worker wait init failed");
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

/* Раскладка пулов по воркерам: main первым непрерывным диапазоном, остальные
   в порядке объявления. Лейн пула — его первый воркер. Сумма размеров уже
   проверена (extra + 1 <= CVN_MAX_WORKERS), main получает остаток. */
static void pools_setup(const cvn_pool_spec *specs, int count,
                        int total_workers) {
  int i;
  int extra = 0;
  int first = 0;
  if (count <= 0 || specs == NULL)
    count = 1;
  memset(g_family_count, 0, sizeof g_family_count);
  g_pools = (cvn_pool *)calloc((size_t)CVN_MAX_POOLS, sizeof *g_pools);
  if (g_pools == NULL)
    fatal("pools allocation failed");
  g_pool_count = count;
  g_pools[0].name = "main";
  for (i = 1; i < count; i++) {
    if (specs[i].name == NULL || specs[i].name[0] == '\0')
      fatal("pool without name");
    g_pools[i].name = specs[i].name;
    g_pools[i].size = specs[i].size > 0 ? (int)specs[i].size : 1;
    extra += g_pools[i].size;
  }
  g_pools[0].size = total_workers - extra;
  if (g_pools[0].size < 1)
    g_pools[0].size = 1;
  for (i = 0; i < count; i++) {
    g_pools[i].id = i;
    g_pools[i].first = first;
    g_pools[i].lane = first;
    g_pools[i].ready_head = NULL;
    g_pools[i].ready_tail = NULL;
    atomic_flag_clear(&g_pools[i].lock);
    atomic_store_explicit(&g_pools[i].sleeping, 0, memory_order_relaxed);
    atomic_store_explicit(&g_pools[i].wake_cursor, 0, memory_order_relaxed);
    atomic_store_explicit(&g_pools[i].depth, 0, memory_order_relaxed);
    first += g_pools[i].size;
  }
}

static int worker_pool_of(int worker_id) {
  int i;
  for (i = 0; i < g_pool_count; i++) {
    if (worker_id >= g_pools[i].first &&
        worker_id < g_pools[i].first + g_pools[i].size)
      return i;
  }
  return 0;
}

/* Контекст паники и cvn-report.json для cvnrt_panic.c: пул и воркер текущего
   потока. Регистрируется здесь, чтобы cvnrt_panic.c не ссылался на
   cvnrt_fiber.c и fiber-рантайм не попадал в сборки, которым он не нужен. */
static void panic_info(cvn_panic_info *out) {
  int pool = cvn_pool_id();
  int worker = cvn_worker_id();
  out->pool = pool >= 0 ? cvn_pool_name(pool) : NULL;
  out->worker = worker;
}

cvn_error cvn_exec_run_pools(cvn_threads_mode mode, cvn_main_fn fn, int workers,
                             int stack_kb, const cvn_pool_spec *pools,
                             int pool_count) {
  cvn_root_env *re;
  cvn_task *root;
  cvn_error result;
  int i;

  if (mode == CVN_THREADS_OS)
    fatal("threads mode must not use the fiber executor");
  if (mode == CVN_THREADS_OFF)
    return fn();
  g_serial_lane = (mode == CVN_THREADS_FIBER) ? 1 : 0;
#if !defined(_WIN32) && defined(CVN_ASM_SWITCH)
  if (!g_fiber_context_set) {
    const char *ctx = getenv("CVN_FIBER_CONTEXT");
    if (ctx != NULL && strcmp(ctx, "asm") == 0)
      g_fiber_context_asm = 1;
  }
#endif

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
  /* Домены забирают воркеров из общего пула: main обязан получить хотя бы
     одного, поэтому общее число поднимается до суммы объявленных размеров. */
  if (pools != NULL && pool_count > 1) {
    int extra = 0;
    for (i = 1; i < pool_count; i++) {
      int s = pools[i].size > 0 ? (int)pools[i].size : 1;
      extra += s;
    }
    if (extra + 1 > CVN_MAX_WORKERS)
      fatal("too many pool workers");
    if (workers < extra + 1)
      workers = extra + 1;
  }

  cvn_panic_set_info_fn(panic_info);
  cvn_report_set_fibers_fn(fibers_snapshot);
  cvn_stats_init();
  g_stop = 0;
  g_root = NULL;
  g_timer_count = 0;
  g_cmd_head = NULL;
  g_cmd_tail = NULL;
  g_cmd_freelist = NULL;
  pools_setup(pools, pool_count, workers);

  /* Ресурсы loop'а (epoll/eventfd/IOCP/хеш fd) готовятся до старта воркеров:
     иначе первый же припарковавшийся воркер поставил бы команду в loop, у
     которого ещё нет ни epoll'а, ни wake-fd. Сам поток loop'а стартует после
     воркеров, как и раньше. */
  loop_prepare();
  /* Порог watchdog'а нужен уже первому run_task, поэтому читается до старта
     воркеров; поток наблюдения поднимается после них (ему нужен
     g_worker_count). */
#ifndef NDEBUG
  watchdog_configure();
#endif
  workers_start(workers, stack_kb);
  loop_start_thread();
#ifndef NDEBUG
  watchdog_start_thread();
#endif

  re = (cvn_root_env *)calloc(1, sizeof *re);
  if (re == NULL)
    fatal("root env allocation failed");
  re->fn = fn;
  root = task_alloc(root_entry, re, (int64_t)sizeof *re,
                    (int64_t)sizeof(cvn_error), 0,
                    CVN_RESULT_OPAQUE_KIND, 0, 0, 0);
  free(re);
  root->home = 0;
  root->worker_id = 0;
  atomic_fetch_add_explicit(&g_pools[0].depth, 1, memory_order_relaxed);
  g_root = root;
  enqueue_local_locked(&g_workers[0], root);

  worker_loop(&g_workers[0]);

  atomic_store_explicit(&g_stop, 1, memory_order_release);
  for (i = 0; i < g_worker_count; i++)
    worker_wakeup(&g_workers[i]);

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
  for (i = 0; i < g_worker_count; i++) {
    fiber_pool_drain(&g_workers[i]);
    task_pool_drain(&g_workers[i]);
    free(g_workers[i].ring_buf);
    g_workers[i].ring_buf = NULL;
  }
  free(g_timers);
  g_timers = NULL;

  /* Watchdog гасится до stats: его поток не должен писать в stderr после
     сводки. */
#ifndef NDEBUG
  watchdog_stop();
#endif

  if (g_workers[0].sched != NULL)
    free(g_workers[0].sched);
#ifdef _WIN32
  ConvertFiberToThread();
#endif
  cvn_stats_print(stderr, g_worker_count, g_stack_kb);
  cvn_stats_write_json(g_worker_count, g_stack_kb);

  for (i = 0; i < g_worker_count; i++)
    worker_wait_destroy(&g_workers[i]);
  cvn_aligned_free(g_workers);
  g_workers = NULL;
  g_worker_count = 0;
  free(g_pools);
  g_pools = NULL;
  g_pool_count = 0;
  fiber_tls()->worker = NULL;
  fiber_tls()->task = NULL;
  return result;
}

cvn_error cvn_exec_run_mode(cvn_threads_mode mode, cvn_main_fn fn, int workers,
                            int stack_kb) {
  return cvn_exec_run_pools(mode, fn, workers, stack_kb, NULL, 0);
}

/* Legacy-вход: параллельное исполнение без serial-lane (C-юниты). */
cvn_error cvn_exec_run(cvn_main_fn fn, int workers, int stack_kb) {
  return cvn_exec_run_mode(CVN_THREADS_TASKS, fn, workers, stack_kb);
}
