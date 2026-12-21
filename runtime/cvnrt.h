/*
 * cvnrt.h — минимальный рантайм Convulsions (system profile, MVP).
 *
 * ABI (0.31): ошибка уплотнена до 8 байт.
 *   cvn_allocator : 16 байт  {vtable, state}
 *   cvn_string    : 40 байт  {ptr, len, cap, alloc}
 *   cvn_error     : 8 байт   {code, origin, detail}
 */
#ifndef CVNRT_H
#define CVNRT_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

/* «Функция не возвращает управление» без привязки к C11/C++ в публичных
   заголовках (cvn_panic_cstr и подобные). */
#if !defined(CVN_NORETURN)
#  if defined(__cplusplus)
#    define CVN_NORETURN [[noreturn]]
#  elif defined(__STDC_VERSION__) && (__STDC_VERSION__ >= 201112L)
#    define CVN_NORETURN _Noreturn
#  else
#    define CVN_NORETURN
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Коды ошибок; порядок совпадает с docs/DESIGN.md §5.1. */
enum {
  CVN_OK             = 0,
  CVN_ERR_OOM        = 1,
  CVN_ERR_NO_ALLOC   = 2,
  CVN_ERR_INVALID    = 3,
  CVN_ERR_BAD_ALIGN  = 4,
  CVN_ERR_BOUNDS     = 5,
  CVN_ERR_IO         = 6,
  CVN_ERR_EOF        = 7,
  CVN_ERR_CANCELLED  = 8,
  CVN_ERR_TASK       = 9,
  CVN_ERR_CLOSED     = 10,
  CVN_ERR_WOULD_BLOCK = 11,
  CVN_ERR_TIMEOUT    = 12,
  CVN_ERR_PANIC      = 13,
  CVN_ERR_CUSTOM     = 0x1000
};

typedef struct cvn_allocator_vtable cvn_allocator_vtable;

typedef struct cvn_allocator {
  const cvn_allocator_vtable *vtable;
  void *state;
} cvn_allocator;

struct cvn_allocator_vtable {
  uint32_t abi_version;
  uint32_t flags; /* bit0: alloc зануляет; bit2: потокобезопасен */
  const char *name;
  void *(*alloc)(void *state, size_t size, size_t align);
  void *(*realloc)(void *state, void *oldp, size_t old_size,
                   size_t new_size, size_t align);
  void  (*free)(void *state, void *p, size_t size);
  /* abi_version >= 2: освобождение состояния и отладочные теги. */
  void  (*destroy)(void *state);
  void  (*tag)(void *state, const char *tag, const char *where);
};

/* NUL-инвариант: ptr[len] == '\0', cap >= len + 1. */
typedef struct cvn_string {
  char *ptr;
  int64_t len;
  int64_t cap;
  cvn_allocator alloc;
} cvn_string;

/* UTF-16: code units uint16_t, NUL-инвариант ptr[len] == 0,
   cap — размер буфера в байтах (>= (len + 1) * 2). */
typedef struct cvn_wstring {
  uint16_t *ptr;
  int64_t len;
  int64_t cap;
  cvn_allocator alloc;
} cvn_wstring;

/* Валидная пустая строка: ptr[len] == '\0', cap = 1, аллокатор нулевой. */
extern const cvn_string cvn_str_empty;

/* Пустая UTF-16-строка: ptr[len] == 0, cap = 2, аллокатор нулевой. */
extern const cvn_wstring cvn_wstr_empty;

/* Часть форматированного вывода: текст, целое, bool или строка.
   Массив частей собирает кодогенератор `print`; аллокаций нет. */
typedef struct cvn_print_part {
  int32_t kind; /* 0 — текст, 1 — int, 2 — bool, 3 — string */
  int64_t i;
  const char *ptr;
  int64_t len;
} cvn_print_part;

cvn_print_part cvn_pp_text(const char *p, int64_t n);
cvn_print_part cvn_pp_int(int64_t v);
cvn_print_part cvn_pp_bool(bool v);
cvn_print_part cvn_pp_str(cvn_string s);

/* Ошибка: 8 байт. `origin` — индекс в таблице происхождения (0 = нет),
   `detail` — 32-битная нагрузка (errno/WinError/смещение/0). Поля читаются
   через accessor'ы: тип `code` сужен до uint16_t, прямой доступ из старого
   C-кода несовместим по ABI. */
