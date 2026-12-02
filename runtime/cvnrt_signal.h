/* Сигналы и graceful shutdown.
 *
 * Сигнал (Ctrl+C/Ctrl+Break/SIGINT/SIGTERM) не завершает процесс сам:
 * рантайм выставляет «запрошено завершение», будит ожидающие фиберы, а
 * программа сама решает, когда выйти (обычно — из main после уборки).
 *
 * Обработчик сигнала только выставляет флаг и будит event loop
 * (async-signal-safe: write в wake-pipe / PostQueuedCompletionStatus).
 * Вся работа с мьютексами и задачами — в потоке loop'а.
 */
#ifndef CVNRT_SIGNAL_H
#define CVNRT_SIGNAL_H

#include "cvnrt.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
  CVN_SIGNAL_NONE = 0,
  CVN_SIGNAL_INT = 2,   /* Ctrl+C / SIGINT */
  CVN_SIGNAL_TERM = 15, /* SIGTERM, закрытие консоли, logoff, shutdown */
  CVN_SIGNAL_BREAK = 21 /* Ctrl+Break (Windows) */
};

/* Ставит обработчики (идемпотентно). Ошибка — CVN_ERR_IO / CVN_ERR_OOM. */
cvn_error cvn_signal_install(void);
/* Возвращает прежние обработчики. Ожидающие фиберы не бросаются. */
void cvn_signal_restore(void);

bool    cvn_signal_requested(void);
int64_t cvn_signal_number(void); /* 0 — программный запрос */
int64_t cvn_signal_count(void);

/* Программный запрос завершения (админ-эндпоинт, watchdog, тесты). */
void cvn_signal_request(void);
/* Парковка текущей фиберы до запроса; вне фиберы возвращается сразу. */
void cvn_signal_await(void);

#ifdef __cplusplus
}
#endif

#endif /* CVNRT_SIGNAL_H */
