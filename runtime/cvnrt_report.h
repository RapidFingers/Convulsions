/* cvn-report.json: единый машинный отчёт об аварийном завершении.
 *
 * Схема cvn-report-1. Пишется в каталог CVN_REPORT_DIR (по умолчанию build/)
 * как cvn-report.json. Отчёт не зависит от fiber-рантайма: контекст фибры
 * (пул, воркер, метка) передаётся вызывающим и может быть пустым.
 */
#ifndef CVNRT_REPORT_H
#define CVNRT_REPORT_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Записать cvn-report.json. reason: "panic" | "allocator" | "fatal" | "leak";
 * exitCode — код выхода процесса; message/site могут быть NULL или "";
 * info — контекст фибры или NULL. Возвращает 0 при успехе, -1 при ошибке. */
int cvn_report_write(const char *reason, int exitCode, const char *message,
                     const char *site, const cvn_panic_info *info);

/* Архив прежнего артефакта перед перезаписью: файл name в CVN_REPORT_DIR
 * (по умолчанию build/) переименовывается в name.<utc-ts>.json, а в
 * cvn-artifacts.jsonl дописывается строка {ts, name, schema, command,
 * archived}. Первая строка индекса — заголовок {"schema":"cvn-artifacts-1"}.
 * Вызывается перед открытием канонического файла на запись. */
void cvn_report_archive_artifact(const char *name, const char *schema,
                                 const char *command);

/* То же и немедленное завершение процесса с кодом exitCode. */
CVN_NORETURN void cvn_report_fatal(const char *reason, int exitCode,
                                   const char *message, const char *site,
                                   const cvn_panic_info *info);

/* Кольцо последних строк журнала (поле logTail отчёта, 32 строки): пишет
   cvnrt_log через cvn_report_log_line; хранится в cvnrt_report.c. */
void cvn_report_log_line(const char *line, int64_t len);
int  cvn_report_log_tail_count(void);
const char *cvn_report_log_tail_at(int idx);

/* Провайдер счётчиков исполнителя (поле stats отчёта): заполняет names/vals,
   возвращает число записей. Регистрирует cvnrt_stats.c при инициализации. */
typedef int (*cvn_report_stats_fn)(const char **names,
                                   unsigned long long *vals, int max);
void cvn_report_set_stats_fn(cvn_report_stats_fn fn);

/* Дамп всех живых фибр (поле fibers отчёта): провайдер исполнителя заполняет
   до max записей и возвращает их число. Регистрируется cvnrt_fiber.c при
   старте пулов; без исполнителя fibers — []. В сигнальном пути не вызывается. */
typedef struct cvn_report_fiber {
  const char *pool;
  int worker;
  const char *state; /* READY | RUNNING | WAITING | DONE */
  const char *mark;  /* последняя метка cvn_task_mark или NULL */
  const char *wait;  /* на чём припаркована (await, event, channel, fd, sleep,
                        io, yield) или NULL */
  long long stack_used; /* байт от вершины стека; -1 — неизвестно */
} cvn_report_fiber;
typedef int (*cvn_report_fibers_fn)(cvn_report_fiber *out, int max);
void cvn_report_set_fibers_fn(cvn_report_fibers_fn fn);
/* Безопасный доступ к провайдерам для онлайн-снимков: если исполнитель или
   stats.c не слинкованы, возвращают 0 и не тянут их в сборку. */
int  cvn_report_fibers_snapshot(cvn_report_fiber *out, int max);
int  cvn_report_stats_snapshot(const char **names, unsigned long long *vals,
                               int max);
/* Общий API backtrace и расшифровки по встроенной карте (для семплера). */
int  cvn_report_backtrace(void **frames, int max);
int  cvn_report_resolve(unsigned long long addr, const cvn_map_proc **out);

/* Перехват SIGSEGV/SIGABRT (SIGBUS/SIGFPE/SIGILL; Windows — VEH): обработчик
   пишет минимальный отчёт reason "signal" из статического буфера только
   async-signal-safe вызовами и завершает процесс с кодом 128 + сигнал
   (SIGSEGV 139, SIGABRT 134). Вызывается автоматически конструктором. */
void cvn_report_signal_install(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_REPORT_H */