typedef struct cvn_error {
  uint16_t code;
  uint16_t origin;
  int32_t detail;
} cvn_error;

static inline int32_t cvn_error_code(cvn_error e) { return (int32_t)e.code; }
static inline uint32_t cvn_error_origin(cvn_error e) {
  return (uint32_t)e.origin;
}
static inline int32_t cvn_error_detail(cvn_error e) { return e.detail; }

/* Таблица происхождения: генерируется компилятором, регистрируется при старте.
   Индекс 0 — «нет происхождения» (ошибки рантайма: await, panic, errno). */
typedef struct cvn_errdiag {
  const char *origin;  /* "file:line" — готовая статическая строка */
  const char *message; /* NULL — стандартное сообщение по коду */
} cvn_errdiag;

/* Встроенная карта процедур (cvn-map-1): заполняется кодогенератором при
   lineMapEnabled (debug по умолчанию, --line-map в release) и регистрируется
   из main/библиотечной инициализации. Запись с cname == NULL — маркер конца
   модуля: addr сразу за последней процедурой модуля. Рантайм расшифровывает
   по этой таблице адреса backtrace (procedure at file:line). */
typedef struct cvn_map_proc {
  const void *addr;
  const char *cname;
  const char *file;
  int line;
} cvn_map_proc;
void cvn_rt_set_map_table(const cvn_map_proc *procs, int count);
/* n-я процедура образа (порядок cgen: модули по имени, процедуры как в
   модуле); NULL, если карты нет или n вне диапазона. Нужна процедурным
   таймерам: id в cvn_prof_enter/exit — это номер процедуры в этой карте. */
const cvn_map_proc *cvn_rt_map_proc(int n);

/* Hot-allocations (поле hotAllocations в cvn-stats.json): топ сайтов
   аллокаций debug-аллокатора — число и байты за всю жизнь процесса.
   Заполняет cvn_dbg_hot_snapshot (cvnrt_debug.c, weak в cvnrt_stats.c). */
typedef struct cvn_stats_hot_alloc {
  const char *site;
  const char *tag;
  unsigned long long count;
  unsigned long long bytes;
} cvn_stats_hot_alloc;

/* !string */
typedef struct cvn_result_string {
  uint32_t tag;
  uint32_t _pad;
  union {
    cvn_string ok;
    cvn_error err;
  } u;
} cvn_result_string;

/* !wstring */
typedef struct cvn_result_wstring {
  uint32_t tag;
  uint32_t _pad;
  union {
    cvn_wstring ok;
    cvn_error err;
  } u;
} cvn_result_wstring;

/* !Rune (uint32_t) и !int — канонические типы: cgen их не дублирует. */
typedef struct cvn_result_u32 {
  uint32_t tag;
  uint32_t _pad;
  union {
    uint32_t ok;
    cvn_error err;
  } u;
} cvn_result_u32;

typedef struct cvn_result_i64 {
  uint32_t tag;
  uint32_t _pad;
  union {
    int64_t ok;
    cvn_error err;
  } u;
} cvn_result_i64;

/* !ptr T — указатель (в C хранится как void*, конверсия в T* неявная). */
typedef struct cvn_result_ptr {
  uint32_t tag;
  uint32_t _pad;
  union {
    void *ok;
    cvn_error err;
  } u;
} cvn_result_ptr;

cvn_allocator     cvn_null_allocator(void);
cvn_allocator     cvn_c_allocator(void);
cvn_allocator     cvn_page_allocator(void);
cvn_allocator     cvn_fixed_allocator(void *buf, int64_t size);
cvn_allocator     cvn_arena_allocator(cvn_allocator backing, int64_t chunk);
cvn_allocator     cvn_stack_allocator(cvn_allocator backing, int64_t size);
cvn_allocator     cvn_debug_allocator(cvn_allocator backing);

cvn_result_ptr    cvn_alloc_bytes(cvn_allocator a, int64_t n);
cvn_result_ptr    cvn_alloc_aligned(cvn_allocator a, int64_t n, int64_t align);
cvn_result_ptr    cvn_alloc_tagged(cvn_allocator a, int64_t n, int64_t align,
                                   const char *tag, const char *where);
