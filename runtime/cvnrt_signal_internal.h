/* Тестовый шов для cvnrt_signal.c: отложенный путь доставки без ОС-сигнала. */
#ifndef CVNRT_SIGNAL_INTERNAL_H
#define CVNRT_SIGNAL_INTERNAL_H

#include "cvnrt_signal.h"

/* Имитирует срабатывание обработчика: выставляет флаг и будит loop.
   Дальнейшая доставка (номер, счётчик, event) — как у настоящего сигнала. */
void cvn_signal_test_deliver(int sig);

/* Полный сброс состояния. Только для тестов: вызывать, когда никто не ждёт
   в cvn_signal_await (иначе ожидающие останутся на старом событии). */
void cvn_signal_test_reset(void);

/* Сколько раз цикл loop'а вызывал poll-hook (для тестов). */
int64_t cvn_signal_test_hook_runs(void);

#endif /* CVNRT_SIGNAL_INTERNAL_H */
