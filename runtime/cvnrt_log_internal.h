/* Тестовый шов логирования; не публичный ABI. */
#ifndef CVNRT_LOG_INTERNAL_H
#define CVNRT_LOG_INTERNAL_H

#include <stdbool.h>
#include <stdint.h>

/* Перестать разбирать очередь: нужно тестам, чтобы детерминированно
   переполнить кольцо и проверить политику отбрасывания. */
void cvn_log_test_pause(bool paused);

/* Ёмкость кольца (после разбора CVN_LOG_QUEUE). */
int64_t cvn_log_test_capacity(void);

/* Эффективные цвета текущего приёмника (0/1) и вынужденный режим. */
int32_t cvn_log_test_colors(void);
int32_t cvn_log_test_colors_force(void);

#endif /* CVNRT_LOG_INTERNAL_H */