cvn_result_ptr    cvn_alloc_zeroed(cvn_allocator a, int64_t n);
cvn_result_ptr    cvn_realloc_bytes(cvn_allocator a, void *p, int64_t oldn,
                                    int64_t newn);
cvn_result_ptr    cvn_realloc_aligned(cvn_allocator a, void *p, int64_t oldn,
                                      int64_t newn, int64_t align);
void              cvn_free_bytes(cvn_allocator a, void *p, int64_t n);
/* free с сайтом вызова: debug-аллокатор печатает его в отчёте о повторном
 * освобождении. Для остальных аллокаторов where игнорируется. */
void              cvn_free_tagged(cvn_allocator a, void *p, int64_t n,
                                  const char *where);
/* Проверка destroy по адресу, который уже вернулся аллокатору. Вызывается
 * только из debug-сборки (см. сгенерированный C); на не-debug указателях
 * (стек, статика) ничего не делает. */
void              cvn_dbg_check_destroy(void *p, const char *type_name,
                                        const char *where);
/* Контракт destroy: ровно один раз. В debug объект после уничтожения
 * заполняется отравой, а вход в destroy проверяет её и завершает процесс
 * кодом 3. В release проверок и заполнения нет: объект после destroy
 * не используется. */
void              cvn_dbg_destroy_site(const char *where);
void              cvn_dbg_destroy_begin(void *p, int64_t size,
                                        const char *type_name);
void              cvn_dbg_destroy_end(void *p, int64_t size,
                                      const char *type_name);

void              cvn_fixed_reset(cvn_allocator a);
void              cvn_fixed_destroy(cvn_allocator a);
void              cvn_arena_reset(cvn_allocator a);
void              cvn_arena_destroy(cvn_allocator a);
/* Трафик arenaAllocator: запрошенные байты и число выделений всего и с
   последнего reset (для не-арены — 0). Отчёт при reset/destroy печатается
   при CVN_ARENA_STATS=1. */
int64_t           cvn_arena_traffic(cvn_allocator a);
int64_t           cvn_arena_alloc_count(cvn_allocator a);
int64_t           cvn_arena_traffic_since_reset(cvn_allocator a);
int64_t           cvn_stack_mark(cvn_allocator a);
void              cvn_stack_reset(cvn_allocator a, int64_t mark);
void              cvn_stack_destroy(cvn_allocator a);
/* trackingAllocator: обёртка над аллокатором, считающая живые блоки и байты,
   суммарный трафик, пик и сайты аллокаций (метки cvn_alloc_tagged). */
cvn_allocator     cvn_tracking_allocator(cvn_allocator backing, cvn_string label);
int64_t           cvn_tracking_live_blocks(cvn_allocator a);
int64_t           cvn_tracking_live_bytes(cvn_allocator a);
int64_t           cvn_tracking_total_bytes(cvn_allocator a);
int64_t           cvn_tracking_peak_bytes(cvn_allocator a);
const char       *cvn_tracking_label(cvn_allocator a);
/* Сводка в stderr: label, живые/трафик/пик, топ-N сайтов по байтам. */
void              cvn_tracking_report(cvn_allocator a);

bool              cvn_debug_check(cvn_allocator a);
int64_t           cvn_debug_report(cvn_allocator a);
/* Бюджет памяти debug-аллокатора: bytes > 0 — максимум живых байт,
   превышение фатально (exit 3 + cvn-report.json); bytes <= 0 снимает лимит. */
void              cvn_alloc_limit(cvn_allocator a, int64_t bytes);
void              cvn_debug_fail_on_leak(cvn_allocator a);
void              cvn_debug_destroy(cvn_allocator a);
void              cvn_debug_global_init(void);
void              cvn_allocator_destroy(cvn_allocator *a);

bool              cvn_is_aligned(void *p, int64_t align);
bool              cvn_is_null_ptr(void *p);
int64_t           cvn_ptr_addr(void *p);
void              cvn_mem_fill(void *p, uint8_t v, int64_t n);
void              cvn_mem_copy(void *dst, void *src, int64_t n);
uint8_t           cvn_mem_byte(void *p, int64_t i);
void              cvn_mem_set_byte(void *p, int64_t i, uint8_t v);

/* --- Fiber executor: задачи, пул воркеров, event loop ------------------ */

typedef struct cvn_task cvn_task;
typedef void (*cvn_task_fn)(void *env);
typedef cvn_error (*cvn_main_fn)(void);

