/* Счётчики fiber-исполнителя: включаются переменной окружения CVN_STATS.
 *
 * Внутренний заголовок рантайма, не публичный ABI. По умолчанию счётчики
 * выключены и стоят один предсказуемый branch в горячих путях: информативность
 * нужна бенчмаркам и тестам, а не любому бинарнику.
 */
#ifndef CVNRT_STATS_H
#define CVNRT_STATS_H

#include <stdint.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
  CVN_ST_SPAWNS = 0,       /* всего порождено задач */
  CVN_ST_SPAWNED_SERIAL,   /* из них classification на момент spawn: serial */
  CVN_ST_SPAWNED_PARALLEL, /* из них classification на момент spawn: parallel */
  CVN_ST_TASKS_RUN_SERIAL,   /* запусков задач на воркере 0 (включая возобновления) */
  CVN_ST_TASKS_RUN_PARALLEL, /* запусков задач на воркерах 1..N-1 */
  CVN_ST_TASKS_DONE,       /* завершено задач */
  CVN_ST_PARKS,            /* переходов задачи в ожидание */
  CVN_ST_CONTEXT_SWITCHES, /* переключений контекста (task<->scheduler) */
  CVN_ST_LOOP_ROUNDS,      /* итераций потока event loop */
  CVN_ST_WAKE_WRITES,      /* пробуждений потока loop (pipe/IOCP) */
  CVN_ST_WAITER_WAKES,     /* разбуженных ожидающих (await/event/io) */
  CVN_ST_STEALS,           /* задач снято с чужого локального дека (кража) */
  CVN_ST_FIBERS_CREATED,   /* созданий фибр (CreateFiberEx/mmap) */
  CVN_ST_FIBERS_REUSED,    /* выдач фибры из пула воркера */
  CVN_ST_TASKS_FREED,      /* освобождённых записей задач */
  CVN_ST_IDLE_WAKES,       /* пробуждений воркера из простоя без работы */
  CVN_ST_FD_WAITS,         /* парковок на готовность дескриптора */
  CVN_ST_FD_REGS,          /* регистрационных syscall'ов (epoll_ctl / AFD poll) */
  CVN_ST_FD_LOOKUPS,       /* поисков задачи по fd (событие/взведение/закрытие) */
  CVN_ST_FD_PROBES,        /* просмотренных слотов хеша при поиске */
  CVN_ST_FD_CONFLICTS,     /* отказов «второй ждущий на том же fd» */
  CVN_ST_IO_POLLS,         /* итераций опроса WSAPoll (Windows, до AFD) */
  CVN_ST_LOOP_CMDS,        /* команд, поставленных в очередь loop'а */
  CVN_ST_POOL_CROSS,       /* spawn в другой домен-пул (этап 7) */
  CVN_ST_WATCHDOG_HITS,    /* срабатываний watchdog (только debug) */
  CVN_ST_COUNT
} cvn_stats_counter;

/* Пишется один раз до старта воркеров; далее только читается. */
extern int cvn_stats_enabled;

void cvn_stats_init(void);            /* читает CVN_STATS, ставит enabled */
void cvn_stats_bump(int counter);     /* медленный путь: атомарный инкремент */
void cvn_stats_print(FILE *f, int workers, int stack_kb);
/* CVN_STATS=json: при остановке исполнителя пишет cvn-stats.json (схема
   cvn-stats-1) в CVN_REPORT_DIR (по умолчанию build/): counters и
   hypotheses — готовые подозрительные паттерны. */
void cvn_stats_write_json(int workers, int stack_kb);

/* Hot-allocations: cvn_stats_write_json спрашивает cvn_dbg_hot_snapshot
   (weak-символ из cvnrt_debug.c, тип cvn_stats_hot_alloc — в cvnrt.h). В
   сборке без debug-аллокатора символ не определён — hotAllocations пуст. */

static inline void cvn_stats_inc(int counter) {
  if (cvn_stats_enabled)
    cvn_stats_bump(counter);
}

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_STATS_H */