enum { CVN_IO_READ = 1, CVN_IO_WRITE = 2, CVN_IO_ERR = 4 };

/* Модель потоков программы (числа синхронизированы с cvnc/threads.nim). */
typedef enum {
  CVN_THREADS_FIBER = 0,
  CVN_THREADS_TASKS = 1,
  CVN_THREADS_OS = 2,
  CVN_THREADS_OFF = 3
} cvn_threads_mode;

cvn_task *cvn_task_spawn(cvn_task_fn fn, const void *env,
                         int64_t env_size, int64_t result_size);
cvn_task *cvn_task_spawn_ex(cvn_task_fn fn, const void *env,
                            int64_t env_size, int64_t result_size,
                            int32_t no_lock);

/* Вид буфера результата задачи: нужен, чтобы panic внутри задачи вернулся
   через await как error.Panic, а не завершил процесс. Задачи, порождённые
   кодогенератором, всегда ERROR_KIND (!void) или TAGGED_KIND (cvn_result_*);
   OPAQUE_KIND — корневая задача, C-код и всё, что порождено через
   cvn_task_spawn/cvn_task_spawn_ex (там сохраняется прежняя семантика). */
enum {
  CVN_RESULT_ERROR_KIND = 0,  /* !void: cvn_error по смещению 0 */
  CVN_RESULT_TAGGED_KIND = 1, /* cvn_result_*: tag=1, ошибка по смещению 8 */
  CVN_RESULT_OPAQUE_KIND = 2  /* раскладка неизвестна */
};

/* Смещение поля err в сгенерированных cvn_result_*:
   {uint32_t tag; uint32_t _pad; union { T ok; cvn_error err; } u;}. */
#define CVN_RESULT_ERR_OFFSET 8

/* stackless: тело доказано не паркуется (чистый калибр) — задача исполняется
   прямым вызовом на стеке воркера, без фибры. Ставить 1 можно только из
   кодогенератора, где это следует из анализа эффектов.
   pool: домен-пул задачи (этап 7). -1 — наследовать пул порождающей задачи;
   иначе id объявленного пула (0 — main). Задача исполняется только воркером
   своего пула, нарушение — фатальная ошибка рантайма. */
cvn_task *cvn_task_spawn_typed(cvn_task_fn fn, const void *env,
                               int64_t env_size, int64_t result_size,
                               int32_t no_lock, int32_t result_kind,
                               int32_t stackless, int32_t detached,
                               int32_t pool);

/* Освобождение хендла задачи. Хендл линеен: после обработки результата
   `await` его нужно освободить ровно один раз. Отсоединённые задачи
   (`discard spawn`) освобождаются рантаймом сами и release не требуют.
   Без release запись живёт до завершения процесса (не падение, но утечка). */
void      cvn_task_release(cvn_task *t);

/* Сколько записей задач живо прямо сейчас (включая корневую). После того как
   все хендлы отпущены, остаётся 1 — корневая задача. Полезно для проверки
   отсутствия утечки. */
int64_t   cvn_task_live_count(void);
void      cvn_task_finish_current(const void *result, int64_t result_size);
void     *cvn_task_await(cvn_task *t);
void      cvn_sleep_ms(int64_t ms);
void      cvn_task_yield(void);

/* Fiber-aware строковый канал (v0.12). */
cvn_result_ptr    cvn_channel_new(cvn_allocator a, int64_t capacity);
cvn_error         cvn_channel_send(void *state, cvn_string value);
cvn_result_string cvn_channel_recv(void *state);
void              cvn_channel_close(void *state);
void              cvn_channel_free(void *state);

/* Typed-array helpers для seq[T]. */
cvn_result_ptr    cvn_seq_alloc(cvn_allocator a, int64_t bytes,
                                int64_t align);
cvn_result_ptr    cvn_seq_realloc(cvn_allocator a, void *p,
                                  int64_t old_bytes, int64_t new_bytes,
                                  int64_t align);
void              cvn_seq_free(cvn_allocator a, void *p, int64_t bytes);
void              cvn_seq_destroy_ptr(void *seqp, int64_t elemSize, void (*elemDestroy)(void *));
void              cvn_seq_destroy_ptr_objs(void *seqp, int64_t ptrSize, int64_t objSize, void (*objDestroy)(void *));
void             *cvn_null_ptr(void);
int       cvn_worker_id(void);
cvn_error cvn_error_make(int32_t code);
/* Ошибка с происхождением: origin — индекс в зарегистрированной таблице. */
cvn_error cvn_error_make_at(int32_t code, uint16_t origin);
/* POSIX: ждать готовность дескриптора (epoll). Windows: сокеты работают через
   IOCP, поэтому функция осталась legacy-совместимостью — опрашивает
   готовность кооперативно, уступая воркер между проверками. */
int       cvn_task_wait_fd(int fd, uint32_t events);
void      cvn_task_notify_fd_close(int fd);
cvn_task *cvn_task_current(void);
void     *cvn_task_panic_top(void);
void      cvn_task_panic_set_top(void *frame);

cvn_error cvn_exec_run(cvn_main_fn fn, int workers, int stack_kb);
cvn_error cvn_exec_run_mode(cvn_threads_mode mode, cvn_main_fn fn,
                            int workers, int stack_kb);
/* Выбор переключателя контекста POSIX: 0 — ucontext (по умолчанию),
   1 — рукописный asm x86-64. На Windows и не-x86-64 игнорируется. */
void cvn_exec_set_context_mode(int use_asm);

/* Режим «крадущие лейны»: при 1 serial-lane пула может брать общую очередь и
   красть параллельные задачи, оставаясь единственным исполнителем impure-
   задач своего домена. По умолчанию 0 (поведение tmFiber не меняется). */
void cvn_exec_set_stealing_lanes(int enabled);

/* Число потоков event loop (сейчас Windows: несколько GQCS на одном IOCP; 1..16). */
void cvn_exec_set_loop_workers(int count);

/* Домены-пулы (этап 7). Таблица объявляется кодогенератором: пул 0 — main
   (size игнорируется, ему достаётся остаток воркеров), остальные получают
   size воркеров каждый (0 трактуется как 1). Общее число воркеров —
   max(workers, 1 + сумма размеров), верхняя граница CVN_MAX_WORKERS. */
typedef struct cvn_pool_spec {
  const char *name;
  int32_t size;
} cvn_pool_spec;

cvn_error cvn_exec_run_pools(cvn_threads_mode mode, cvn_main_fn fn, int workers,
                             int stack_kb, const cvn_pool_spec *pools,
                             int pool_count);

/* Домен текущей задачи/воркера; -1 вне исполнителя. */
int         cvn_pool_id(void);
int         cvn_pool_count(void);
int         cvn_pool_size(int id);        /* -1, если пула нет */
const char *cvn_pool_name(int id);        /* NULL, если пула нет */
/* Автобаланс по семейству [base, base+count): минимальный depth, при
   равенстве — round-robin курсор. Некорректный диапазон — фатальная ошибка. */
int         cvn_pool_pick(int base, int count);
/* Жёсткий индекс в семействе: base + idx; выход за границы — фатальная ошибка. */
int         cvn_pool_at(int base, int idx);
/* Наблюдаемость домена: атомарный depth пула (-1, если пула нет) и сумма
   по всем пулам; для cvn-stats и отладки. */
int         cvn_pool_depth(int id);
long long   cvn_pool_depth_total(void);
/* Динамическое семейство доменов: материализуется в main до первых spawn;
   забирает count воркеров из хвоста main. */
void        cvn_pool_configure(int base, int count, const char *name);
int         cvn_pool_family_count(int base);

/* «Точка в коде» для watchdog (debug): дешёвый store статической строки.
   В release кодогенератор метки не emit-ит, вызов становится no-op. */
void        cvn_task_mark(const char *where);
/* Паника: запомнить последнюю метку (вызывает cvn_task_mark) и подключить
   провайдера контекста фибры (регистрирует исполнитель, если слинкован).
   Так cvnrt_panic.c не зависит от cvnrt_fiber.c в release-сборках. */
void        cvn_panic_note_mark(const char *where);
/* Контекст фибры для паники и cvn-report.json: пул, воркер, последняя метка.
   Провайдер регистрирует исполнитель фибр, если он слинкован. */
typedef struct cvn_panic_info_s {
  const char *pool;   /* имя пула; NULL вне исполнителя */
  int worker;         /* номер воркера; -1 вне исполнителя */
  const char *mark;   /* последняя метка cvn_task_mark; NULL или "" */
} cvn_panic_info;
typedef void (*cvn_panic_info_fn)(cvn_panic_info *out);
void        cvn_panic_set_info_fn(cvn_panic_info_fn fn);
/* Заполнить контекст текущего потока: mark всегда, pool/worker — если
   исполнитель слинкован и зарегистрировал провайдера. */
void        cvn_panic_get_info(cvn_panic_info *out);

/* --- Трассировка событий (CVN_TRACE=1) ------------------------------------
 * Кольцо фиксированного размера (128 записей, в отчёт попадают последние
 * 100): spawn, park/unpark, fd_wait, отправка/приём канала и крупные
 * аллокации debug-аллокатора (>= 64 КиБ). Включение читается из CVN_TRACE
 * один раз при первом обращении (не "0"/"false"/"off"); пока выключено,
 * cvn_trace_event сразу возвращается. Память не выделяется; запись хвоста
 * trace[] в cvn-report.json — последние 100 событий с временем в мкс от
 * первого обращения. Предназначено, чтобы агент видел, что происходило перед
 * зависанием, без внешней трассировки. */
int         cvn_trace_enabled(void);
void        cvn_trace_event(const char *kind, const char *detail);

/* --- Онлайн-наблюдение (CVN_SNAPSHOT_ENABLE=1) -----------------------------
 * Нить-наблюдатель читает cvnctl.json из CVN_REPORT_DIR, пишет PID в
 * cvn-pid.txt и снимает cvn-mem-1/cvn-prof-1 без остановки программы.
 * cvn_diag_* — программный API модуля core/diag. */
typedef struct cvn_mem_totals {
  unsigned long long liveBlocks;
  unsigned long long liveBytes;
  unsigned long long peakBytes;
  unsigned long long totalBytes;
} cvn_mem_totals;

typedef void (*cvn_live_block_fn)(void *ctx, const void *addr,
                                  unsigned long long size,
                                  const char *tag, const char *where);

/* Обход живых блоков debug-аллокатора под его блокировкой. Возвращает число
   переданных блоков; totals может быть NULL. */
int cvn_dbg_live_visit(cvn_live_block_fn fn, void *ctx,
                       cvn_mem_totals *totals);

/* Инициализация контура наблюдения (вызывается из cvn_rt_init всегда;
   без CVN_SNAPSHOT_ENABLE=1 не создаёт нить и ничего не пишет). */
void cvn_rt_observe_init(void);
/* Семплирующий профайлер (CVN_SAMPLE=1, CVN_SAMPLE_MS=10): cvn-sample-1. */
void cvn_sample_init(void);
int  cvn_sample_enabled(void);
int  cvn_sample_period_ms(void);
void cvn_sample_tick(void);
/* Периодический семпл из горячего пути воркера: не чаще раза в CVN_SAMPLE_MS
   на воркера (проверка периода — каждая 64-я задача); mark — метка задачи. */
void cvn_sample_worker_tick(int worker_id, const char *mark);
int  cvn_sample_dump(const char *label);
typedef int (*cvn_sample_worker_provider_fn)(char *folded, size_t cap,
                                             char *self_name, size_t self_cap);
void cvn_sample_set_worker_provider(cvn_sample_worker_provider_fn fn);
void cvn_sample_note(const char *folded, const char *self_name);
void cvn_sample_add_self(const char *self_name);
/* Программный API core/diag. */
void cvn_diag_phase_mark(const char *name);
void cvn_diag_snapshot_mem(const char *label);
void cvn_diag_snapshot_prof(const char *label);

/* Барьер stop-the-world для консистентного снимка памяти (cvn-mem-1).
   cvn_rt_barrier_begin просит воркеров исполнителя встать на точках
   безопасности (верх worker_loop, между задачами) и ждёт не дольше
   timeout_ms (<=0 — 50 мс). Возвращает 1, если все воркеры остановлены (или
   исполнителя нет и нет пользовательских OS-потоков), и 0 при таймауте или
   живых OS-потоках мимо исполнителя — тогда снимок пишется с
   consistent=false. cvn_rt_barrier_end снимает запрос и будит воркеров;
   cvn_rt_barrier_last_pause_us — длительность последней паузы в мкс. */
int  cvn_rt_barrier_begin(int timeout_ms);
void cvn_rt_barrier_end(void);
int  cvn_rt_barrier_last_pause_us(void);
int  cvn_rt_barrier_elapsed_us(void);
/* Число живых пользовательских OS-потоков (cvn_thread_start), не считая
   потоков самого рантайма (нить-наблюдатель, событийный цикл, воркеры). */
int  cvn_rt_os_threads_live(void);

/* --- Процедурные таймеры (CVN_PROF=1, только debug) -----------------------
 * Кодогенератор в debug оборачивает каждую достижимую процедуру вызовами
 * cvn_prof_enter(id) / cvn_prof_exit(id), где id — номер процедуры во
 * встроенной карте cvn_map_procs (cvn_rt_map_proc). По умолчанию таймеры
 * выключены: enter/exit сразу возвращаются. При CVN_PROF=1 (не "0"/"false"/
 * "off") накапливаются число вызовов и время (мкс, QPC на Windows,
 * CLOCK_MONOTONIC на POSIX): inclusive (вся процедура) и exclusive (без
 * дочерних вызовов). Память не выделяется: таблица фиксированного размера
 * CVN_PROF_TABLE_SIZE и теневой стек кадров CVN_PROF_STACK_DEPTH на поток;
 * сверх таблицы — счётный режим (overflow.calls/inclusive/exclusive и
 * stackOverflow/unmatchedExits), без имён. CVN_PROF_MAX=N (1..4096) сужает
 * активную часть таблицы — для проверки режима переполнения.
 * При выходе процесса пишется cvn-prof.json (схема cvn-prof-1) в
 * CVN_REPORT_DIR (по умолчанию build/): procs[], top[] (топ-N по exclusive),
 * modules[] (по файлам .conv), pools[] (по пулам исполнителя). Это coarse-
 * инструментация для агента, а не замена семплированию. */
#define CVN_PROF_TABLE_SIZE 4096
#define CVN_PROF_STACK_DEPTH 256
void        cvn_prof_enter(int id);
void        cvn_prof_exit(int id);
/* Live-дамп таблицы таймеров в cvn-prof-1.<label>.json (пустая метка —
   cvn-prof-1.json) с полями ts/since; reset обнуляет счётчики после дампа.
   Возвращает 0 при успехе, -1 если таймеры выключены/ошибка записи. */
int         cvn_prof_dump(const char *label, int reset);

/* --- OS threads: без исполнителя, только ОС-примитивы -----------------
 * Режим {.threads: threads.}: поток создаётся ОС, планировщика и парковки нет.
 * Контракты (подробно — docs/THREADS.md):
 *   - тело потока — proc(ctx: pointer): !void; результаты — через разделяемую
 *     память, ошибка тела (включая Panic) возвращается из join;
 *   - хендл линеен: ровно один join, либо detach; повторный/перекрёстный
 *     вызов — UB. Деструктора у хендла нет: запись освобождает рантайм;
 *   - аллокатор хендла обязан пережить поток (запись освобождается из того
 *     потока, который отпустил последнюю ссылку);
 *   - join после Panic оставляет текст паники в TLS джойнера (panicMessage());
 *   - паника в отсоединённом потоке печатается в stderr и не убивает процесс.
 * В threads-сборке (-DCVN_THREADS_RUNTIME=1) fiber-единицы не линкуются. */

typedef cvn_error (*cvn_thread_fn)(void *ctx);

cvn_result_ptr cvn_thread_start(cvn_allocator a, cvn_thread_fn fn,
                                void *ctx, int64_t stack_bytes);
cvn_error      cvn_thread_join(void *t);      /* освобождает запись */
void           cvn_thread_detach(void *t);    /* освободит сама */
int64_t        cvn_thread_self_id(void);
void           cvn_thread_sleep_ms(int64_t ms);

cvn_result_ptr cvn_mutex_new(cvn_allocator a);
void           cvn_mutex_free(void *m);
cvn_error      cvn_mutex_lock(void *m);
cvn_error      cvn_mutex_unlock(void *m);
bool           cvn_mutex_trylock(void *m);

cvn_result_ptr cvn_cond_new(cvn_allocator a);
void           cvn_cond_free(void *c);
cvn_error      cvn_cond_wait(void *c, void *m);
cvn_error      cvn_cond_timedwait(void *c, void *m, int64_t ms); /* Timeout */
void           cvn_cond_signal(void *c);
void           cvn_cond_broadcast(void *c);

cvn_result_ptr cvn_once_new(cvn_allocator a);
void           cvn_once_free(void *o);
cvn_error      cvn_once_call(void *o, cvn_thread_fn fn, void *ctx);

cvn_result_ptr cvn_sem_new(cvn_allocator a, int64_t initial);
void           cvn_sem_free(void *s);
cvn_error      cvn_sem_wait(void *s);
cvn_error      cvn_sem_timedwait(void *s, int64_t ms); /* Timeout */
bool           cvn_sem_trywait(void *s);
void           cvn_sem_post(void *s);
int64_t        cvn_sem_count(void *s);

cvn_result_string cvn_str_concat(cvn_allocator a, cvn_string x, cvn_string y);
cvn_result_string cvn_str_from_cstr(cvn_allocator a, const char *p);
cvn_result_string cvn_str_from_bytes_len(cvn_allocator a, const char *p,
                                         int64_t n);
cvn_result_string cvn_str_from_byteptr(cvn_allocator a, const uint8_t *p,
                                       int64_t n);
void *            cvn_str_cstr(cvn_string s);
void *            cvn_null_pointer(void);
void              cvn_str_destroy(cvn_string *s);
bool              cvn_str_equal(cvn_string x, cvn_string y);
int64_t           cvn_hash_i64(int64_t v);
int64_t           cvn_hash_ptr(void *p);
int64_t           cvn_hash_string(cvn_string s);
cvn_error         cvn_io_println(cvn_string s);
cvn_error         cvn_io_eprintln(cvn_string s);
cvn_error         cvn_io_print_parts(const cvn_print_part *parts, int64_t n);

/* UTF-8: декодирование, проверка, обратное кодирование. */
bool              cvn_utf8_validate(cvn_string s);
cvn_result_u32    cvn_str_rune_at(cvn_string s, int64_t byte_idx);
cvn_result_i64    cvn_str_rune_offset(cvn_string s, int64_t rune_idx);
int64_t           cvn_str_rune_len(cvn_string s);
cvn_result_u32    cvn_rune_checked(int64_t x);
cvn_result_string cvn_str_from_rune(cvn_allocator a, uint32_t r);

/* UTF-16: конверсии, проверка, длина в code points. */
cvn_result_wstring cvn_wstr_from_utf8(cvn_allocator a, cvn_string s);
cvn_result_string  cvn_wstr_to_utf8(cvn_allocator a, cvn_wstring s);
void               cvn_wstr_destroy(cvn_wstring *s);
bool               cvn_wstr_equal(cvn_wstring x, cvn_wstring y);
int64_t            cvn_wstr_hash(cvn_wstring s);
bool               cvn_wstr_validate(cvn_wstring s);
int64_t            cvn_wstr_code_points(cvn_wstring s);
cvn_string        cvn_http_date(void);
cvn_result_i64    cvn_error_i64(int32_t code);

void              cvn_rt_init(void);
void              cvn_rt_report_error(cvn_error e);
/* Ошибка внутри defer/errdefer: репортится отдельным каналом (stderr) и не
   подменяет исходную ошибку. original.code == 0 — успешный выход функции. */
void              cvn_cleanup_failed(cvn_error original, cvn_error cleanup);
void              cvn_rt_assert_fail(const char *where, const char *msg);
void              cvn_panic(cvn_string msg);
const char       *cvn_error_message(int32_t code);
/* Регистрация таблицы происхождения (генерируется компилятором). */
void              cvn_rt_set_diag_table(const cvn_errdiag *table, int count);
/* "file:line" сайта fail или NULL, если происхождения нет. */
const char       *cvn_error_origin_text(cvn_error e);
/* Сообщение сайта fail либо стандартное сообщение по коду (не NULL). */
const char       *cvn_error_text(cvn_error e);
/* Путь ошибки (поле errorPath в cvn-report.json): кольцо последних сайтов
   ошибки в TLS потока. Заполняется кодогенерацией при --error-path (debug):
   push на fail и неявном propagate, reset при входе в catch. */
void              cvn_err_path_push(const char *site);
void              cvn_err_path_reset(void);
int               cvn_err_path_count(void);
const char       *cvn_err_path_at(int idx);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_H */
